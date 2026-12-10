import Darwin
import Foundation
import SQLite3
import Synchronization

private final class TestDatabaseCleanupRegistry: Sendable {
    static let shared = TestDatabaseCleanupRegistry()

    private struct State {
        var paths: Set<String> = []
        var registeredExitHandler = false
    }
    private let state = Mutex(State())

    func register(_ path: String) {
        state.withLock { state in
            state.paths.insert(path)
            if !state.registeredExitHandler {
                state.registeredExitHandler = true
                atexit(cleanupORBTestDatabasesAtExit)
            }
        }
    }

    func unregister(_ path: String) {
        _ = state.withLock { $0.paths.remove(path) }
    }

    func cleanup(_ path: String) {
        unregister(path)
        removeFiles(at: path)
    }

    func cleanup() {
        let registeredPaths = state.withLock { state in
            let registered = state.paths
            state.paths.removeAll()
            return registered
        }
        for path in registeredPaths { removeFiles(at: path) }
    }

    private func removeFiles(at path: String) {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + "-wal")
        try? FileManager.default.removeItem(atPath: path + "-shm")
        try? FileManager.default.removeItem(atPath: path + ".orb-initializing")
    }
}

private func cleanupORBTestDatabasesAtExit() {
    TestDatabaseCleanupRegistry.shared.cleanup()
}

enum DatabaseManagerError: Error, LocalizedError {
    case operationFailed(String)
    case notAvailable

    var errorDescription: String? {
        switch self {
        case .operationFailed(let message): return "Database operation failed: \(message)"
        case .notAvailable: return "The local database is unavailable for this session."
        }
    }
}

/// Describes why ORB fell back to a non-persistent database at launch.
package struct DatabaseLaunchFailure: Equatable, Sendable {
    package let title: String
    package let detail: String
    /// Main-file path of a complete byte-verified COPY of the observed file set.
    /// Originals remain in place. This is not a consistent SQLite snapshot.
    let backupPath: String?
}

/// `@unchecked Sendable`: one SQLite connection opened with
/// `SQLITE_OPEN_FULLMUTEX` is shared across threads. Invariant: every write and
/// every transaction goes through `locked` / `withImmediateTransaction` (which
/// take the recursive `dbLock`; transactions also hold SQLite's connection
/// mutex), so no statement from another thread can run inside an open
/// transaction and be rolled back with it.
package final class DatabaseManager: @unchecked Sendable {
    package static let shared = DatabaseManager()
    /// Highest `PRAGMA user_version` this build understands. Bump only for a
    /// real schema migration; additive indexes and columns keep it unchanged.
    /// A database stamped higher was written by a newer ORB and is refused.
    static let schemaVersion: Int32 = 7
    private(set) var db: OpaquePointer?
    private let dbPath: String
    private let deletesDatabaseOnDeinit: Bool
    private let recoveryBackup: DatabaseRecoveryBackup
    /// Serializes every multi-statement operation. Asset saves and agent
    /// memory runs reach this manager from background tasks while conversation
    /// saves run on the main thread; without this lock a background statement
    /// can interleave inside another thread's open transaction. Recursive so
    /// the save helpers can call each other while holding it.
    let dbLock = NSRecursiveLock()
    private var assetReservationActive = false

    func requireAssetReservation() throws {
        dbLock.lock(); defer { dbLock.unlock() }
        guard assetReservationActive, let db, sqlite3_get_autocommit(db) == 0 else {
            throw DatabaseManagerError.operationFailed("Ownership transition requires a catalog reservation")
        }
    }

    /// No suspension is permitted while holding this reservation. The SQLite
    /// writer lock, not merely dbLock, excludes other connections/processes.
    /// Like job recovery, it also holds SQLite's connection mutex, so a
    /// single-statement writer on another thread that skips dbLock waits for
    /// COMMIT/ROLLBACK instead of joining (and being rolled back with) it.
    func withAssetReservation<T>(_ work: () throws -> T) throws -> T {
        try locked {
            guard let db, launchFailure == nil else { throw DatabaseManagerError.notAvailable }
            guard !assetReservationActive, sqlite3_get_autocommit(db) != 0 else {
                throw DatabaseManagerError.operationFailed("Asset operations cannot join an outer transaction")
            }
            assetReservationActive = true
            defer { assetReservationActive = false }
            return try withImmediateTransaction(work)
        }
    }

    /// Runs one statement (or a short read-modify-write) under `dbLock`.
    /// Every single-statement writer goes through this so it can never execute
    /// inside another thread's open transaction.
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        dbLock.lock()
        defer { dbLock.unlock() }
        return try body()
    }

    /// `BEGIN IMMEDIATE` … `COMMIT`, rolled back if `work` throws. Holds
    /// `dbLock` and SQLite's recursive connection mutex for the whole
    /// transaction, so statements from other threads — including legacy
    /// writers outside this file that do not take `dbLock` — wait rather than
    /// interleave. `work` must not suspend or wait on another thread that uses
    /// this database.
    func withImmediateTransaction<T>(_ work: () throws -> T) throws -> T {
        try locked {
            guard let db else { throw DatabaseManagerError.notAvailable }
            let connectionMutex = sqlite3_db_mutex(db)
            if let connectionMutex { sqlite3_mutex_enter(connectionMutex) }
            defer { if let connectionMutex { sqlite3_mutex_leave(connectionMutex) } }
            guard sqlite3_get_autocommit(db) != 0 else {
                ORBLog.db.fault("transaction refused: one is already open on this connection")
                throw DatabaseManagerError.operationFailed("A transaction is already open on this connection")
            }
            let interval = ORBLog.signposter.beginInterval("db transaction")
            defer { ORBLog.signposter.endInterval("db transaction", interval) }
            try execChecked("BEGIN IMMEDIATE;")
            do {
                let result = try work()
                try execChecked("COMMIT;")
                return result
            } catch {
                let code = sqlite3_extended_errcode(db)
                try? execChecked("ROLLBACK;")
                ORBLog.db.error("transaction rolled back error=\(ORBLog.kind(of: error), privacy: .public) sqlite=\(code, privacy: .public)")
                throw error
            }
        }
    }
    /// Set when the on-disk database could not be opened or migrated; ORB then
    /// degrades to a non-persistent in-memory database instead of crashing.
    private(set) var launchFailure: DatabaseLaunchFailure?
    /// The launch failure from the most recently constructed manager, for UI
    /// presentation. (The shared manager is constructed before SwiftUI exists.)
    package static var lastLaunchFailure: DatabaseLaunchFailure? {
        get { lastLaunchFailureStorage.withLock { $0 } }
        set { lastLaunchFailureStorage.withLock { $0 = newValue } }
    }
    private static let lastLaunchFailureStorage = Mutex<DatabaseLaunchFailure?>(nil)

    init(path: String? = nil, recoveryBackup: DatabaseRecoveryBackup = DatabaseRecoveryBackup()) {
        self.recoveryBackup = recoveryBackup
        if let path {
            dbPath = path
            deletesDatabaseOnDeinit = false
        } else if Self.isRunningTests {
            dbPath =
                FileManager.default.temporaryDirectory
                .appendingPathComponent("ORB-tests-\(UUID().uuidString).sqlite3").path
            deletesDatabaseOnDeinit = true
        } else {
            let appSupport = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let appDir = appSupport.appendingPathComponent("ORB", isDirectory: true)
            try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
            dbPath = appDir.appendingPathComponent("favorites.sqlite3").path
            deletesDatabaseOnDeinit = false
        }

        if deletesDatabaseOnDeinit {
            TestDatabaseCleanupRegistry.shared.register(dbPath)
        }
        // Capture provenance BEFORE any schema migration. An empty old file or
        // an old catalog with no rows is never evidence of a new database.
        let bootstrap = Self.reserveCatalogInitialization(at: dbPath)
        defer {
            if bootstrap.descriptor >= 0 {
                flock(bootstrap.descriptor, LOCK_UN)
                close(bootstrap.descriptor)
            }
        }
        openDatabase()
        if launchFailure == nil && (bootstrap.created || dbPath == ":memory:") {
            // Failure leaves no claim; ordinary migration proceeds conservatively.
            // Never reconstruct a missing claim from an empty schema later.
            try? captureNewCatalogOrigin()
        }
        createTables()
        if let launchFailure {
            Self.lastLaunchFailure = launchFailure
        }
    }

    /// Files owned by this connection, including SQLite's transient sidecars.
    var storageFileURLs: [URL] {
        guard dbPath != ":memory:" else { return [] }
        return ["", "-wal", "-shm", "-journal", ".orb-initializing"].map { URL(fileURLWithPath: dbPath + $0) }
    }

    /// Reserved storage trees, including failed/partial corruption copies. Guard
    /// descendants too, even before the container exists or during memory fallback.
    var storageDirectoryURLs: [URL] {
        guard dbPath != ":memory:" else { return [] }
        return [DatabaseRecoveryBackup.container(for: URL(fileURLWithPath: dbPath))]
    }

    /// flock serializes cooperating initializers before SQLite has a schema. The
    /// stable lock sidecar is never unlinked during normal operation. Do not flock
    /// the DB itself: closing that descriptor can release SQLite's process-wide
    /// POSIX locks held by another live connection.
    private static func reserveCatalogInitialization(at path: String) -> (descriptor: Int32, created: Bool) {
        guard path != ":memory:" else { return (-1, false) }
        let canonicalPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let descriptor = open(canonicalPath + ".orb-initializing", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return (-1, false) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            close(descriptor)
            return (-1, false)
        }
        let sidecarsAbsent = ["-wal", "-shm", "-journal"].allSatisfy {
            (try? FileManager.default.attributesOfItem(atPath: path + $0)) == nil
        }
        // Only the O_EXCL winner may capture an origin. Existing empty files are
        // deliberately legacy, including a crash between allocation and capture.
        let newFile = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard newFile >= 0 else { return (descriptor, false) }
        close(newFile) // Before SQLite opens this newly allocated inode.
        return (descriptor, sidecarsAbsent)
    }

    private func captureNewCatalogOrigin() throws {
        try execChecked("BEGIN IMMEDIATE;")
        do {
            guard try libraryRows("SELECT 1 FROM sqlite_master LIMIT 1;").isEmpty,
                try libraryRows("PRAGMA user_version;").first?.first == "0"
            else {
                try execChecked("ROLLBACK;")
                return
            }
            try execChecked(
                """
                CREATE TABLE asset_catalog_origin (
                  singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                  identity TEXT NOT NULL, version INTEGER NOT NULL, database_path TEXT NOT NULL);
                """)
            try libraryExecute(
                "INSERT INTO asset_catalog_origin VALUES (1,?,1,?);",
                [UUID().uuidString, catalogStorageIdentity])
            try execChecked("COMMIT;")
        } catch {
            try? execChecked("ROLLBACK;")
            throw error
        }
    }

    var catalogStorageIdentity: String {
        storageFileURLs.first?.resolvingSymlinksInPath().standardizedFileURL.path ?? ":memory:"
    }

    package var testDatabasePath: String? {
        deletesDatabaseOnDeinit ? dbPath : nil
    }

    static func cleanupTestDatabaseForTesting(at path: String) {
        TestDatabaseCleanupRegistry.shared.cleanup(path)
    }

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.processName.contains("ORBPackageTests")
            || ProcessInfo.processInfo.processName == "swiftpm-testing-helper"
            || CommandLine.arguments.first?.contains("ORBPackageTests") == true
            || CommandLine.arguments.first?.contains(".xctest") == true
            || NSClassFromString("XCTestCase") != nil
            || Bundle.main.bundleURL.pathExtension == "xctest"
    }

    private func openDatabase() {
        // FULLMUTEX: the connection is used from the main thread and from
        // background tasks (AssetStore, agent memory), so the SQLite API
        // itself must be serialized. System SQLite here is THREADSAFE=2.
        let openResult = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        if openResult != SQLITE_OK {
            ORBLog.db.error("open failed sqlite=\(openResult, privacy: .public) path=\(self.dbPath, privacy: .private); using in-memory fallback")
            let failed = db
            let msg = failed.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(failed)
            db = nil
            // A failed open must never take the app down. Degrade to an
            // in-memory database so ORB still works (without persistence).
            if sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
                launchFailure = DatabaseLaunchFailure(
                    title: "Database Unavailable",
                    detail:
                        "ORB could not open its local database at \(dbPath) (\(msg)). ORB is running with a temporary in-memory database, so data will not persist for this session.",
                    backupPath: nil
                )
            } else {
                db = nil
                launchFailure = DatabaseLaunchFailure(
                    title: "Database Unavailable",
                    detail: "ORB could not open its local database at \(dbPath) (\(msg)). Data features are disabled for this session.",
                    backupPath: nil
                )
            }
            return
        }
        applyBusyTimeout()
        // Read the stamp before anything (journal mode, migrations, the
        // version write) can modify the file. A newer ORB's database is left
        // byte-for-byte untouched: this build must not run old code over
        // tables it does not understand or stamp the version back down.
        let storedVersion = Self.storedSchemaVersion(db)
        if let stored = storedVersion, stored > Self.schemaVersion {
            ORBLog.db.error("refusing newer schema \(stored, privacy: .public) > \(Self.schemaVersion, privacy: .public); left untouched")
            sqlite3_close(db)
            db = nil
            let opened = sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
            if !opened {
                sqlite3_close(db)
                db = nil
            }
            launchFailure = DatabaseLaunchFailure(
                title: "Database From a Newer ORB",
                detail:
                    "Your ORB database was last used by a newer version of ORB (schema \(stored); this version supports up to \(Self.schemaVersion)). ORB left it untouched. \(opened ? "This session uses a temporary in-memory database, so nothing you do now will be saved." : "Data features are disabled for this session.") Quit and open the newer ORB to keep using your data.",
                backupPath: nil
            )
            if opened { exec("PRAGMA foreign_keys=ON;") }
            return
        }
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA foreign_keys=ON;")
        ORBLog.db.info("opened schema=\(storedVersion ?? -1, privacy: .public) path=\(self.dbPath, privacy: .private)")
    }

    /// `PRAGMA user_version`, or nil when it cannot be read (an unreadable or
    /// non-SQLite file then fails later through the ordinary recovery path).
    static func storedSchemaVersion(_ db: OpaquePointer?) -> Int32? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(stmt, 0)
    }

    /// Current `PRAGMA user_version` of the open connection.
    var schemaVersionOnDisk: Int32? {
        locked { Self.storedSchemaVersion(db) }
    }

    /// Bytes used by the database file and its WAL/SHM sidecars (0 for the
    /// in-memory fallback). For the Storage UI's before/after display.
    package var storageByteCount: Int64 {
        storageFileURLs.prefix(3).reduce(Int64(0)) { total, url in
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }

    /// Reclaims space left by deleted rows (inline images make this large):
    /// checkpoints the WAL into the main file, rebuilds it with VACUUM, then
    /// truncates the WAL. Blocking; call it off the main thread. Holds `dbLock`
    /// and the connection mutex throughout, so other threads wait instead of
    /// failing, and refuses to run inside an open transaction.
    package func compact() throws {
        try locked {
            guard let db, launchFailure == nil else { throw DatabaseManagerError.notAvailable }
            let connectionMutex = sqlite3_db_mutex(db)
            if let connectionMutex { sqlite3_mutex_enter(connectionMutex) }
            defer { if let connectionMutex { sqlite3_mutex_leave(connectionMutex) } }
            guard sqlite3_get_autocommit(db) != 0 else {
                throw DatabaseManagerError.operationFailed("Compaction cannot run inside a transaction")
            }
            try execChecked("PRAGMA wal_checkpoint(TRUNCATE);")
            try execChecked("VACUUM;")
            try execChecked("PRAGMA wal_checkpoint(TRUNCATE);")
        }
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            if let e = err { sqlite3_free(e) }
        }
    }

    func execChecked(_ sql: String) throws {
        guard let db else { throw DatabaseManagerError.notAvailable }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? currentError()
            if let error { sqlite3_free(error) }
            throw DatabaseManagerError.operationFailed(message)
        }
    }

    func currentError() -> String {
        db.map { String(cString: sqlite3_errmsg($0)) } ?? "database is unavailable"
    }

    func requireDone(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseManagerError.operationFailed(currentError())
        }
    }

    private func createTables() {
        createTablesCore(retryingAfterFailure: false)
    }

    private func createTablesCore(retryingAfterFailure: Bool) {
        exec(
            """
            CREATE TABLE IF NOT EXISTS favorites (
                model_id TEXT PRIMARY KEY,
                added_at REAL NOT NULL,
                notes TEXT DEFAULT ''
            );
            """)
        exec(
            """
            CREATE TABLE IF NOT EXISTS test_results (
                id TEXT PRIMARY KEY,
                scenario_id TEXT NOT NULL,
                scenario_title TEXT NOT NULL,
                category TEXT NOT NULL,
                model_id TEXT NOT NULL,
                response TEXT NOT NULL,
                prompt_tokens INTEGER DEFAULT 0,
                completion_tokens INTEGER DEFAULT 0,
                total_tokens INTEGER DEFAULT 0,
                cost REAL DEFAULT 0,
                latency_ms INTEGER DEFAULT 0,
                success INTEGER DEFAULT 0,
                error_message TEXT,
                output_path TEXT,
                timestamp REAL NOT NULL
            );
            """)
        exec(
            """
            CREATE TABLE IF NOT EXISTS custom_tests (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                subtitle TEXT NOT NULL,
                icon TEXT NOT NULL,
                category TEXT NOT NULL,
                system_prompt TEXT NOT NULL,
                user_prompt TEXT NOT NULL,
                notes TEXT DEFAULT '',
                created_at REAL NOT NULL
            );
            """)
        exec(
            """
            CREATE TABLE IF NOT EXISTS conversations (
                id TEXT PRIMARY KEY,
                mode TEXT NOT NULL,
                model_id TEXT NOT NULL,
                title TEXT NOT NULL,
                system_prompt TEXT DEFAULT '',
                total_cost REAL DEFAULT 0,
                total_tokens INTEGER DEFAULT 0,
                agent_history_json TEXT DEFAULT '[]',
                created_at REAL NOT NULL
            );
            """)
        exec(
            """
            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL,
                role TEXT NOT NULL,
                content TEXT NOT NULL,
                tool_calls_json TEXT,
                tool_call_id TEXT,
                tool_name TEXT,
                sort_order INTEGER NOT NULL,
                created_at REAL NOT NULL,
                status TEXT NOT NULL DEFAULT 'complete',
                finish_reason TEXT,
                error_message TEXT,
                parts_json TEXT,
                images_json TEXT,
                FOREIGN KEY (conversation_id) REFERENCES conversations(id) ON DELETE CASCADE
            );
            """)
        do {
            try execChecked(
                """
                CREATE TABLE IF NOT EXISTS model_notes (
                    model_id TEXT PRIMARY KEY,
                    notes TEXT NOT NULL DEFAULT ''
                );
                """)
            try execChecked(
                """
                INSERT OR IGNORE INTO model_notes (model_id, notes)
                SELECT model_id, notes FROM favorites WHERE notes != '';
                """)
            // Phase D: durable agent memories for remember/recall.
            try execChecked(
                """
                CREATE TABLE IF NOT EXISTS agent_memories (
                    id TEXT PRIMARY KEY,
                    content TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
                """)
            try addColumnIfMissing(table: "messages", column: "status", definition: "TEXT NOT NULL DEFAULT 'complete'")
            // Test Suite W1 (TESTS-10/12): additive, nullable; old rows read as nil.
            try addColumnIfMissing(table: "test_results", column: "ttft_ms", definition: "INTEGER")
            try addColumnIfMissing(table: "test_results", column: "tokens_per_sec", definition: "REAL")
            try addColumnIfMissing(table: "custom_tests", column: "options_json", definition: "TEXT")
            try addColumnIfMissing(table: "messages", column: "finish_reason", definition: "TEXT")
            try addColumnIfMissing(table: "messages", column: "error_message", definition: "TEXT")
            // A1: multimodal persistence — attachment wire parts + generated images.
            try addColumnIfMissing(table: "messages", column: "parts_json", definition: "TEXT")
            try addColumnIfMissing(table: "messages", column: "images_json", definition: "TEXT")
            // W05/F07: structured reasoning blocks (`reasoning_details`), kept
            // separately from the display `reasoning` summary so opaque
            // signature/encrypted payloads survive restarts byte-exact.
            try addColumnIfMissing(table: "messages", column: "reasoning_details_json", definition: "TEXT")
            // Displayable reasoning is independent of opaque wire details. Keep
            // it when reopening a conversation instead of losing the disclosure.
            try addColumnIfMissing(table: "messages", column: "reasoning", definition: "TEXT")
            try addColumnIfMissing(table: "messages", column: "reasoning_started_at", definition: "REAL")
            try addColumnIfMissing(table: "messages", column: "reasoning_duration_seconds", definition: "REAL")
            try addColumnIfMissing(table: "messages", column: "transcript_json", definition: "TEXT")
            // Wave 1: per-reply usage (tokens, cost, tok/s).
            try addColumnIfMissing(table: "messages", column: "usage_json", definition: "TEXT")
            // W06: durable media jobs and assets. Additive migrations only —
            // existing tables are never altered or dropped and legacy rows
            // keep loading.
            try execChecked(
                """
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY,
                    remote_id TEXT,
                    kind TEXT NOT NULL,
                    submission_state TEXT NOT NULL,
                    polling_state TEXT NOT NULL,
                    remote_status TEXT,
                    conversation_id TEXT,
                    message_id TEXT,
                    model_id TEXT,
                    usage_cost REAL,
                    recoverable_error TEXT,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                """)
            try execChecked("CREATE INDEX IF NOT EXISTS idx_jobs_remote_id ON jobs(remote_id);")
            try execChecked(
                """
                CREATE TABLE IF NOT EXISTS assets (
                    id TEXT PRIMARY KEY,
                    relative_path TEXT NOT NULL,
                    remote_reference TEXT,
                    mime_type TEXT,
                    size_bytes INTEGER NOT NULL,
                    checksum TEXT NOT NULL,
                    job_id TEXT,
                    message_id TEXT,
                    retention TEXT NOT NULL DEFAULT 'keep',
                    created_at REAL NOT NULL
                );
                """)
            try execChecked("CREATE INDEX IF NOT EXISTS idx_assets_checksum ON assets(checksum);")
            // W12/F10: durable experiment run records. The full Codable
            // record is stored as JSON (record_json) so nested artifact
            // checks, assertions, and spend round-trip losslessly; scalar
            // columns exist for ordering and future filtering. Additive
            // migration only — existing tables are never altered.
            try execChecked(
                """
                CREATE TABLE IF NOT EXISTS experiment_runs (
                    id TEXT PRIMARY KEY,
                    scenario_id TEXT NOT NULL,
                    scenario_title TEXT NOT NULL,
                    scenario_version INTEGER NOT NULL DEFAULT 1,
                    category TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    completion_status TEXT NOT NULL,
                    verdict TEXT NOT NULL,
                    prompt_tokens INTEGER,
                    completion_tokens INTEGER,
                    total_tokens INTEGER,
                    known_cost REAL,
                    started_at REAL NOT NULL,
                    finished_at REAL NOT NULL,
                    record_json TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
                """)
            try execChecked("CREATE INDEX IF NOT EXISTS idx_experiment_runs_started ON experiment_runs(started_at);")
            // Permanent, append-only usage/cost ledger. Rows are never deleted
            // or rewritten (INSERT OR IGNORE on a stable event id), so lifetime
            // totals survive conversation/creation deletion. cost is NULL when
            // the provider did not report one — unknown is never stored as $0.
            try execChecked(
                """
                CREATE TABLE IF NOT EXISTS usage_events (
                    id TEXT PRIMARY KEY,
                    timestamp REAL NOT NULL,
                    feature TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    cost REAL,
                    prompt_tokens INTEGER,
                    completion_tokens INTEGER,
                    total_tokens INTEGER,
                    requests INTEGER NOT NULL DEFAULT 1
                );
                """)
            try execChecked("CREATE INDEX IF NOT EXISTS idx_usage_events_ts ON usage_events(timestamp);")
            // Hot-path indexes (additive, so no version bump). Launch loads each
            // conversation's messages in order and cascades deletes by
            // conversation; without this both scan the whole messages table
            // (plus a temp B-tree sort) once per conversation.
            try execChecked("CREATE INDEX IF NOT EXISTS idx_messages_conversation ON messages(conversation_id, sort_order);")
            // Each playground loads only its own mode's sessions, newest first.
            try execChecked("CREATE INDEX IF NOT EXISTS idx_conversations_mode_created ON conversations(mode, created_at);")
            // Launch recovery marks rows still 'streaming' as interrupted. Only
            // a handful ever match, so a partial index avoids reading every
            // (often image-sized) message row on each launch.
            try execChecked("CREATE INDEX IF NOT EXISTS idx_messages_streaming ON messages(status) WHERE status = 'streaming';")
            // The Test Suite shows the newest 200 results; without this every
            // load scans (and sorts) all rows including their full responses.
            try execChecked("CREATE INDEX IF NOT EXISTS idx_test_results_timestamp ON test_results(timestamp);")
            // Media columns (jobs.prompt / jobs.saved_creation_id); additive, no version bump.
            try migrateMediaColumns()
            // Never lower the stamp (openDatabase already refused newer files).
            let previousVersion = Self.storedSchemaVersion(db) ?? 0
            if previousVersion < Self.schemaVersion {
                try execChecked("PRAGMA user_version=\(Self.schemaVersion);")
                ORBLog.db.notice("migrated schema \(previousVersion, privacy: .public) -> \(Self.schemaVersion, privacy: .public)")
            }
        } catch {
            // A failed migration must never take the app down. Swap in a
            // fresh in-memory database and surface the problem to the user
            // instead of crashing at launch. Only genuine corruption copies
            // the on-disk files; contention or other operational
            // failures (busy, locked, read-only, I/O, disk full…) leave the
            // original database and its WAL/SHM sidecars untouched.
            let primaryCode = db.map { sqlite3_errcode($0) & 0xFF } ?? SQLITE_OK
            let isCorruption = primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB
            let isContention = primaryCode == SQLITE_BUSY || primaryCode == SQLITE_LOCKED
            // swift-format-ignore
            ORBLog.db.error("migration failed sqlite=\(primaryCode, privacy: .public) corruption=\(isCorruption, privacy: .public) contention=\(isContention, privacy: .public) retry=\(retryingAfterFailure, privacy: .public); using in-memory fallback")
            sqlite3_close(db)
            db = nil
            var backupPath: String?
            var preservationDetail = ""
            if isCorruption && !retryingAfterFailure && dbPath != ":memory:" {
                do {
                    let copiedPath = try recoveryBackup.preserve(at: URL(fileURLWithPath: dbPath)).path
                    ORBLog.db.notice("corruption backup verified at \(copiedPath, privacy: .private)")
                    backupPath = copiedPath
                    preservationDetail = "The database and all observed sidecars were copied and byte-verified at \(copiedPath)."
                } catch {
                    ORBLog.db.error("corruption backup incomplete error=\(ORBLog.kind(of: error), privacy: .public)")
                    preservationDetail = "Corruption backup incomplete; no complete verified copy is available. \(error.localizedDescription)."
                }
                preservationDetail +=
                    " Original files were not moved or deleted by backup recovery and remain at their original paths; ORB will not replace them with a fresh disk database on relaunch. Copies are not a guaranteed consistent SQLite snapshot with a concurrent writer and are not guaranteed durable after power loss."
            }
            let openedFallback = sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
            if openedFallback {
                exec("PRAGMA journal_mode=WAL;")
                exec("PRAGMA foreign_keys=ON;")
            } else {
                db = nil
            }
            launchFailure = DatabaseLaunchFailure(
                title: isCorruption ? "Database Migration Failed" : "Database Unavailable",
                detail: !isCorruption
                    ? (isContention
                        ? "ORB could not open its local database because another process is using it (\(error.localizedDescription)). Your existing data was left untouched. ORB is running with a temporary in-memory database; data will not persist for this session. Quit other ORB instances or tools using the database and relaunch."
                        : "ORB could not upgrade its local database (\(error.localizedDescription)). Your existing data was left untouched. ORB is running with a temporary in-memory database; data will not persist for this session.")
                    : "ORB could not upgrade its local database (\(error.localizedDescription)). \(preservationDetail) \(openedFallback ? "ORB is running with a temporary in-memory database; data will not persist for this session." : "Data features are disabled for this session.")",
                backupPath: backupPath
            )
            if openedFallback && !retryingAfterFailure {
                createTablesCore(retryingAfterFailure: true)
            }
        }
    }

    func addColumnIfMissing(table: String, column: String, definition: String) throws {
        guard !columnExists(table: table, column: column) else { return }
        try execChecked("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
    }

    private func columnExists(table: String, column: String) -> Bool {
        guard let statement = prepare("PRAGMA table_info(\(table));") else { return false }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == column { return true }
        }
        return false
    }

    func prepare(_ sql: String) -> OpaquePointer? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            return nil
        }
        return stmt
    }

    // MARK: - Usage ledger

    /// Appends one usage event. Duplicate ids are ignored, so a retried or
    /// re-delivered completion can never double count.
    @discardableResult
    func insertUsageEvent(_ event: UsageEvent) -> Bool {
        do {
            try insertUsageEventChecked(event)
            return true
        } catch {
            return false
        }
    }

    /// Production ledger writes use this throwing path so failures are retained
    /// and surfaced rather than mistaken for successful accounting.
    func insertUsageEventChecked(_ event: UsageEvent) throws {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql = """
            INSERT INTO usage_events
            (id, timestamp, feature, model_id, cost, prompt_tokens, completion_tokens, total_tokens, requests)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO NOTHING;
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, event.id)
        sqlite3_bind_double(stmt, 2, event.timestamp.timeIntervalSince1970)
        Self.bindText(stmt, 3, event.feature)
        Self.bindText(stmt, 4, event.modelID)
        if let cost = event.cost { sqlite3_bind_double(stmt, 5, cost) } else { sqlite3_bind_null(stmt, 5) }
        for (index, value) in [event.promptTokens, event.completionTokens, event.totalTokens].enumerated() {
            if let value { sqlite3_bind_int64(stmt, Int32(6 + index), Int64(value)) } else { sqlite3_bind_null(stmt, Int32(6 + index)) }
        }
        sqlite3_bind_int64(stmt, 9, Int64(event.requests))
        try requireDone(stmt)
    }

    /// Aggregates the ledger. `grouping` is a closed enum, never caller SQL.
    ///
    /// Counts are added with `TOTAL`, which works in floating point. `SUM`
    /// raises an integer-overflow error once the stored counts pass Int64,
    /// and a failed step here would empty the whole Usage view: one absurd
    /// provider-reported token count must not hide every other row.
    func usageBuckets(_ grouping: UsageGrouping, since: Date? = nil) -> [UsageBucket] {
        let sql = """
            SELECT \(grouping.expression) AS k,
                   COALESCE(SUM(cost), 0), TOTAL(requests),
                   TOTAL(total_tokens),
                   TOTAL(CASE WHEN cost IS NULL THEN requests ELSE 0 END)
            FROM usage_events
            WHERE timestamp >= ?
            GROUP BY k ORDER BY \(grouping.order);
            """
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since?.timeIntervalSince1970 ?? 0)
        var rows: [UsageBucket] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let key = columnTextOrNil(stmt, 0) ?? "Unknown"
            rows.append(
                UsageBucket(
                    key: key, cost: sqlite3_column_double(stmt, 1),
                    requests: Self.saturatingCount(sqlite3_column_double(stmt, 2)),
                    tokens: Self.saturatingCount(sqlite3_column_double(stmt, 3)),
                    unpricedRequests: Self.saturatingCount(sqlite3_column_double(stmt, 4))))
        }
        return rows
    }

    /// A `TOTAL` as a count: exact below 2^53, pinned to the Int range above it.
    static func saturatingCount(_ total: Double) -> Int {
        guard total.isFinite else { return 0 }
        if total >= Double(Int.max) { return .max }
        if total <= Double(Int.min) { return .min }
        return Int(total)
    }

    func usageFirstEventDate() -> Date? {
        guard let stmt = prepare("SELECT MIN(timestamp) FROM usage_events;") else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
    }

    // MARK: - Favorites

    func isFavorite(_ modelId: String) -> Bool {
        let sql = "SELECT 1 FROM favorites WHERE model_id = ?;"
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, modelId)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func addFavorite(_ modelId: String) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "INSERT OR IGNORE INTO favorites (model_id, added_at) VALUES (?, ?);"
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, modelId)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        stepLoggingFailure(stmt, "addFavorite")
    }

    func removeFavorite(_ modelId: String) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "DELETE FROM favorites WHERE model_id = ?;"
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, modelId)
        stepLoggingFailure(stmt, "removeFavorite")
    }

    func toggleFavorite(_ modelId: String) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        if isFavorite(modelId) {
            removeFavorite(modelId)
        } else {
            addFavorite(modelId)
        }
    }

    package func getAllFavorites() -> [String] {
        let sql = "SELECT model_id FROM favorites ORDER BY added_at DESC;"
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append((columnTextOrNil(stmt, 0) ?? ""))
        }
        return ids
    }

    // MARK: - Notes
    package func getNotes(_ modelId: String) -> String {
        let sql = "SELECT notes FROM model_notes WHERE model_id = ?;"
        guard let stmt = prepare(sql) else { return "" }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, modelId)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return columnTextOrNil(stmt, 0) ?? ""
        }
        return ""
    }

    func setNotes(_ modelId: String, notes: String) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = """
            INSERT INTO model_notes (model_id, notes) VALUES (?, ?)
            ON CONFLICT(model_id) DO UPDATE SET notes=excluded.notes;
            """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, modelId)
        Self.bindText(stmt, 2, notes)
        stepLoggingFailure(stmt, "setNotes")
    }

    // MARK: - Agent memories (remember/recall)

    func saveMemory(content: String) throws {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql = "INSERT INTO agent_memories (id, content, created_at) VALUES (?, ?, ?);"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, UUID().uuidString)
        Self.bindText(stmt, 2, content)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        try requireDone(stmt)
    }

    /// Case-insensitive substring search, newest first. LIKE wildcards in
    /// the query are escaped so they match literally.
    func searchMemories(query: String, limit: Int = 8) -> [AgentMemory] {
        dbLock.lock()
        defer { dbLock.unlock() }
        let escaped =
            query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let sql = "SELECT id, content, created_at FROM agent_memories WHERE content LIKE ? ESCAPE '\\' ORDER BY created_at DESC LIMIT ?;"
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, "%\(escaped)%")
        sqlite3_bind_int64(stmt, 2, Int64(max(limit, 1)))
        var hits: [AgentMemory] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = (columnTextOrNil(stmt, 0) ?? "")
            let content = columnTextOrNil(stmt, 1) ?? ""
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            hits.append(AgentMemory(id: id, content: content, createdAt: createdAt))
        }
        return hits
    }

    // MARK: - Conversations

    func saveConversation(_ conv: ChatConversation, agentHistoryJSON: String = "[]") {
        try? saveConversationChecked(conv, agentHistoryJSON: agentHistoryJSON)
    }

    /// `agentHistoryJSON == nil` leaves a stored row's `agent_history_json`
    /// untouched (a brand-new row starts at `[]`). Streaming checkpoints use
    /// that: the wire history does not change while a run is in flight, so
    /// re-encoding and rewriting it every 750 ms was pure waste.
    func saveConversationChecked(_ conv: ChatConversation, agentHistoryJSON: String? = "[]") throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let historyClause = agentHistoryJSON == nil ? "" : ", agent_history_json=excluded.agent_history_json"
        let sql = """
            INSERT INTO conversations
            (id, mode, model_id, title, system_prompt, total_cost, total_tokens, agent_history_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                mode=excluded.mode, model_id=excluded.model_id, title=excluded.title,
                system_prompt=excluded.system_prompt, total_cost=excluded.total_cost,
                total_tokens=excluded.total_tokens\(historyClause);
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, conv.id.uuidString)
        Self.bindText(stmt, 2, conv.mode.rawValue)
        Self.bindText(stmt, 3, conv.modelId)
        Self.bindText(stmt, 4, conv.title)
        Self.bindText(stmt, 5, conv.systemPrompt)
        sqlite3_bind_double(stmt, 6, conv.totalCost)
        sqlite3_bind_int64(stmt, 7, Int64(conv.totalTokens))
        Self.bindText(stmt, 8, agentHistoryJSON ?? "[]")
        sqlite3_bind_double(stmt, 9, conv.createdAt.timeIntervalSince1970)
        try requireDone(stmt)
    }

    func saveConversationRecordChecked(_ conv: ChatConversation, agentHistoryJSON: String) throws {
        try withImmediateTransaction {
            try saveConversationChecked(conv, agentHistoryJSON: agentHistoryJSON)
            try deleteMessagesChecked(for: conv.id)
            for (index, message) in conv.messages.enumerated() {
                try saveMessageChecked(message, conversationId: conv.id, sortOrder: index)
            }
        }
    }

    /// Incremental save: conversation row + the given message rows only, in
    /// one transaction. Other message rows are left untouched. A nil
    /// `agentHistoryJSON` keeps the stored history (see `saveConversationChecked`).
    func saveConversationMessagesChecked(
        _ conv: ChatConversation, agentHistoryJSON: String?,
        messages: [(message: ChatMessage, sortOrder: Int)]
    ) throws {
        try withImmediateTransaction {
            try saveConversationChecked(conv, agentHistoryJSON: agentHistoryJSON)
            for row in messages {
                try saveMessageChecked(row.message, conversationId: conv.id, sortOrder: row.sortOrder)
            }
        }
    }

    /// All conversations, or only one mode's (each playground service loads
    /// just its own sessions and their messages).
    /// Compatibility convenience for read-only callers. Editable records must
    /// use the checked loader so a failed read cannot become a saved snapshot.
    func loadConversations(mode: PlaygroundMode? = nil) -> [(conversation: ChatConversation, agentHistoryJSON: String)] {
        (try? loadConversationsChecked(mode: mode)) ?? []
    }

    func loadConversationsChecked(mode: PlaygroundMode? = nil) throws -> [(conversation: ChatConversation, agentHistoryJSON: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql =
            mode == nil
            ? "SELECT * FROM conversations ORDER BY created_at DESC;"
            : "SELECT * FROM conversations WHERE mode = ? ORDER BY created_at DESC;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        if let mode {
            Self.bindText(stmt, 1, mode.rawValue)
        }
        var results: [(ChatConversation, String)] = []
        while try stepRowChecked(stmt) {
            let idStr = (columnTextOrNil(stmt, 0) ?? "")
            let modeStr = (columnTextOrNil(stmt, 1) ?? "")
            let modelId = (columnTextOrNil(stmt, 2) ?? "")
            let title = (columnTextOrNil(stmt, 3) ?? "")
            let systemPrompt = columnTextOrNil(stmt, 4) ?? ""
            let totalCost = sqlite3_column_double(stmt, 5)
            let totalTokens = Int(sqlite3_column_int64(stmt, 6))
            let agentJSON = columnTextOrNil(stmt, 7) ?? "[]"
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))

            let mode = PlaygroundMode(rawValue: modeStr) ?? .chat
            guard let id = UUID(uuidString: idStr) else { continue }
            var conv = ChatConversation(id: id, modelId: modelId, mode: mode, systemPrompt: systemPrompt, createdAt: createdAt)
            conv.title = title
            conv.totalCost = totalCost
            conv.totalTokens = totalTokens
            results.append((conv, agentJSON))
        }
        return results
    }

    func deleteConversation(_ id: UUID) {
        try? deleteConversationChecked(id)
    }

    func deleteConversationChecked(_ id: UUID) throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "DELETE FROM conversations WHERE id = ?;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, id.uuidString)
        try requireDone(stmt)
    }

    // MARK: - Messages

    func saveMessage(_ message: ChatMessage, conversationId: UUID, sortOrder: Int) {
        try? saveMessageChecked(message, conversationId: conversationId, sortOrder: sortOrder)
    }

    func saveMessageChecked(_ message: ChatMessage, conversationId: UUID, sortOrder: Int) throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = """
            INSERT OR REPLACE INTO messages
            (id, conversation_id, role, content, tool_calls_json, tool_call_id, tool_name, sort_order, created_at, status, finish_reason, error_message, parts_json, images_json, reasoning_details_json, reasoning, reasoning_started_at, reasoning_duration_seconds, transcript_json, usage_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, message.id.uuidString)
        Self.bindText(stmt, 2, conversationId.uuidString)
        Self.bindText(stmt, 3, message.role)
        Self.bindText(stmt, 4, message.content)

        if let toolCalls = message.toolCalls, !toolCalls.isEmpty,
            let data = try? JSONEncoder().encode(toolCalls),
            let json = String(data: data, encoding: .utf8)
        {
            Self.bindText(stmt, 5, json)
        } else {
            sqlite3_bind_null(stmt, 5)
        }

        if let tcid = message.toolCallId {
            Self.bindText(stmt, 6, tcid)
        } else {
            sqlite3_bind_null(stmt, 6)
        }

        if let tn = message.toolName {
            Self.bindText(stmt, 7, tn)
        } else {
            sqlite3_bind_null(stmt, 7)
        }

        sqlite3_bind_int64(stmt, 8, Int64(sortOrder))
        // The message's own creation time — rewrites must not restamp it.
        sqlite3_bind_double(stmt, 9, message.createdAt.timeIntervalSince1970)
        Self.bindText(stmt, 10, message.status.rawValue)
        if let reason = message.finishReason { Self.bindText(stmt, 11, reason) } else { sqlite3_bind_null(stmt, 11) }
        if let error = message.errorMessage { Self.bindText(stmt, 12, error) } else { sqlite3_bind_null(stmt, 12) }
        if let parts = message.parts, !parts.isEmpty,
            let data = try? JSONEncoder().encode(parts),
            let json = String(data: data, encoding: .utf8)
        {
            Self.bindText(stmt, 13, json)
        } else {
            sqlite3_bind_null(stmt, 13)
        }
        if let images = message.images, !images.isEmpty,
            let data = try? JSONEncoder().encode(images),
            let json = String(data: data, encoding: .utf8)
        {
            Self.bindText(stmt, 14, json)
        } else {
            sqlite3_bind_null(stmt, 14)
        }
        if let details = message.reasoningDetails, !details.isEmpty,
            let data = try? JSONEncoder().encode(details),
            let json = String(data: data, encoding: .utf8)
        {
            Self.bindText(stmt, 15, json)
        } else {
            sqlite3_bind_null(stmt, 15)
        }
        if let reasoning = message.reasoning {
            Self.bindText(stmt, 16, reasoning)
        } else {
            sqlite3_bind_null(stmt, 16)
        }
        if let startedAt = message.reasoningStartedAt {
            sqlite3_bind_double(stmt, 17, startedAt.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 17)
        }
        if let duration = message.reasoningDuration {
            sqlite3_bind_double(stmt, 18, duration)
        } else {
            sqlite3_bind_null(stmt, 18)
        }
        if let transcript = message.transcript {
            let data = try JSONEncoder().encode(transcript)
            Self.bindText(stmt, 19, String(decoding: data, as: UTF8.self))
        } else {
            sqlite3_bind_null(stmt, 19)
        }
        if let usage = message.usage {
            let data = try JSONEncoder().encode(usage)
            Self.bindText(stmt, 20, String(decoding: data, as: UTF8.self))
        } else {
            sqlite3_bind_null(stmt, 20)
        }
        try requireDone(stmt)
    }

    /// Read-only compatibility wrapper; never use this to hydrate editable state.
    func loadMessages(for conversationId: UUID) -> [ChatMessage] {
        (try? loadMessagesChecked(for: conversationId)) ?? []
    }

    func loadMessagesChecked(for conversationId: UUID) throws -> [ChatMessage] {
        dbLock.lock()
        defer { dbLock.unlock() }
        // Served by idx_messages_conversation: an index range already in
        // sort_order, with no table scan or temporary sort.
        let sql = "SELECT * FROM messages WHERE conversation_id = ? ORDER BY sort_order ASC;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, conversationId.uuidString)
        var messages: [ChatMessage] = []
        let columns = MessageRowColumns(self, stmt)
        let decoder = JSONDecoder()
        while try stepRowChecked(stmt) {
            if let message = messageFromRow(stmt, columns, decoder) { messages.append(message) }
        }
        return messages
    }

    /// Every message of every conversation (optionally one mode's), grouped by
    /// conversation and in transcript order, in ONE query. Replaces the N+1
    /// per-conversation loads at launch. Conversations without messages are
    /// absent from the result. Throws rather than returning a partial map.
    func loadMessagesGroupedChecked(mode: PlaygroundMode? = nil) throws -> [UUID: [ChatMessage]] {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql =
            mode == nil
            ? "SELECT * FROM messages ORDER BY conversation_id, sort_order;"
            : "SELECT m.* FROM messages m JOIN conversations c ON c.id = m.conversation_id WHERE c.mode = ? ORDER BY m.conversation_id, m.sort_order;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        if let mode { Self.bindText(stmt, 1, mode.rawValue) }
        var grouped: [UUID: [ChatMessage]] = [:]
        let columns = MessageRowColumns(self, stmt)
        let decoder = JSONDecoder()
        while try stepRowChecked(stmt) {
            guard let conversationID = columnTextOrNil(stmt, 1).flatMap(UUID.init(uuidString:)),
                let message = messageFromRow(stmt, columns, decoder)
            else { continue }
            grouped[conversationID, default: []].append(message)
        }
        return grouped
    }

    /// Positions of the message columns that are resolved by name: legacy
    /// databases gained them via ALTER TABLE, so their position depends on the
    /// schema vintage. Resolved once per statement, not once per row (the
    /// lookup builds a String per result column).
    private struct MessageRowColumns {
        let reasoningDetails: Int32
        let reasoning: Int32
        let reasoningStartedAt: Int32
        let reasoningDuration: Int32
        let transcript: Int32
        let usage: Int32

        init(_ database: DatabaseManager, _ stmt: OpaquePointer) {
            reasoningDetails = database.columnIndex(stmt, "reasoning_details_json")
            reasoning = database.columnIndex(stmt, "reasoning")
            reasoningStartedAt = database.columnIndex(stmt, "reasoning_started_at")
            reasoningDuration = database.columnIndex(stmt, "reasoning_duration_seconds")
            transcript = database.columnIndex(stmt, "transcript_json")
            usage = database.columnIndex(stmt, "usage_json")
        }
    }

    /// Decodes one `SELECT *` messages row; nil for a row without a valid id
    /// (skipped, as before).
    private func messageFromRow(_ stmt: OpaquePointer, _ columns: MessageRowColumns, _ decoder: JSONDecoder) -> ChatMessage? {
        let idStr = (columnTextOrNil(stmt, 0) ?? "")
        let role = (columnTextOrNil(stmt, 2) ?? "")
        let content = columnTextOrNil(stmt, 3) ?? ""
        let toolCallsJSON = columnTextOrNil(stmt, 4)
        let toolCallId = columnTextOrNil(stmt, 5)
        let toolName = columnTextOrNil(stmt, 6)
        let status = columnTextOrNil(stmt, 9).flatMap(ChatMessageStatus.init(rawValue:)) ?? .complete
        let finishReason = columnTextOrNil(stmt, 10)
        let errorMessage = columnTextOrNil(stmt, 11)
        let partsJSON = columnTextOrNil(stmt, 12)
        let imagesJSON = columnTextOrNil(stmt, 13)
        let reasoningDetailsJSON = columnTextOrNil(stmt, columns.reasoningDetails)
        let reasoning = columnTextOrNil(stmt, columns.reasoning)
        let startedAtValue = columnDoubleOrNil(stmt, columns.reasoningStartedAt)
        let reasoningDuration = columnDoubleOrNil(stmt, columns.reasoningDuration)

        var toolCalls: [ToolCallDisplay]? = nil
        if let json = toolCallsJSON, let data = json.data(using: .utf8) {
            toolCalls = try? decoder.decode([ToolCallDisplay].self, from: data)
        }
        var parts: [MessageContentPart]? = nil
        if let json = partsJSON, let data = json.data(using: .utf8) {
            parts = try? decoder.decode([MessageContentPart].self, from: data)
        }
        var images: [ChatImageAttachment]? = nil
        if let json = imagesJSON, let data = json.data(using: .utf8) {
            images = try? decoder.decode([ChatImageAttachment].self, from: data)
        }
        var reasoningDetails: [ReasoningDetail]? = nil
        if let json = reasoningDetailsJSON, let data = json.data(using: .utf8) {
            reasoningDetails = try? decoder.decode([ReasoningDetail].self, from: data)
        }

        guard let id = UUID(uuidString: idStr) else { return nil }
        return ChatMessage(
            id: id, role: role, content: content, parts: parts, images: images,
            toolCalls: toolCalls,
            toolCallId: toolCallId, toolName: toolName, status: status,
            finishReason: finishReason, errorMessage: errorMessage,
            reasoning: reasoning,
            reasoningStartedAt: startedAtValue.map(Date.init(timeIntervalSince1970:)),
            reasoningDuration: reasoningDuration,
            reasoningDetails: reasoningDetails,
            transcript: columnTextOrNil(stmt, columns.transcript)
                .flatMap { try? decoder.decode([MessageTranscriptSegment].self, from: Data($0.utf8)) },
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
            usage: columnTextOrNil(stmt, columns.usage)
                .flatMap { try? decoder.decode(MessageUsage.self, from: Data($0.utf8)) }
        )
    }

    func deleteMessagesChecked(for conversationId: UUID) throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "DELETE FROM messages WHERE conversation_id = ?;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, conversationId.uuidString)
        try requireDone(stmt)
    }

    func deleteMessage(_ messageId: UUID) {
        try? deleteMessageChecked(messageId)
    }

    func deleteMessageChecked(_ messageId: UUID) throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "DELETE FROM messages WHERE id = ?;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, messageId.uuidString)
        try requireDone(stmt)
    }

    func markStreamingMessagesInterruptedChecked() throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        try execChecked(
            "UPDATE messages SET status='interrupted', finish_reason='app_terminated', error_message=COALESCE(error_message, 'Interrupted when ORB closed.') WHERE status='streaming';"
        )
    }

    // MARK: - Jobs (durable media job records)

    /// Commit core state and recovery metadata as one SQLite statement. A
    /// failed media field write must not leave an irreversible terminal row.
    func saveJobRecordChecked(_ record: JobRecord) throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = """
            INSERT INTO jobs
            (id, remote_id, kind, submission_state, polling_state, remote_status,
             conversation_id, message_id, model_id, usage_cost, recoverable_error,
             created_at, updated_at, prompt, saved_creation_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                remote_id=excluded.remote_id, kind=excluded.kind,
                submission_state=excluded.submission_state,
                polling_state=excluded.polling_state, remote_status=excluded.remote_status,
                conversation_id=excluded.conversation_id, message_id=excluded.message_id,
                model_id=excluded.model_id, usage_cost=excluded.usage_cost,
                recoverable_error=excluded.recoverable_error, updated_at=excluded.updated_at,
                prompt=excluded.prompt, saved_creation_id=excluded.saved_creation_id;
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        let textFields: [(Int32, String?)] = [
            (1, record.id.uuidString), (2, record.remoteID), (3, record.kind),
            (4, record.submissionState.rawValue), (5, record.pollingState.rawValue),
            (6, record.lastRemoteStatus), (7, record.conversationID?.uuidString),
            (8, record.messageID?.uuidString), (9, record.modelID),
            (11, record.recoverableError), (14, record.prompt), (15, record.savedCreationID?.uuidString),
        ]
        for (index, value) in textFields {
            let result = value.map { Self.bindText(stmt, index, $0) } ?? sqlite3_bind_null(stmt, index)
            guard result == SQLITE_OK else { throw DatabaseManagerError.operationFailed(currentError()) }
        }
        let costResult = record.usageCost.map { sqlite3_bind_double(stmt, 10, $0) } ?? sqlite3_bind_null(stmt, 10)
        guard costResult == SQLITE_OK,
            sqlite3_bind_double(stmt, 12, record.createdAt.timeIntervalSince1970) == SQLITE_OK,
            sqlite3_bind_double(stmt, 13, record.updatedAt.timeIntervalSince1970) == SQLITE_OK
        else {
            throw DatabaseManagerError.operationFailed(currentError())
        }
        try requireDone(stmt)
    }

    func findJobRecord(remoteID: String) -> JobRecord? {
        try? findJobRecordChecked(remoteID: remoteID)
    }

    /// Read core and media fields in one snapshot. A failed or malformed read
    /// must not look like an absent job or a record with empty recovery fields.
    package func loadJobRecordsChecked() throws -> [JobRecord] {
        try readJobRecordsChecked(suffix: "ORDER BY created_at DESC", value: nil)
    }

    package func findJobRecordChecked(id: UUID) throws -> JobRecord? {
        try readJobRecordsChecked(suffix: "WHERE id = ?", value: id.uuidString).first
    }

    package func findJobRecordChecked(remoteID: String) throws -> JobRecord? {
        try readJobRecordsChecked(
            suffix: "WHERE remote_id = ? ORDER BY created_at DESC LIMIT 1", value: remoteID
        ).first
    }

    private func readJobRecordsChecked(suffix: String, value: String?) throws -> [JobRecord] {
        dbLock.lock()
        defer { dbLock.unlock() }
        // suffix is selected only by the fixed queries above; values are bound.
        let sql = """
            SELECT id, remote_id, kind, submission_state, polling_state, remote_status,
                   conversation_id, message_id, model_id, usage_cost, recoverable_error,
                   created_at, updated_at, prompt, saved_creation_id
            FROM jobs \(suffix);
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        if let value, Self.bindText(stmt, 1, value) != SQLITE_OK {
            throw DatabaseManagerError.operationFailed(currentError())
        }
        var records: [JobRecord] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard let record = jobRecord(from: stmt) else {
                    throw DatabaseManagerError.operationFailed("Invalid job metadata")
                }
                records.append(record)
            case SQLITE_DONE: return records
            default: throw DatabaseManagerError.operationFailed(currentError())
            }
        }
    }

    private func jobRecord(from stmt: OpaquePointer) -> JobRecord? {
        // A non-null, invalid identity is corrupt metadata, not an absent link.
        for column: Int32 in [6, 7, 14] {
            if let value = columnTextOrNil(stmt, column), UUID(uuidString: value) == nil { return nil }
        }
        guard let idStr = columnTextOrNil(stmt, 0), let id = UUID(uuidString: idStr),
            let kind = columnTextOrNil(stmt, 2),
            let submissionRaw = columnTextOrNil(stmt, 3),
            let submissionState = JobSubmissionState(rawValue: submissionRaw),
            let pollingRaw = columnTextOrNil(stmt, 4),
            let pollingState = JobPollingState(rawValue: pollingRaw)
        else { return nil }
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
        return JobRecord(
            id: id,
            remoteID: columnTextOrNil(stmt, 1),
            kind: kind,
            submissionState: submissionState,
            pollingState: pollingState,
            lastRemoteStatus: columnTextOrNil(stmt, 5),
            conversationID: columnTextOrNil(stmt, 6).flatMap(UUID.init(uuidString:)),
            messageID: columnTextOrNil(stmt, 7).flatMap(UUID.init(uuidString:)),
            modelID: columnTextOrNil(stmt, 8),
            usageCost: sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 9),
            recoverableError: columnTextOrNil(stmt, 10),
            createdAt: createdAt,
            updatedAt: updatedAt,
            prompt: columnTextOrNil(stmt, 13),
            savedCreationID: columnTextOrNil(stmt, 14).flatMap(UUID.init(uuidString:))
        )
    }

    // MARK: - Assets (durable asset metadata)

    func saveAssetRecordChecked(_ record: AssetRecord) throws {
        dbLock.lock()
        defer { dbLock.unlock() }
        if !assetReservationActive {
            return try withAssetReservation { try saveAssetRecordChecked(record) }
        }
        // Raw metadata writers may not resurrect a deletion in progress. Only
        // AssetStore can finish filesystem cleanup before publishing new bytes.
        try quarantineLegacyAssetDeletions()
        guard try loadAssetDeletionInventory().isEmpty else {
            throw DatabaseManagerError.operationFailed("Asset cleanup is pending; retry through AssetStore")
        }
        try requireAssetPathNotQuarantined(checksum: record.checksum, path: record.relativePath)
        try validateAssetAttachment(record)
        let sql = """
            INSERT INTO assets
            (id, relative_path, remote_reference, mime_type, size_bytes, checksum,
             job_id, message_id, retention, created_at, library_managed)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                relative_path=excluded.relative_path, remote_reference=excluded.remote_reference,
                mime_type=excluded.mime_type, size_bytes=excluded.size_bytes,
                checksum=excluded.checksum, job_id=excluded.job_id,
                message_id=excluded.message_id, retention=excluded.retention,
                library_managed=MIN(assets.library_managed,excluded.library_managed);
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, record.id.uuidString)
        Self.bindText(stmt, 2, record.relativePath)
        if let remote = record.remoteReference { Self.bindText(stmt, 3, remote) } else { sqlite3_bind_null(stmt, 3) }
        if let mime = record.mimeType { Self.bindText(stmt, 4, mime) } else { sqlite3_bind_null(stmt, 4) }
        sqlite3_bind_int64(stmt, 5, Int64(record.sizeBytes))
        Self.bindText(stmt, 6, record.checksum)
        if let jobID = record.jobID { Self.bindText(stmt, 7, jobID.uuidString) } else { sqlite3_bind_null(stmt, 7) }
        if let messageID = record.messageID { Self.bindText(stmt, 8, messageID.uuidString) } else { sqlite3_bind_null(stmt, 8) }
        Self.bindText(stmt, 9, record.retention.rawValue)
        sqlite3_bind_double(stmt, 10, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 11, record.libraryManaged ? 1 : 0)
        try requireDone(stmt)
    }

    /// Removes metadata rows for a checksum. Rows tied to a job or message are left alone.
    func deleteUnattachedAssetRecords(checksum: String) throws {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard assetReservationActive else {
            throw DatabaseManagerError.operationFailed("Asset deletion requires a reserved cleanup inventory")
        }
        let sql = "DELETE FROM assets WHERE checksum = ? AND job_id IS NULL AND message_id IS NULL;"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, checksum)
        try requireDone(stmt)
    }

    /// An unreadable attachment state is not evidence that deletion is safe.
    func hasAttachedAssetRecord(checksum: String) throws -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        if try libraryHasOwner(checksum: checksum) { return true }
        let sql =
            "SELECT 1 WHERE EXISTS (SELECT 1 FROM assets WHERE checksum = ?1 AND (job_id IS NOT NULL OR message_id IS NOT NULL OR remote_reference IS NOT NULL)) OR EXISTS (SELECT 1 FROM asset_library_pins WHERE checksum = ?1);"
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, checksum)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseManagerError.operationFailed(currentError())
        }
    }

    /// Destructive cleanup requires a complete, valid inventory for its checksum.
    func loadAssetRecordsChecked(checksum: String) throws -> [AssetRecord] {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql = """
            SELECT id, relative_path, remote_reference, mime_type, size_bytes, checksum,
                   job_id, message_id, retention, created_at, library_managed
            FROM assets WHERE checksum = ?;
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, checksum)
        var records: [AssetRecord] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                guard let record = assetRecord(from: stmt) else {
                    throw DatabaseManagerError.operationFailed("Invalid asset metadata")
                }
                records.append(record)
            case SQLITE_DONE: return records
            default: throw DatabaseManagerError.operationFailed(currentError())
            }
        }
    }

    func loadAssetRecords() -> [AssetRecord] {
        let sql = """
            SELECT id, relative_path, remote_reference, mime_type, size_bytes, checksum,
                   job_id, message_id, retention, created_at, library_managed
            FROM assets ORDER BY created_at DESC;
            """
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var records: [AssetRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let record = assetRecord(from: stmt) { records.append(record) }
        }
        return records
    }

    func findAssetRecord(checksum: String) -> AssetRecord? {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql = """
            SELECT id, relative_path, remote_reference, mime_type, size_bytes, checksum,
                   job_id, message_id, retention, created_at, library_managed
            FROM assets WHERE checksum = ? ORDER BY created_at ASC LIMIT 1;
            """
        guard let stmt = prepare(sql) else { return nil }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, checksum)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return assetRecord(from: stmt)
    }

    private func assetRecord(from stmt: OpaquePointer) -> AssetRecord? {
        guard let idStr = columnTextOrNil(stmt, 0), let id = UUID(uuidString: idStr),
            let relativePath = columnTextOrNil(stmt, 1),
            let checksum = columnTextOrNil(stmt, 5),
            let retentionRaw = columnTextOrNil(stmt, 8),
            let retention = AssetRetention(rawValue: retentionRaw)
        else { return nil }
        return AssetRecord(
            id: id,
            relativePath: relativePath,
            remoteReference: columnTextOrNil(stmt, 2),
            mimeType: columnTextOrNil(stmt, 3),
            sizeBytes: Int(sqlite3_column_int64(stmt, 4)),
            checksum: checksum,
            jobID: columnTextOrNil(stmt, 6).flatMap(UUID.init(uuidString:)),
            messageID: columnTextOrNil(stmt, 7).flatMap(UUID.init(uuidString:)),
            retention: retention,
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
            libraryManaged: sqlite3_column_int(stmt, 10) == 1
        )
    }

    // MARK: - Export

    package func exportConversationMarkdown(_ conv: ChatConversation) -> String {
        ConversationExporter.markdown(conv)
    }

    deinit {
        sqlite3_close(db)
        guard deletesDatabaseOnDeinit else { return }
        TestDatabaseCleanupRegistry.shared.unregister(dbPath)
        try? FileManager.default.removeItem(atPath: dbPath)
        try? FileManager.default.removeItem(atPath: dbPath + "-wal")
        try? FileManager.default.removeItem(atPath: dbPath + "-shm")
        try? FileManager.default.removeItem(atPath: dbPath + ".orb-initializing")
    }

    // MARK: - Test Results

    package func saveTestResult(_ result: TestRunResult) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = """
            INSERT OR REPLACE INTO test_results
            (id, scenario_id, scenario_title, category, model_id, response,
             prompt_tokens, completion_tokens, total_tokens, cost, latency_ms,
             success, error_message, output_path, timestamp, ttft_ms, tokens_per_sec)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, result.id.uuidString)
        Self.bindText(stmt, 2, result.scenarioId)
        Self.bindText(stmt, 3, result.scenarioTitle)
        Self.bindText(stmt, 4, result.category.rawValue)
        Self.bindText(stmt, 5, result.modelId)
        Self.bindText(stmt, 6, result.response)
        // Provider-reported counts are untrusted: bind 64-bit so an oversized
        // value is stored instead of trapping in a narrowing conversion.
        sqlite3_bind_int64(stmt, 7, Int64(result.promptTokens))
        sqlite3_bind_int64(stmt, 8, Int64(result.completionTokens))
        sqlite3_bind_int64(stmt, 9, Int64(result.totalTokens))
        sqlite3_bind_double(stmt, 10, result.cost)
        sqlite3_bind_int64(stmt, 11, Int64(result.latencyMs))
        sqlite3_bind_int(stmt, 12, result.success ? 1 : 0)
        if let err = result.errorMessage {
            Self.bindText(stmt, 13, err)
        } else {
            sqlite3_bind_null(stmt, 13)
        }
        if let path = result.outputPath {
            Self.bindText(stmt, 14, path)
        } else {
            sqlite3_bind_null(stmt, 14)
        }
        sqlite3_bind_double(stmt, 15, result.timestamp.timeIntervalSince1970)
        if let ttft = result.ttftMs { sqlite3_bind_int64(stmt, 16, Int64(ttft)) } else { sqlite3_bind_null(stmt, 16) }
        if let tps = result.tokensPerSec, tps.isFinite { sqlite3_bind_double(stmt, 17, tps) } else { sqlite3_bind_null(stmt, 17) }
        stepLoggingFailure(stmt, "saveTestResult")
    }

    package func loadTestResults() -> [TestRunResult] {
        let sql = """
            SELECT id, scenario_id, scenario_title, category, model_id, response,
                   prompt_tokens, completion_tokens, total_tokens, cost, latency_ms,
                   success, error_message, output_path, timestamp, ttft_ms, tokens_per_sec
            FROM test_results ORDER BY timestamp DESC LIMIT 200;
            """
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var results: [TestRunResult] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = (columnTextOrNil(stmt, 0) ?? "")
            let scenarioId = (columnTextOrNil(stmt, 1) ?? "")
            let scenarioTitle = (columnTextOrNil(stmt, 2) ?? "")
            let categoryStr = (columnTextOrNil(stmt, 3) ?? "")
            let modelId = (columnTextOrNil(stmt, 4) ?? "")
            let response = (columnTextOrNil(stmt, 5) ?? "")
            let promptTokens = Int(sqlite3_column_int64(stmt, 6))
            let completionTokens = Int(sqlite3_column_int64(stmt, 7))
            let totalTokens = Int(sqlite3_column_int64(stmt, 8))
            let cost = sqlite3_column_double(stmt, 9)
            let latencyMs = Int(sqlite3_column_int64(stmt, 10))
            let success = sqlite3_column_int(stmt, 11) == 1
            let errorMessage = columnTextOrNil(stmt, 12)
            let outputPath = columnTextOrNil(stmt, 13)
            let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14))

            let category = TestCategory(rawValue: categoryStr) ?? .webDevelopment
            let id = UUID(uuidString: idStr) ?? UUID()

            results.append(
                TestRunResult(
                    id: id,
                    scenarioId: scenarioId,
                    scenarioTitle: scenarioTitle,
                    category: category,
                    modelId: modelId,
                    response: response,
                    promptTokens: promptTokens,
                    completionTokens: completionTokens,
                    totalTokens: totalTokens,
                    cost: cost,
                    latencyMs: latencyMs,
                    success: success,
                    errorMessage: errorMessage,
                    outputPath: outputPath,
                    timestamp: timestamp,
                    ttftMs: sqlite3_column_type(stmt, 15) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 15)),
                    tokensPerSec: sqlite3_column_type(stmt, 16) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 16)
                ))
        }
        return results
    }

    package func clearTestResults() {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        exec("DELETE FROM test_results;")
    }

    package func deleteTestResult(_ id: UUID) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "DELETE FROM test_results WHERE id = ?;"
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, id.uuidString)
        stepLoggingFailure(stmt, "deleteTestResult")
    }

    // MARK: - Experiment Run Records (W12)

    package func saveExperimentRunRecord(_ record: ExperimentRunRecord) {
        do {
            try saveExperimentRunRecordChecked(record)
        } catch {
            // A failed experiment-record write must never break a run that
            // just finished; the in-memory result still reaches the UI.
        }
    }

    func saveExperimentRunRecordChecked(_ record: ExperimentRunRecord) throws {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let json: String
        do {
            let data = try JSONEncoder().encode(record)
            json = String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            throw DatabaseManagerError.operationFailed("Could not encode experiment record: \(error.localizedDescription)")
        }
        let sql = """
            INSERT OR REPLACE INTO experiment_runs
            (id, scenario_id, scenario_title, scenario_version, category, model_id,
             completion_status, verdict, prompt_tokens, completion_tokens, total_tokens,
             known_cost, started_at, finished_at, record_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard let stmt = prepare(sql) else { throw DatabaseManagerError.operationFailed(currentError()) }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, record.id.uuidString)
        Self.bindText(stmt, 2, record.scenarioID)
        Self.bindText(stmt, 3, record.scenarioTitle)
        sqlite3_bind_int64(stmt, 4, Int64(record.scenarioVersion))
        Self.bindText(stmt, 5, record.categoryRawValue)
        Self.bindText(stmt, 6, record.modelID)
        Self.bindText(stmt, 7, record.completionStatus.rawValue)
        Self.bindText(stmt, 8, record.verdict.rawValue)
        if let v = record.spend.promptTokens { sqlite3_bind_int64(stmt, 9, Int64(v)) } else { sqlite3_bind_null(stmt, 9) }
        if let v = record.spend.completionTokens { sqlite3_bind_int64(stmt, 10, Int64(v)) } else { sqlite3_bind_null(stmt, 10) }
        if let v = record.spend.totalTokens { sqlite3_bind_int64(stmt, 11, Int64(v)) } else { sqlite3_bind_null(stmt, 11) }
        if let v = record.spend.knownCostUSD { sqlite3_bind_double(stmt, 12, v) } else { sqlite3_bind_null(stmt, 12) }
        sqlite3_bind_double(stmt, 13, record.startedAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 14, record.finishedAt.timeIntervalSince1970)
        Self.bindText(stmt, 15, json)
        sqlite3_bind_double(stmt, 16, Date().timeIntervalSince1970)
        try requireDone(stmt)
    }

    package func loadExperimentRunRecords() -> [ExperimentRunRecord] {
        let sql = "SELECT record_json FROM experiment_runs ORDER BY started_at DESC;"
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var records: [ExperimentRunRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let json = columnTextOrNil(stmt, 0),
                let data = json.data(using: .utf8)
            else { continue }
            if let record = try? JSONDecoder().decode(ExperimentRunRecord.self, from: data) {
                records.append(record)
            }
        }
        return records
    }

    // MARK: - Custom Tests

    package func saveCustomTest(_ test: CustomTest) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = """
            INSERT OR REPLACE INTO custom_tests
            (id, title, subtitle, icon, category, system_prompt, user_prompt, notes, created_at, options_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, test.id)
        Self.bindText(stmt, 2, test.title)
        Self.bindText(stmt, 3, test.subtitle)
        Self.bindText(stmt, 4, test.icon)
        Self.bindText(stmt, 5, test.category.rawValue)
        Self.bindText(stmt, 6, test.systemPrompt)
        Self.bindText(stmt, 7, test.userPrompt)
        Self.bindText(stmt, 8, test.notes)
        sqlite3_bind_double(stmt, 9, test.createdAt.timeIntervalSince1970)
        Self.bindText(stmt, 10, test.optionsJSON)
        stepLoggingFailure(stmt, "saveCustomTest")
    }

    package func loadCustomTests() -> [CustomTest] {
        let sql = """
            SELECT id, title, subtitle, icon, category, system_prompt, user_prompt, notes, created_at, options_json
            FROM custom_tests ORDER BY created_at DESC;
            """
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var tests: [CustomTest] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = (columnTextOrNil(stmt, 0) ?? "")
            let title = (columnTextOrNil(stmt, 1) ?? "")
            let subtitle = (columnTextOrNil(stmt, 2) ?? "")
            let icon = (columnTextOrNil(stmt, 3) ?? "")
            let categoryStr = (columnTextOrNil(stmt, 4) ?? "")
            let systemPrompt = (columnTextOrNil(stmt, 5) ?? "")
            let userPrompt = (columnTextOrNil(stmt, 6) ?? "")
            let notes = columnTextOrNil(stmt, 7) ?? ""
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
            let category = TestCategory(rawValue: categoryStr) ?? .webDevelopment

            var test = CustomTest(
                id: id,
                title: title,
                subtitle: subtitle,
                icon: icon,
                category: category,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                notes: notes,
                createdAt: createdAt
            )
            test.applyOptionsJSON(columnTextOrNil(stmt, 9))
            tests.append(test)
        }
        return tests
    }

    package func deleteCustomTest(_ id: String) {
        dbLock.lock(); defer { dbLock.unlock() } // see `locked`
        let sql = "DELETE FROM custom_tests WHERE id = ?;"
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, id)
        stepLoggingFailure(stmt, "deleteCustomTest")
    }

    // MARK: - Helpers

    /// A SELECT is complete only at SQLITE_DONE. Errors must discard every
    /// accumulated row, not return an apparently valid empty list or prefix.
    private func stepRowChecked(_ stmt: OpaquePointer) throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DatabaseManagerError.operationFailed(currentError())
        }
    }

    /// SQLite text is length-delimited, not a C string. The buffer includes a
    /// trailing terminator for the empty-string case, but its explicit byte
    /// count also preserves every embedded U+0000 and multibyte UTF-8 scalar.
    @discardableResult
    static func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ text: String) -> Int32 {
        text.utf8CString.withUnsafeBufferPointer { bytes in
            sqlite3_bind_text64(
                stmt, index, bytes.baseAddress, UInt64(bytes.count - 1),
                unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
        }
    }

    /// For the void writers: runs the statement and logs when it did not
    /// complete, so a failed write (disk full, busy) leaves a trace instead
    /// of vanishing.
    private func stepLoggingFailure(_ stmt: OpaquePointer?, _ operation: String) {
        let code = sqlite3_step(stmt)
        if code != SQLITE_DONE {
            ORBLog.db.error("\(operation, privacy: .public) failed sqlite=\(code, privacy: .public)")
        }
    }

    func columnTextOrNil(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        if index < 0 { return nil }
        if sqlite3_column_type(stmt, index) == SQLITE_NULL { return nil }
        guard let bytes = sqlite3_column_text(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    func columnDoubleOrNil(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard index >= 0, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    /// Zero-based position of a result column by name, or -1 when absent.
    private func columnIndex(_ stmt: OpaquePointer, _ name: String) -> Int32 {
        let count = sqlite3_column_count(stmt)
        for index in 0..<count {
            if let cName = sqlite3_column_name(stmt, index), String(cString: cName) == name {
                return index
            }
        }
        return -1
    }
}
