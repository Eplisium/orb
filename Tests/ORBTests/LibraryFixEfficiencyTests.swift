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

@Suite("Library revision checks", .serialized)
@MainActor
struct LibraryFixRevisionTests {
    private func detail(_ work: () throws -> Void) -> String? {
        do {
            try work()
            return nil
        } catch SavedCreationsError.unavailable(let detail) {
            return detail
        } catch {
            return "unexpected: \(error)"
        }
    }

    @Test("Revision check and bump keep their errors for a missing, retired, foreign, stale or exhausted manifest")
    func revisionFailuresAreUnchanged() async throws {
        let f = try LibraryFixFixture(); defer { f.cleanUp() }
        _ = try await f.save("one")
        let id = try f.manifestID()
        #expect(try f.revision() == 1)
        let identity = "Unknown or foreign Library identity"
        let stale = "Library changed in another window; Refresh before editing"

        #expect(detail { try f.db.requireLibraryRevision(id, 1) } == nil)
        #expect(detail { try f.db.requireLibraryRevision(id, 0) } == stale)
        #expect(detail { try f.db.requireLibraryRevision(id, 2) } == stale)
        #expect(detail { try f.db.requireLibraryRevision(UUID(), 1) } == identity)
        #expect(detail { try f.db.bumpLibraryRevision(UUID()) } == identity)

        try f.db.libraryExecute("UPDATE library_manifests SET state='retired' WHERE manifest_id=?;", [id.uuidString])
        #expect(detail { try f.db.requireLibraryRevision(id, 1) } == identity)
        #expect(detail { try f.db.bumpLibraryRevision(id) } == identity)
        try f.db.libraryExecute("UPDATE library_manifests SET state='registered' WHERE manifest_id=?;", [id.uuidString])

        let catalog = try #require(f.db.libraryRows("SELECT catalog_id FROM library_manifests;").first?.first)
        try f.db.libraryExecute("UPDATE library_manifests SET catalog_id=? WHERE manifest_id=?;", [UUID().uuidString, id.uuidString])
        #expect(detail { try f.db.requireLibraryRevision(id, 1) } == identity)
        #expect(detail { try f.db.bumpLibraryRevision(id) } == identity)
        try f.db.libraryExecute("UPDATE library_manifests SET catalog_id=? WHERE manifest_id=?;", [catalog, id.uuidString])
        #expect(try f.revision() == 1, "a refused bump must not move the revision")

        try f.db.withAssetReservation { try f.db.bumpLibraryRevision(id) }
        #expect(try f.revision() == 2)
        #expect(detail { try f.db.requireLibraryRevision(id, 1) } == stale)
        #expect(detail { try f.db.requireLibraryRevision(id, 2) } == nil)

        try f.db.libraryExecute("UPDATE library_manifests SET revision=? WHERE manifest_id=?;", [String(Int64.max), id.uuidString])
        #expect(detail { try f.db.requireLibraryRevision(id, Int64.max) } == nil)
        #expect(detail { try f.db.bumpLibraryRevision(id) } == "Library revision is exhausted")
        #expect(try f.revision() == Int64.max)
    }

    @Test("Checking or bumping the revision never reads a creation row, however many exist")
    func revisionIsReadFromTheManifestRowAlone() async throws {
        let f = try LibraryFixFixture(); defer { f.cleanUp() }
        let id = try f.manifestID()
        let seeded = try f.seedCreations(400, manifestID: id)
        #expect(try f.revision() == 1)
        await f.store.retryMaintenance()
        #expect(f.store.creations.count == 400)
        #expect(Set(f.store.creations.map(\.id)) == seeded)

        // Any statement that reads library_creations now fails to prepare.
        sqlite3_set_authorizer(
            f.db.db,
            { _, operation, table, _, _, _ in
                if operation == SQLITE_READ, let table, String(cString: table) == "library_creations" { return SQLITE_DENY }
                return SQLITE_OK
            }, nil)
        defer { sqlite3_set_authorizer(f.db.db, nil, nil) }
        #expect(throws: Error.self) { _ = try f.db.librarySnapshot(id) }
        try f.db.requireLibraryRevision(id, 1)
        #expect(detail { try f.db.requireLibraryRevision(id, 0) } == "Library changed in another window; Refresh before editing")
        try f.db.withAssetReservation { try f.db.bumpLibraryRevision(id) }
        #expect(try f.revision() == 2)
    }

    @Test("Save, delete, Undo and finalize keep exact revisions with many creations present")
    func mutationsWithManyCreations() async throws {
        let f = try LibraryFixFixture(); defer { f.cleanUp() }
        let id = try f.manifestID()
        let seeded = try f.seedCreations(400, manifestID: id)
        await f.store.retryMaintenance()
        #expect(f.store.creations.count == 400)

        f.clock.date = f.clock.date.addingTimeInterval(1)
        let item = try await f.save("newest")
        #expect(try f.revision() == 2)
        #expect(f.store.creations.first == item)
        #expect(f.store.creations.count == 401)

        let removal = try await f.store.removeWithUndo(ids: [item.id])
        #expect(removal.creations == [item])
        #expect(try f.revision() == 3)
        #expect(f.store.creations.count == 400)

        try await f.store.restore(removal.token)
        #expect(try f.revision() == 4)
        #expect(f.store.creations.count == 401)
        #expect(f.store.creations.first == item)

        let second = try await f.store.removeWithUndo(ids: [item.id])
        try await f.store.finalize(second.token)
        #expect(try f.revision() == 5)
        #expect(Set(f.store.creations.map(\.id)) == seeded)
        #expect(f.store.exportWarning == nil)
        #expect(f.store.cleanupWarning == nil)
        let exported = try #require(f.db.libraryRows("SELECT exported_revision FROM library_manifests;").first?.first)
        #expect(exported == "5")

        // A second window holding the old revision is still refused.
        let stale = try f.secondStore()
        _ = try await f.save("moves the revision")
        await #expect(throws: Error.self) { _ = try await f.save("stale writer", in: stale) }
        await #expect(throws: Error.self) { _ = try await stale.removeWithUndo(ids: [try #require(seeded.first)]) }
        #expect(try f.revision() == 6)
    }

    @Test("A save or delete still refuses a Library with an undecodable creation row before writing anything")
    func mutationsStillValidateEveryPayload() async throws {
        let f = try LibraryFixFixture(); defer { f.cleanUp() }
        let item = try await f.save("kept")
        try f.db.libraryExecute("UPDATE library_creations SET payload=? WHERE creation_id=?;", ["not-json", item.id.uuidString])

        await #expect(throws: Error.self) { _ = try await f.save("must not commit") }
        #expect(try f.db.libraryRows("SELECT operation_id FROM library_imports;").isEmpty)
        #expect(try f.db.libraryRows("SELECT creation_id FROM library_creations;") == [[item.id.uuidString]])
        #expect(try f.db.loadAssetRecordsChecked(checksum: AssetStore.sha256Hex(Data("must not commit".utf8))).isEmpty)

        await #expect(throws: Error.self) { _ = try await f.store.removeWithUndo(ids: [item.id]) }
        #expect(try f.db.libraryRows("SELECT token FROM library_undo;").isEmpty)
        #expect(try f.db.libraryRows("SELECT creation_id FROM library_creations;") == [[item.id.uuidString]])
        #expect(try f.revision() == 1)
        #expect(f.store.creations == [item])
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
    func manifestID() throws -> UUID {
        let rows = try db.libraryRows("SELECT manifest_id FROM library_manifests;")
        try #require(rows.count == 1)
        return try #require(UUID(uuidString: rows[0][0]))
    }
    func revision() throws -> Int64 {
        let text = try #require(db.libraryRows("SELECT revision FROM library_manifests;").first?.first)
        return try #require(Int64(text))
    }
    /// Registers many creations the way a committed publication does (payload
    /// rows plus one revision bump) without writing an asset file for each.
    func seedCreations(_ count: Int, manifestID: UUID) throws -> Set<UUID> {
        var ids: Set<UUID> = []
        try db.withAssetReservation {
            for offset in 0..<count {
                let checksum = AssetStore.sha256Hex(Data("library-fix-seed-\(offset)".utf8))
                let item = SavedCreation(
                    id: UUID(), kind: .transcript, modelID: "offline/seed-\(offset % 7)", prompt: "seed \(offset)",
                    mimeType: "text/plain", createdAt: clock.date.addingTimeInterval(-Double(offset + 1)),
                    assetPath: AssetStore.relativePath(forChecksum: checksum, mimeType: "text/plain"), checksum: checksum)
                try db.insertLibraryCreation(item, manifestID: manifestID)
                ids.insert(item.id)
            }
            try db.bumpLibraryRevision(manifestID)
        }
        return ids
    }
    func save(_ text: String, in target: SavedCreationsStore? = nil) async throws -> SavedCreation {
        try await (target ?? store).save(
            Data(text.utf8), mimeType: "text/plain", kind: .transcript,
            modelID: "offline/library-fix", prompt: nil)
    }
}
