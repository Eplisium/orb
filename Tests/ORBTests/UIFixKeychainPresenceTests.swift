import Foundation
import Synchronization
import Testing

@testable import ORBCore

// `KeychainManager.hasAPIKey` is read from view bodies. These tests drive the
// memo behind it through injected readers only: nothing here reaches the
// Keychain.

/// Fake Keychain presence plus the clock and revision the cache consults.
private final class UIFixPresenceProbe {
    var present = true
    var reads = 0
    var reviewMode = false
    var revision: UUID? = nil
    var now = ContinuousClock.now

    func makeCache(lifetime: Duration = .seconds(2)) -> CredentialPresenceCache {
        CredentialPresenceCache(
            lifetime: lifetime,
            isReviewMode: { self.reviewMode },
            revision: { self.revision },
            now: { self.now },
            read: {
                self.reads += 1
                return self.present
            }
        )
    }
}

@Suite("UI fix: Keychain presence memo")
struct UIFixKeychainPresenceTests {
    @Test("repeated reads inside the lifetime ask the Keychain once")
    func memoizedWithinLifetime() {
        let probe = UIFixPresenceProbe()
        let cache = probe.makeCache()
        for _ in 0..<120 { #expect(cache.isPresent()) }
        probe.now += .milliseconds(1_900)
        #expect(cache.isPresent())
        #expect(probe.reads == 1)
    }

    @Test("an absent key is remembered too")
    func absenceIsMemoized() {
        let probe = UIFixPresenceProbe()
        probe.present = false
        let cache = probe.makeCache()
        for _ in 0..<10 { #expect(!cache.isPresent()) }
        #expect(probe.reads == 1)
    }

    @Test("a credential revision change is seen on the very next read")
    func revisionBumpRereads() {
        let probe = UIFixPresenceProbe()
        let cache = probe.makeCache()
        #expect(cache.isPresent())
        // What save and delete do: record a new opaque revision.
        probe.present = false
        probe.revision = UUID()
        #expect(!cache.isPresent())
        #expect(!cache.isPresent())
        #expect(probe.reads == 2)
        probe.present = true
        probe.revision = UUID()
        #expect(cache.isPresent())
        #expect(probe.reads == 3)
    }

    @Test("a change made outside the process heals when the lifetime expires")
    func lifetimeExpiryRereads() {
        let probe = UIFixPresenceProbe()
        let cache = probe.makeCache()
        #expect(cache.isPresent())
        probe.present = false
        probe.now += .milliseconds(1_999)
        #expect(cache.isPresent(), "still inside the lifetime")
        probe.now += .milliseconds(1)
        #expect(!cache.isPresent())
        #expect(probe.reads == 2)
        // The lifetime restarts at the fresh read.
        probe.present = true
        probe.now += .seconds(1)
        #expect(!cache.isPresent())
        #expect(probe.reads == 2)
    }

    @Test("review mode answers false without reading and is never remembered")
    func reviewModeNeverReads() {
        let probe = UIFixPresenceProbe()
        probe.reviewMode = true
        let cache = probe.makeCache()
        for _ in 0..<5 { #expect(!cache.isPresent()) }
        #expect(probe.reads == 0)
        probe.reviewMode = false
        #expect(cache.isPresent(), "the review-mode answer was not cached")
        #expect(probe.reads == 1)
        probe.reviewMode = true
        #expect(!cache.isPresent(), "review mode wins over a remembered answer")
        #expect(probe.reads == 1)
    }

    @Test("explicit invalidation forces the next read")
    func invalidate() {
        let probe = UIFixPresenceProbe()
        let cache = probe.makeCache()
        #expect(cache.isPresent())
        probe.present = false
        cache.invalidate()
        #expect(!cache.isPresent())
        #expect(probe.reads == 2)
    }

    @Test("concurrent readers get one consistent answer")
    func concurrentReaders() async {
        let reads = Mutex(0)
        let cache = CredentialPresenceCache(
            lifetime: .seconds(60), isReviewMode: { false }, revision: { nil },
            read: {
                reads.withLock { $0 += 1 }
                return true
            })
        // Child tasks, not `DispatchQueue.concurrentPerform`: that call takes
        // over every core at once and stalled timing-sensitive tests elsewhere
        // in the suite.
        let answers = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    var hits = 0
                    for _ in 0..<50 where cache.isPresent() { hits += 1 }
                    return hits
                }
            }
            return await group.reduce(0, +)
        }
        #expect(answers == 64 * 50)
        // Racing first reads may each ask once; after that every call is a hit.
        #expect(reads.withLock { $0 } <= 64)
    }

    @Test("hasAPIKey answers from the memo, keyed on the shared Keychain revision")
    func facadeUsesTheMemo() throws {
        let source = try ORBSourceTree.readOrThrow("KeychainManager.swift")
        let start = try #require(source.range(of: "package static var hasAPIKey"))
        let body = source[start.lowerBound...].prefix(120)
        #expect(body.contains("presence.isPresent()"))
        #expect(source.contains("CredentialChanges.keychain.revision(for: account)"))
        #expect(source.components(separatedBy: "KeychainSecrets.exists(account)").count - 1 == 1, "only the memo's reader asks the Keychain")
    }
}
