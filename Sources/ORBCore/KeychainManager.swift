import Foundation
import LocalAuthentication
import Security
import Synchronization

/// Secure storage for the OpenRouter API key using macOS Keychain.
///
/// All mechanics live in `KeychainSecrets`: saves use the ORB-only v3
/// service and publish opaque store revisions. Dormant items may be read
/// once to fill a confirmed missing slot, but are never modified. A failed
/// current-item read must never authorize migration over it.
package enum KeychainManager {
    private static let account = "openrouter-api-key"

    /// Save or update the API key in the Keychain.
    /// Returns nil on success, or a diagnostic error string on failure.
    package static func saveAPIKey(_ key: String) -> String? {
        defer { presence.invalidate() }
        return KeychainSecrets.save(account, key)
    }

    /// Retrieve the API key from the Keychain. Returns nil if not set.
    package static func getAPIKey() -> String? {
        KeychainSecrets.read(account)
    }

    /// Delete the API key (leaves a tombstone so a dormant legacy copy can
    /// never resurrect the old value). Returns true only when the removal
    /// was verified; false means the key may still be stored.
    @discardableResult
    package static func deleteAPIKey() -> Bool {
        defer { presence.invalidate() }
        return KeychainSecrets.delete(account)
    }

    /// Whether an API key is currently stored. Does NOT trigger auth prompts.
    /// Safe to read from a view body: the answer is memoized (`presence`).
    package static var hasAPIKey: Bool {
        presence.isPresent()
    }

    /// Memoized presence of the inference key. Review mode is checked first
    /// on every call and never touches the Keychain.
    static let presence = CredentialPresenceCache(
        revision: { CredentialChanges.keychain.revision(for: account) },
        read: { KeychainSecrets.exists(account) }
    )

    /// Masked version of the key for display (e.g. "sk-or-v1-abc...xyz").
    package static var maskedKey: String? {
        guard let key = getAPIKey(), key.count > 12 else { return nil }
        // Reveal only the well-known prefix and last 4 characters.
        let prefix = key.hasPrefix("sk-or-v1-") ? "sk-or-v1-" : String(key.prefix(4))
        return "\(prefix)••••••••\(key.suffix(4))"
    }
}

/// Memoized yes/no presence of one Keychain item.
///
/// View bodies ask "is there a key?" on every render (about 30 times a second
/// while a reply streams), and each real answer is a `securityd` round trip
/// that also fetches the secret. The answer is remembered until the
/// credential's in-process revision changes (every save, delete and mirror
/// records one) or `lifetime` passes, so a change made outside this process
/// is picked up within that time.
///
/// `@unchecked Sendable`: the closures are set once at init, and the
/// production ones are thread-safe. Tests pass closures over local state and
/// call from one thread. The remembered answer lives behind a `Mutex`.
final class CredentialPresenceCache: @unchecked Sendable {
    static let defaultLifetime: Duration = .seconds(2)

    private struct Entry {
        let present: Bool
        let revision: UUID?
        let readAt: ContinuousClock.Instant
    }

    private let entry = Mutex<Entry?>(nil)
    private let lifetime: Duration
    private let isReviewMode: () -> Bool
    private let revision: () -> UUID?
    private let now: () -> ContinuousClock.Instant
    private let read: () -> Bool

    init(
        lifetime: Duration = CredentialPresenceCache.defaultLifetime,
        isReviewMode: @escaping () -> Bool = { UserDefaults.standard.bool(forKey: "orb.reviewMode") },
        revision: @escaping () -> UUID?,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        read: @escaping () -> Bool
    ) {
        self.lifetime = lifetime
        self.isReviewMode = isReviewMode
        self.revision = revision
        self.now = now
        self.read = read
    }

    func isPresent() -> Bool {
        // Review mode (-orb.reviewMode YES) never touches the Keychain, and
        // its answer is never remembered.
        if isReviewMode() { return false }
        // Revision before the read: a change that lands during the read then
        // fails the next lookup instead of being remembered as current.
        let revision = revision()
        let now = now()
        let cached = entry.withLock { $0 }
        if let cached, cached.revision == revision, cached.readAt <= now, now - cached.readAt < lifetime {
            return cached.present
        }
        // The read is an IPC: never made while holding the lock.
        let present = read()
        entry.withLock { $0 = Entry(present: present, revision: revision, readAt: now) }
        return present
    }

    /// Forgets the remembered answer; the next call reads again.
    func invalidate() {
        entry.withLock { $0 = nil }
    }
}
