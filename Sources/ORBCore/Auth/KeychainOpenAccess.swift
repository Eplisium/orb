import Foundation
import Security
import Synchronization

// MARK: - ORB-only keychain access
//
// The v3 store trusts the creating ORB's designated requirement. Stable code
// signing preserves that identity across rebuilds. Dormant stores are never
// mutated: only a confirmed missing v3 slot is eligible for one-time mirroring.

enum KeychainOpenAccess {
    /// Access object for a NEW item: exactly one trusted application — this
    /// running ORB, matched by its code-signing designated requirement
    /// (`identifier … and certificate leaf = H"…"`). Because rebuilds are
    /// signed with the same stable certificate, the requirement keeps
    /// matching and reads never prompt; any *other* process (a script, a
    /// different app) is not trusted and macOS asks before releasing the
    /// secret. Every ACL entry is stripped of prompt selectors so ORB itself
    /// is never interrupted, and the "change permissions" entries are limited
    /// to the same trusted list.
    ///
    /// Falls back to `nil` (system default ACL, which also trusts only the
    /// creating app) if the trusted-application object can't be built —
    /// never to an allow-everything ACL.
    ///
    /// The ACL APIs are deprecated with the file-based keychain, but they are
    /// still required: ORB's items live in that keychain (the data-protection
    /// keychain needs a keychain-access-group entitlement and provisioning
    /// profile a self-signed build does not have), and existing and migrated
    /// items must keep this ORB-only ACL. Only this function is exempted.
    @diagnose(DeprecatedDeclaration, as: ignored, reason: "file-based keychain ACL; no replacement without entitlements")
    static func makeAccess(label: String = "ORB credentials") -> SecAccess? {
        var trusted: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &trusted) == errSecSuccess,
              let trusted else { return nil }
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, [trusted] as CFArray, &access) == errSecSuccess,
              let access else { return nil }
        return access
    }
}

// MARK: - Security framework seam

/// The four SecItem calls the secret store needs. Production uses the real
/// Security framework; tests inject a fake so failures are deterministic and
/// the real Keychain is never touched.
package protocol KeychainBackend: Sendable {
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?)
}

struct SystemKeychainBackend: KeychainBackend {
    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }
}

/// Backend for review mode (`-orb.reviewMode YES`): every item reads as
/// absent and every write is refused, so a screenshot-review run can never
/// read, prompt for, or change a stored credential.
struct ReviewModeKeychainBackend: KeychainBackend {
    func add(_ attributes: [String: Any]) -> OSStatus { errSecNotAvailable }
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus { errSecNotAvailable }
    func delete(_ query: [String: Any]) -> OSStatus { errSecNotAvailable }
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) { (errSecItemNotFound, nil) }
}

// MARK: - Legacy-read gate

/// While the app is locked, nothing may attempt a legacy-item data read — it
/// is the one keychain operation that can still raise a system dialog, and a
/// lock screen with a keychain prompt over it is worse than no lock at all.
package enum KeychainGate {
    package static var allowsLegacyReads: Bool {
        get { legacyReads.withLock { $0 } }
        set { legacyReads.withLock { $0 = newValue } }
    }
    private static let legacyReads = Mutex(false)
}

// MARK: - Secret storage with one-time legacy mirror
//
// Two rules keep the keychain silent:
//
// 1. Nothing ever MUTATES a legacy item (no ACL rewrite, no update, no
//    delete). Those operations raise the "ORB wants to change access
//    permissions of the 'ORB credentials' item" dialog, and that dialog can
//    never be satisfied without the login keychain password — an old
//    migration looped on exactly this.
// 2. Dormant (v1/v2) items are READ at most once each: the first read may show
//    one system dialog (click "Always Allow"), the value is mirrored into the
//    v3 service (ORB-only ACL, this-device-only), and the old item goes
//    permanently dormant.

package enum KeychainSecrets {
    /// Current store: ORB-only ACL (see `KeychainOpenAccess`).
    static let currentService = "com.eplisium.orb.v3"
    /// Dormant sources, newest first. v2 used an allow-all ACL that was
    /// unreliable on some Macs (re-prompting); v1 is the original store.
    static let v2Service = "com.eplisium.orb.v2"
    static let legacyService = "com.eplisium.orb"
    static let dormantServices = [v2Service, legacyService]

    /// Accounts whose dormant copies were already attempted this install
    /// (whether allowed or denied). Prevents a denied prompt from returning
    /// on every launch; Settings can explicitly retry eligible missing slots.
    private static let attemptedKey = "orb.keychain.migrationAttempted"
    private static func attempted(in defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: attemptedKey) ?? [])
    }

    /// Review-mode defaults key (mirrors `OnboardingGate.reviewModeKey`).
    static let reviewModeKey = "orb.reviewMode"

    /// The backend every default-argument call uses. Review mode gets a
    /// backend that never reaches the Security framework, so the promise
    /// "review mode never touches the Keychain" holds for every caller, not
    /// only the ones that remember to check the flag.
    static func defaultBackend(defaults: UserDefaults = .standard) -> KeychainBackend {
        defaults.bool(forKey: reviewModeKey) ? ReviewModeKeychainBackend() : SystemKeychainBackend()
    }

    static func read(
        _ account: String,
        backend: KeychainBackend = KeychainSecrets.defaultBackend(),
        defaults: UserDefaults = .standard,
        allowsLegacyReads: Bool = KeychainGate.allowsLegacyReads
    ) -> String? {
        switch readItem(service: currentService, account: account, backend: backend) {
        case .present(let data):
            // Empty is a deletion tombstone, not an absent item.
            return data.isEmpty ? nil : String(data: data, encoding: .utf8)
        case .unavailable:
            return nil // A denied/failed read never authorizes migration.
        case .missing:
            guard allowsLegacyReads, !attempted(in: defaults).contains(account) else { return nil }
            return mirrorFromDormant(account, backend: backend, defaults: defaults)
        }
    }

    /// Mirrors only into a confirmed missing slot. ADD (never update) also
    /// protects a replacement/tombstone created after the absence check.
    private static func mirrorFromDormant(_ account: String, backend: KeychainBackend, defaults: UserDefaults) -> String? {
        guard case .missing = readItem(service: currentService, account: account, backend: backend) else { return nil }
        var seen = attempted(in: defaults)
        seen.insert(account)
        defaults.set(Array(seen).sorted(), forKey: attemptedKey) // record before a possibly denied prompt
        for service in dormantServices {
            guard case .present(let data) = readItem(service: service, account: account, backend: backend),
                  !data.isEmpty, let value = String(data: data, encoding: .utf8) else { continue }
            // A duplicate means another writer owns this slot; do not replace
            // it, return the dormant value, or try an even older credential.
            guard backend.add(newItem(account, data: data)) == errSecSuccess else { return nil }
            CredentialChanges.keychain.recordChange(for: account)
            return value
        }
        return nil
    }

    /// Identity query for the v3 item (no data/ACL attributes).
    private static func identity(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: currentService,
            kSecAttrAccount as String: account,
        ]
    }

    /// Attributes for a NEW v3 item (real secret or tombstone).
    private static func newItem(_ account: String, data: Data) -> [String: Any] {
        var add = identity(account)
        add[kSecValueData as String] = data
        // Never leaves this Mac (no iCloud Keychain sync, no backups
        // restored to another device) and only readable while unlocked.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        // ACL is stamped on ADD only — touching an existing item's ACL is
        // what raises the "change access permissions" dialog.
        if let access = KeychainOpenAccess.makeAccess() {
            add[kSecAttrAccess as String] = access
        }
        return add
    }

    /// Writes `data` without ever removing the previous value first: update
    /// the value of an existing item (value only, so no ACL change), and ADD
    /// only when nothing exists. A failure at any step therefore leaves the
    /// old value intact. Returns the failing status, or errSecSuccess.
    private static func write(_ account: String, data: Data, backend: KeychainBackend) -> OSStatus {
        let status = backend.update(identity(account), [kSecValueData as String: data])
        guard status == errSecItemNotFound else { return status }
        let added = backend.add(newItem(account, data: data))
        guard added == errSecDuplicateItem else { return added }
        // Raced with another writer: the item exists now, so update it.
        return backend.update(identity(account), [kSecValueData as String: data])
    }

    /// Save or replace in v3. Never touches dormant items. A failed save
    /// keeps the previous value.
    static func save(_ account: String, _ value: String, backend: KeychainBackend = KeychainSecrets.defaultBackend()) -> String? {
        guard let data = value.data(using: .utf8) else { return "Could not encode key as UTF-8." }
        guard !data.isEmpty else { return "Key is empty." } // empty data is the tombstone
        let status = write(account, data: data, backend: backend)
        guard status == errSecSuccess else { return "Keychain error \(status)." }
        CredentialChanges.keychain.recordChange(for: account)
        return nil
    }

    /// Replace the value with an empty tombstone so a dormant copy can't
    /// resurrect it. Returns true only when the credential is verified gone
    /// (v3 item reads back empty). A failed write preserves the old value;
    /// a failed readback reports uncertainty, never a verified removal.
    @discardableResult
    static func delete(_ account: String, backend: KeychainBackend = KeychainSecrets.defaultBackend()) -> Bool {
        guard write(account, data: Data(), backend: backend) == errSecSuccess else { return false }
        // Successful writes invalidate consumers even when verification is
        // unavailable; do not leave an old account response publishable.
        CredentialChanges.keychain.recordChange(for: account)
        guard case .present(let data) = readItem(service: currentService, account: account, backend: backend) else { return false }
        return data.isEmpty
    }

    /// Existence check. Prompt-free for ORB itself: the v3 item trusts this
    /// app, and dormant items are matched by metadata only. The v3 lookup
    /// does fetch the value, because an empty value is a deletion tombstone.
    static func exists(_ account: String, backend: KeychainBackend = KeychainSecrets.defaultBackend()) -> Bool {
        switch readItem(service: currentService, account: account, backend: backend) {
        case .present(let data): return !data.isEmpty
        case .unavailable: return false
        case .missing:
            return dormantServices.contains { dormantExists(service: $0, account: account, backend: backend) }
        }
    }

    private static func dormantExists(service: String, account: String, backend: KeychainBackend) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return backend.copyMatching(query).0 == errSecSuccess
    }

    // MARK: One-shot migration

    /// Account names in dormant stores. Metadata-only — never prompts.
    static func legacyAccounts(backend: KeychainBackend = KeychainSecrets.defaultBackend()) -> [String] {
        var names = Set<String>()
        for service in dormantServices {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ]
            let (status, result) = backend.copyMatching(query)
            guard status == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }
            for item in items {
                if let a = item[kSecAttrAccount as String] as? String { names.insert(a) }
            }
        }
        return names.sorted()
    }

    /// Accounts with a dormant copy but no v3 item yet (tombstones count as
    /// migrated). Prompt-free.
    package static func pendingLegacyAccounts(backend: KeychainBackend = KeychainSecrets.defaultBackend()) -> [String] {
        legacyAccounts(backend: backend).filter {
            if case .missing = readItem(service: currentService, account: $0, backend: backend) { return true }
            return false
        }
    }

    /// Batch migration. `force` (the Settings button) ignores the
    /// already-attempted memory so a previously denied prompt can be retried.
    @discardableResult
    package static func migrateAllLegacy(
        force: Bool = false,
        backend: KeychainBackend = KeychainSecrets.defaultBackend(),
        defaults: UserDefaults = .standard,
        allowsLegacyReads: Bool = KeychainGate.allowsLegacyReads
    ) -> [String] {
        guard allowsLegacyReads else { return [] }
        var migrated: [String] = []
        // Force retries eligible missing items, never erases attempt history
        // for current items whose read is temporarily unavailable.
        for account in pendingLegacyAccounts(backend: backend) where force || !attempted(in: defaults).contains(account) {
            if mirrorFromDormant(account, backend: backend, defaults: defaults) != nil { migrated.append(account) }
        }
        return migrated
    }

    // MARK: Raw item operations

    private enum ItemRead {
        case present(Data)
        case missing
        case unavailable(OSStatus)
    }

    /// Only errSecItemNotFound establishes absence. Denied reads and malformed
    /// success payloads must not authorize migration or verify deletion.
    private static func readItem(service: String, account: String, backend: KeychainBackend) -> ItemRead {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let (status, result) = backend.copyMatching(query)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable(status) }
        guard let data = result as? Data else { return .unavailable(errSecDecode) }
        return .present(data)
    }
}
