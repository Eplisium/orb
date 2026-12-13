import ORBCore
import ORBDesign
import SwiftUI

/// Content of the native Settings scene (⌘,). Gated on the app lock so the
/// separate Settings window cannot bypass the lock screen.
struct SettingsSceneView: View {
    private var lock = AppLock.shared

    var body: some View {
        Group {
            if lock.isUnlocked {
                SettingsView().orbAppearance()
            } else {
                ContentUnavailableView(
                    "ORB is locked",
                    systemImage: "lock.fill",
                    description: Text("Unlock ORB in its main window to change settings.")
                )
            }
        }
        .frame(minWidth: 720, idealWidth: 800, minHeight: 540, idealHeight: 640)
    }
}

/// Both sidebar presentations use one account service. Moving between the
/// split column and rail must not restart the subscriptions or fetch again.
struct SidebarAccountHost: ViewModifier {
    @LazyState private var account: AccountService
    private var ledger = UsageLedger.shared

    init() {
        // Review mode must never consult the Keychain: use an empty store.
        _account = LazyState(
            wrappedValue: OnboardingGate.isReviewMode()
                ? AccountService(secretStore: InMemoryCredentialStore())
                : AccountService())
    }

    func body(content: Content) -> some View {
        content.environment(account)
            // A replacement keeps presence true, but changes the opaque revision.
            // Refresh immediately rather than waiting for window focus to change.
            .task(id: account.credentialRevision) {
                account.noteLedgerRevision(ledger.revision)
                if account.hasManagementKey && !account.isLoadingCredits { await account.fetchCredits() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                let revision = account.credentialRevision
                account.refreshManagementKeyPresence()
                // A changed revision is owned by the task above. Focus retries an
                // empty/error state and refreshes a balance older than a minute.
                if revision == account.credentialRevision {
                    Task { await account.refreshCreditsIfStale() }
                }
            }
            // ORB just recorded spend: the balance is out of date. Debounced so
            // a burst of requests (an agent run, a batch) is one fetch.
            .task(id: ledger.revision) {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await account.refreshCreditsIfStale(ledgerRevision: ledger.revision)
                // Throttled: try once more when the interval has passed, so the
                // chip settles on the balance after the last request of a burst.
                if account.hasManagementKey, account.balanceLags(ledgerRevision: ledger.revision) {
                    try? await Task.sleep(for: .seconds(AccountService.spendRefreshInterval))
                    guard !Task.isCancelled else { return }
                    await account.refreshCreditsIfStale(ledgerRevision: ledger.revision)
                }
            }
    }
}

/// Sidebar footer: credits at a glance, opens Settings. The rail keeps
/// balance and warning information in its tooltip and VoiceOver value.
struct SidebarAccountChip: View {
    let compact: Bool
    @Environment(AccountService.self) private var account
    @Environment(\.openSettings) private var openSettings

    private var state: AccountChipState {
        AccountChipState.make(
            hasManagementKey: account.hasManagementKey,
            remaining: account.credits?.remaining,
            isLoading: account.isLoadingCredits,
            hasError: account.creditsError != nil
        )
    }

    var body: some View {
        let value = state
        Button {
            SettingsPane.accounts.store()
            openSettings()
        } label: {
            HStack(spacing: ORBMetrics.spacingXS) {
                Image(systemName: value.systemImage)
                    .foregroundStyle(value.isLow ? ORBTheme.warning : ORBTheme.accentLink)
                    .orbFont(.title2)
                if !compact {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(value.title).orbFont(.footnote, weight: .semibold).monospacedDigit().lineLimit(1)
                        Text(value.subtitle).orbFont(.caption).foregroundStyle(ORBTheme.textSecondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "gearshape").foregroundStyle(ORBTheme.textSecondary)
                }
            }
            .padding(.horizontal, ORBMetrics.spacingXS)
            .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(ORBNavigationStyle())
        .help(compact ? "\(value.accessibilityValue)\n\(value.help)" : value.help)
        .accessibilityLabel("Account and settings")
        .accessibilityHint(value.help)
        .accessibilityValue(value.accessibilityValue)
    }
}
