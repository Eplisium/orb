# 0001 — GRDB 7 as ORB's persistence layer: NO-GO

- Status: **Rejected (NO-GO)**, 2026-12-02
- Scope: `Sources/ORBCore/DatabaseManager*.swift`, `ConversationStore`,
  `UsageLedger` storage, `DatabaseRecoveryBackup` and their tests
- Spike: GRDB.swift 7.12.1 (Swift 6 mode), `DatabasePool` (WAL) +
  `DatabaseMigrator`, measured on main `b7f4b91` with Swift 6.4 / Swift Build

## Context

ORB has no third-party dependencies. Its storage layer is one SQLite
connection (`SQLITE_OPEN_FULLMUTEX`) behind a recursive `dbLock`, with
`BEGIN IMMEDIATE` transactions, a `user_version` stamp plus
`addColumnIfMissing` migrations that re-converge at every launch, corruption
handling that makes a verified copy and falls back to an in-memory database,
job-recovery and library-ownership reservations, and the generation CAS. In
total that is 3,075 lines: `DatabaseManager*.swift` 2,681,
`ConversationStore` 96, `UsageLedger` 165, `DatabaseRecoveryBackup` 133.

The question was whether GRDB 7 would make this layer lighter and easier to
maintain without weakening its crash-safety and recovery guarantees. GO
required all five criteria from the Wave 5 brief.

## Options

1. **Keep the in-house SQLite3 layer** (status quo).
2. **Port to GRDB 7**: `DatabasePool` + `DatabaseMigrator`, with Codable
   records and a facade that keeps `DatabaseManager`'s `package` API.
3. Port to GRDB with a single `DatabaseQueue`, so tests keep one connection.
   This was outside the brief, which requires `DatabasePool`. It would also
   carry the same size cost as option 2.

## Evidence

A throwaway spike added the GRDB product to `ORBCore` and implemented
`GRDBSpikeStore`, which provides:

- a pool opened with ORB's pragmas;
- a baseline migration that replays today's schema idempotently;
- Codable records and query-interface reads;
- a `TransactionObserver` that can veto a commit.

So that the release linker kept this code, the spike reached it from
`DatabaseManager.init` only when an environment variable was set. Four spike
tests ran and passed (`4 tests in 1 suite passed`). The spike was then
reverted; this record is the only artifact left on the branch.

| # | Criterion | Result | Numbers / proof |
|---|---|---|---|
| 1 | Today's on-disk DB opens and migrates with no data loss | **Pass** | Fixture built by the current `DatabaseManager` in a temp dir (favorites, notes containing U+0000 and emoji, memory, agent conversation with reasoning details and usage, two ledger rows one with NULL cost, video job). Each table's rows, compared by storage class and exact bytes, matched before and after `GRDBSpikeStore.open`. They still matched after the pool closed, and today's code reopened the file and loaded identical conversations and messages. Format change: GRDB adds a `grdb_migrations` table. |
| 2 | Every persistence, crash-safety, corruption and recovery test passes unchanged in intent | **Fail** | See "Blockers" below. 29 test files (287 tests) use `DatabaseManager` internals or the raw handle: 71 `sqlite3_*` hook/limit/busy calls on `manager.db` in 16 files (159 tests), plus 174 calls to internal helpers (`execChecked`, `libraryRows`, `prepare`, …). |
| 3 | Storage-layer LOC drops ≥ 20 % (to ≤ 2,460) | **Likely fail (estimate)** | Only 512 of 3,075 lines are SQLite binding/stepping boilerplate, which GRDB would shrink rather than remove. The port also needs new code: an in-memory `DatabaseQueue` fallback, a read-only stamp probe before opening the pool, an every-launch library-ownership reconciliation outside the migrator, and error-code mapping for the corruption/contention split. Estimated net reduction: about 10–15 %. Not measured, because the port stopped at criterion 4. |
| 4 | Executable grows ≤ 1.5 MB | **Fail (measured)** | Stripped release executable: **10,092,672 → 12,788,272 bytes (+2,695,600 B, +26.7 %)**, with only part of GRDB's API in use. GRDB code in the unstripped binary is about 1,788 KiB of text; all of `DatabaseManager`'s code is about 130 KiB, so even deleting every line of it leaves growth above 2.4 MB. Static link: no dylib or framework in the bundle; `verify_bundle.sh` OK. |
| 5 | `DatabaseManager` `package` API source-compatible for `ORB` | Pass (expected) | The app target only calls facade methods (`loadCustomTests`, `reconcileJobRecovery`, `compact`, …) and has no raw SQLite access, so a facade can keep it. |

### Build cost (clean, `-j 4`, same machine)

| | main | with GRDB | Δ |
|---|---:|---:|---:|
| `swift build --build-tests` (debug) | 81.5 s | 84.4 s | +2.9 s |
| `swift build -c release --product ORB` | 87.9 s | 110.6 s | +22.7 s (+26 %) |
| Unique warnings (build-tests), total / in Sources | 91 / 14 | 95 / 15 raw | Every difference is either one of the 3 warnings in the spike's own test file or a duplicate of an existing warning, created when build progress output was interleaved into the log line (here `FinishingLogic.swift`). No warning comes from GRDB or from the ORB code the spike touched. |

## Blockers for criterion 2 (beyond the size failure)

1. **Read-failure injection cannot reach pool readers.** Thirteen
   `sqlite3_set_authorizer` sites deny `SQLITE_READ` on `jobs`,
   `conversations`, `library_creations`, … to prove that loaders throw
   instead of returning an empty or partial result, which a later full save
   would persist destructively. Under `DatabasePool`, reads run on separate
   reader connections. Spike test: with the authorizer installed on the writer,
   a write-side `SELECT` fails, but `pool.read` returns the row. Keeping these
   tests would mean routing reads through the writer, which defeats the pool.
2. **GRDB owns the authorizer slot.** `StatementAuthorizer.register()`
   installs GRDB's own authorizer on every connection. GRDB uses it for
   transaction-effect tracking, schema-cache invalidation and observation
   regions. When a test replaces it, or clears it with
   `sqlite3_set_authorizer(h, nil, nil)`, GRDB's bookkeeping on that
   connection is silently disabled. The `sqlite3_commit_hook` sites can move
   to a `TransactionObserver.databaseWillCommit()` veto (shown to work).
   `SQLITE_LIMIT_LENGTH`, `busy_timeout(0)` and `errcode` assertions would
   need new per-connection seams.
3. **"A newer database is left byte-for-byte untouched" breaks.** On open,
   `DatabasePool` sets WAL mode and, when the WAL is empty or missing, commits
   a `CREATE`/`DROP TABLE grdb_issue_102` transaction. This happens before any
   code can read `user_version`. Spike test: a database stamped
   `user_version=99` is refused, but its bytes have changed. That would turn
   `W1CoreSchemaVersionTests.newerDatabaseIsRefused` red. The fix is a
   separate read-only `DatabaseQueue` probe before the pool opens, which is
   more code.
4. **In-memory fallback is not a pool.** `DatabasePool` needs a WAL file, so
   the corruption, newer-schema and open-failure fallbacks would need a
   `DatabaseQueue` behind `any DatabaseWriter`, giving two code paths.
5. **No reentrancy.** Today's save helpers nest under the recursive `dbLock`
   (for example `saveConversationRecordChecked` → `saveMessageChecked`).
   GRDB's `write`/`read` trap with "Database methods are not reentrant", so
   every helper would need to take a `Database` argument. That reshapes the
   whole internal API that 174 test call sites use.
6. **Migration model mismatch.** ORB re-converges its schema at every launch
   (additive columns plus library-ownership reconciliation inside an asset
   reservation). `DatabaseMigrator` runs each migration once, recorded in
   `grdb_migrations`, so reconciliation would still need custom code outside
   the migrator. GRDB's default deferred foreign-key check (`PRAGMA
   foreign_key_check` over the whole database after migrating) must be
   disabled, otherwise one legacy orphan row would fail launch.

Measured non-issue: GRDB pools set `PRAGMA synchronous = NORMAL`. macOS system
SQLite already reports `1` (NORMAL) for ORB's own WAL connection, so this
setting does not weaken durability.

## Decision

**NO-GO.** Keep the in-house SQLite3 layer. GRDB clearly fails the size
budget: it grows the executable by about 2.7 MB against a 1.5 MB limit,
roughly 27 % for one subsystem. A `DatabasePool` port would also either
weaken or force a rewrite of the fault-injection tests that hold ORB's
crash-safety guarantees. The expected LOC saving is about half the required
20 %.

## What would reopen this

- A GRDB-sized cost becomes acceptable (for example, the size budget is
  relaxed or another dependency already brings GRDB in), **and**
- the storage tests are first moved from raw-handle hooks to injected
  storage seams, so that a backend swap no longer changes them.

Cheaper in-house follow-ups that capture most of GRDB's ergonomic benefit:

- a small `Statement` wrapper with typed `bind`/`column` helpers that
  replaces the 512 boilerplate lines (the `libraryRows`/`libraryExecute`
  helpers already show the pattern);
- splitting `DatabaseManager.swift` (1,841 lines) by table group.
