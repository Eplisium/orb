import Foundation

/// When a loaded studio model list may be shown again without asking the
/// network. A studio view loads its list every time it appears; switching
/// between studios would otherwise refetch, re-sort and republish a list
/// that changes a few times a week. An explicit Retry always asks again.
package struct CatalogFreshness: Sendable {
    package static let lifetime: Duration = .seconds(600)

    private var loadedAt: ContinuousClock.Instant?

    package init() {}

    package mutating func markLoaded(at now: ContinuousClock.Instant) { loadedAt = now }

    /// After a failed load: the next appearance asks again.
    package mutating func invalidate() { loadedAt = nil }

    package func isFresh(at now: ContinuousClock.Instant) -> Bool {
        guard let loadedAt else { return false }
        return now - loadedAt < Self.lifetime
    }
}
