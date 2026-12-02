import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// The `Synchronization.Mutex` conversions must keep each critical section
/// whole: concurrent writers never interleave, readers see complete states.
@Suite("Runtime synchronization")
struct RuntimeSynchronizationTests {
    @Test("helper usage collector counts each event id exactly once under contention")
    func helperUsageDeduplicatesConcurrently() async {
        let collector = AgentHelperUsageCollector()
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for index in 0..<200 {
                        // Every worker records the same 200 ids; half priced.
                        let cost: Double? = index.isMultiple(of: 2) ? 0.5 : nil
                        collector.record(UsageEvent(id: "event-\(index)", feature: "agent-\(worker)", modelID: "test/model", cost: cost))
                    }
                }
            }
        }
        let usage = collector.snapshot
        #expect(usage.requestCount == 200)
        #expect(usage.unpricedRequestCount == 100)
        #expect(usage.knownCostSubtotal == 50)
        #expect(!usage.isComplete)
    }

    @Test("task board replacements are atomic: a snapshot is always one whole board")
    func taskBoardSnapshotsAreWhole() async {
        let board = AgentTaskBoard.shared
        let boards: [[[String: Any]]] = (0..<4).map { generation in
            (0..<10).map { ["title": "g\(generation)-\($0)", "status": generation.isMultiple(of: 2) ? "completed" : "weird"] }
        }
        await withTaskGroup(of: Bool.self) { group in
            for writer in 0..<4 {
                group.addTask {
                    for _ in 0..<200 { board.replace(with: boards[writer]) }
                    return true
                }
            }
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<400 {
                        let snapshot = board.snapshot
                        guard let first = snapshot.first?["title"] else { continue }
                        let generation = first.prefix(2)
                        // Normalization happens inside the lock, so a reader
                        // never sees a half-written or unnormalized board.
                        if snapshot.count != 10 || snapshot.contains(where: { !($0["title"] ?? "").hasPrefix(generation) }) { return false }
                        if snapshot.contains(where: { $0["status"] != "completed" && $0["status"] != "pending" }) { return false }
                    }
                    return true
                }
            }
            for await ok in group { #expect(ok) }
        }
        board.replace(with: [])
        #expect(board.snapshot.isEmpty)
    }

    @Test("in-memory credential store keeps saves and deletes consistent across threads")
    func inMemoryCredentialStoreConcurrent() async {
        let store = InMemoryCredentialStore()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask {
                    _ = store.saveSecret("value-\(index)", forReference: "ref-\(index)")
                    if index.isMultiple(of: 2) { _ = store.deleteSecret(forReference: "ref-\(index)") }
                }
            }
        }
        for index in 0..<64 {
            let value = store.secret(forReference: "ref-\(index)")
            #expect(value == (index.isMultiple(of: 2) ? nil : "value-\(index)"))
        }
    }
}
