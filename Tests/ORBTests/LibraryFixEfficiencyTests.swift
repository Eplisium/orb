import Foundation
import Observation
import SQLite3
import Testing

@testable import ORB
@testable import ORBCore

/*
 Efficiency regressions for the registered Library. Every test uses a disposable
 SQLite catalog and asset root; no shared store, Keychain or network.

 These pin WASTE removal only. Ordering, reservations and fail-closed validation
 are covered by the LibraryOwnership*, RegisteredLibraryProtocol and Asset* suites
 and must stay green unchanged.
 */

@Suite("Library efficiency", .serialized)
@MainActor
struct LibraryFixEfficiencyTests {
    @Test("The Library view filters and sorts once per body, not once per reader")
    func visibleIsComputedOncePerBody() throws {
        let source = try ORBSourceTree.readOrThrow("LibraryView.swift")
        let start = try #require(source.range(of: "var body: some View {"))
        let end = try #require(source.range(of: "// MARK: Toolbar"))
        let body = String(source[start.upperBound..<end.lowerBound])
        #expect(body.components(separatedBy: "let shown = visible").count == 2)
        #expect(body.contains("toolbar(shown)"))
        #expect(body.contains("content(shown)"))
        #expect(body.contains(".onChange(of: shown.map(\\.id))"))
        // The render builders take the evaluated list instead of re-deriving it.
        #expect(source.contains("private func toolbar(_ shown: [SavedCreation]) -> some View"))
        #expect(source.contains("private func content(_ shown: [SavedCreation]) -> some View"))
        for rederived in ["ForEach(visible)", "visible.isEmpty", "shown: visible.count", "onChange(of: visible"] {
            #expect(!source.contains(rederived), "render path re-derives the list: \(rederived)")
        }
        #expect(source.components(separatedBy: "query.apply(to:").count == 2)
    }

    @Test("A no-change maintenance pass publishes nothing; a real change still does")
    func unchangedMaintenanceDoesNotInvalidateObservers() async throws {
        let f = try LibraryFixFixture(); defer { f.cleanUp() }
        let item = try await f.save("observed")
        await f.store.retryMaintenance()
        #expect(f.store.exportWarning == nil)
        #expect(f.store.cleanupWarning == nil)

        let creations = LibraryFixFlag(), status = LibraryFixFlag(), warnings = LibraryFixFlag()
        withObservationTracking {
            _ = f.store.creations
        } onChange: {
            creations.set()
        }
        withObservationTracking {
            _ = f.store.reclamationStatus
        } onChange: {
            status.set()
        }
        withObservationTracking {
            _ = f.store.exportWarning
            _ = f.store.cleanupWarning
        } onChange: {
            warnings.set()
        }
        for _ in 0..<3 { await f.store.retryMaintenance() }
        #expect(!creations.isSet, "an unchanged tick must not invalidate every Library view")
        #expect(!status.isSet)
        #expect(!warnings.isSet)
        #expect(f.store.creations == [item])

        // Another window commits: the same pass must adopt and publish it.
        f.clock.date = f.clock.date.addingTimeInterval(1)
        let other = try await f.save("second window", in: f.secondStore())
        #expect(f.store.creations == [item])
        await f.store.retryMaintenance()
        #expect(creations.isSet)
        #expect(f.store.creations == [other, item])
    }

    @Test("A repeated identical warning is published once and clears once")
    func repeatedWarningIsNotRepublished() async throws {
        let f = try LibraryFixFixture(); defer { f.cleanUp() }
        _ = try await f.save("warned")
        let binding = f.root.appendingPathComponent(".creations.json.orb-assets")
        let original = try Data(contentsOf: binding)
        try Data("foreign binding".utf8).write(to: binding)
        await f.store.retryMaintenance()
        let warning = try #require(f.store.exportWarning)

        let repeated = LibraryFixFlag()
        withObservationTracking {
            _ = f.store.exportWarning
        } onChange: {
            repeated.set()
        }
        await f.store.retryMaintenance()
        #expect(f.store.exportWarning == warning)
        #expect(!repeated.isSet)

        try original.write(to: binding)
        await f.store.retryMaintenance()
        #expect(repeated.isSet)
        #expect(f.store.exportWarning == nil)
    }
}

final class LibraryFixFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@MainActor
final class LibraryFixClock {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
}

@MainActor
final class LibraryFixFixture {
    let root: URL
    let databaseURL: URL
    let index: URL
    let db: DatabaseManager
    let assets: AssetStore
    let clock: LibraryFixClock
    let store: SavedCreationsStore

    init() throws {
        root = ORBTestScratch.root.appendingPathComponent("ORB-library-fix-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        databaseURL = root.appendingPathComponent("catalog.sqlite3")
        index = root.appendingPathComponent("creations.json")
        db = DatabaseManager(path: databaseURL.path)
        try #require(db.launchFailure == nil)
        assets = AssetStore(baseDirectory: root.appendingPathComponent("Assets"), database: db)
        let clock = LibraryFixClock()
        self.clock = clock
        store = try SavedCreationsStore(assetStore: assets, indexURL: index, now: { clock.date })
    }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }
    func secondStore() throws -> SavedCreationsStore {
        try SavedCreationsStore(assetStore: assets, indexURL: index, now: { self.clock.date })
    }
    func save(_ text: String, in target: SavedCreationsStore? = nil) async throws -> SavedCreation {
        try await (target ?? store).save(
            Data(text.utf8), mimeType: "text/plain", kind: .transcript,
            modelID: "offline/library-fix", prompt: nil)
    }
}
