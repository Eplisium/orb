# ORB architecture

A short map of how ORB is put together. It describes responsibilities, not every type. File names are relative to their module directory (`Sources/ORB/`, `Sources/ORBCore/`, or `Sources/ORBDesign/`); paths under the two libraries are prefixed with the module name.

## Package layout

| Target | Path | Kind | Depends on |
|---|---|---|---|
| `ORBCore` | `Sources/ORBCore` | Static library: UI-free models, persistence, networking, agent tools, MCP, credentials | Apple frameworks only |
| `ORBDesign` | `Sources/ORBDesign` | Static library: design tokens and shared SwiftUI components | Apple frameworks only |
| `ORB` | `Sources/ORB` | SwiftPM executable (SwiftUI app, macOS 15+): app shell, feature views, `@MainActor` services | `ORBCore`, `ORBDesign` |
| `ORBTests` | `Tests/ORBTests` | Swift Testing suite plus JSON/SSE/MCP fixtures | all three (`@testable`) |

### Modules

The package is split so an edit recompiles only its own module and its dependents, and so layering is enforced by the compiler rather than by convention:

- **`ORBCore`** must not import SwiftUI or AppKit and must not depend on `ORBDesign` or `ORB`. It holds `Models`, `DatabaseManager` and the other stores, `OpenRouterClient`/`OpenRouterStream`, the API adapters, `MCPConnection`/`MCPRegistry`, `NativeAgentTools`, `ToolPolicy`, credentials/Keychain, durable job records, experiments, and `ORBLog`. It builds in the Swift 6 language mode.
- **`ORBDesign`** depends on no other ORB module. It holds color, typography, metric, surface, and motion tokens, `AppearancePrefs`, `FlowLayout`, and shared components.
- **`ORB`** is the app: `@main`, the shell, every view, and the `@MainActor` services that drive them (`ChatService`, `NativeAgentRunner`, `TestRunner`, `JobController`, `ApprovalCoordinator`, …). It builds in the Swift 6 language mode.

Cross-module API uses `package` access, never `public` — nothing is exported outside this package. Only declarations used across a boundary are `package`; a struct constructed from another module declares an explicit `package init` that mirrors its memberwise initializer. When a core type needs UI behaviour, the UI part lives in the app as an extension in a `+UI.swift`-style file (for example `ConversationExporter+UI.swift`, `ORBControlTools+ChatService.swift`). Tests use `@testable import` for all three modules; source-audit tests locate files through `Tests/ORBTests/ORBSourceTree.swift`, which searches every module directory. `ORBCore`, `ORBDesign` and the `ORB` app build in the Swift 6 language mode; the tests keep the Swift 5 language mode with targeted strict-concurrency diagnostics. The libraries link statically into the one `ORB` executable, so `build_app.sh` and the bundle layout are unchanged.

There are no third-party dependencies. The app uses only Apple frameworks: SwiftUI, AppKit, Foundation, Combine, Observation, Charts, AVFoundation, ImageIO, Quartz (Quick Look), UniformTypeIdentifiers, UserNotifications, Security, CryptoKit, LocalAuthentication, and SQLite3. `build_app.sh` wraps the optimized release binary (or the debug one with `--debug`) in an `.app` bundle and writes its `Info.plist`, including the Apple Events usage string the Agent's AppleScript tools need. The icon is pre-rendered by `scripts/make_icon.swift` into `Resources/AppIcon.icns`.

## Layers

```text
┌──────────────── App shell ────────────────┐
│ ORBApp, ContentView, App/ (router, shell,  │
│ command palette, onboarding, lock, settings│
│ scene) · ORBDesign module                 │
├──────────────── Feature views ────────────┤
│ Browser · Chat · Agent · Generate studio ·│
│ Library · Test Suite · Settings           │
├──────────────── Services (@MainActor) ────┤
│ APIService · ChatService · AccountService │
│ MediaServices · StudioStore · TestRunner  │
├──────────────── Core ─────────────────────┤
│ OpenRouterClient/Stream · NativeAgent*    │
│ MCPConnection/Registry (actors)           │
│ ORBCore: API · Auth · Security · Jobs ·   │
│   Assets · Management · Experiments       │
├──────────────── Persistence ──────────────┤
│ DatabaseManager (SQLite, WAL) ·           │
│ ConversationStore · AssetStore ·          │
│ SavedCreations · UsageLedger · Keychain   │
└───────────────────────────────────────────┘
```

### App shell

- `ORBApp.swift` is the `@main` entry point. It creates the window and command menus.
- `SidebarGroup` defines both destination order and numbered navigation. `ShellSidebarView` renders the same sections as an expanded sidebar or compact rail, sharing `SidebarAccountHost`. `ShellSidebar` keeps the saved visibility and rail preferences separate from the temporary conversation focus override. `ConversationScreen` owns history collapse and notifies the shell when entering or leaving focus. `ToolTimeline` groups display records only; execution and approval decisions stay in their existing services.
- `App/` holds the shell model, `AppRouter` (route identity and transitions), `CommandPalette`, `OnboardingView` (key entry or PKCE sign-in), `AppLock`/`LockScreenView` (Touch ID or password via `LAContext`), and `SettingsScene`.
- The `ORBDesign` module holds color, typography, metric, and motion tokens plus shared components (`ORBCard`, `ORBChip`, `ORBToast`, …).

### OpenRouter networking

- `APIService` reads the public catalog (`/models`, `/models/{id}/endpoints`) and keeps a disk cache. If the network fails, it uses the cache no matter how old it is. Endpoint identities reserve all literal base IDs before allocating duplicate suffixes.
- `OpenRouterClient` sends authenticated requests with retries (backoff, jitter, `Retry-After`), idle and finish-grace timeouts, and key redaction in errors.
- `OpenRouterStream` is an incremental SSE decoder. It emits reasoning, content, tool-call, usage, and finish events. When one frame holds both reasoning and content, reasoning is emitted first.
- The streaming transport is a `URLSessionDataDelegate` that yields each network chunk into an `AsyncThrowingStream`. It deliberately avoids `URLSession.AsyncBytes`.
- `ORBCore/API/` holds the Responses, Messages, and Batch adapters and the `ReasoningDetail` model. Its SSE framer drains complete lines/events before applying limits to subsequent bytes, independent of network chunk boundaries. `ReasoningDetail` retains unknown provider fields, unexpected known-field JSON shapes, and explicit nulls; only matching typed text/summary fields are displayable. Explicit typed replacements supersede retained fallback values. Batch per-item HTTP success requires an explicit 2xx embedded response status and no item error; permissive decoding retains raw payloads without claiming endpoint-body validity.
- `ORBCore/Management/` is a read-only (GET-only) management inventory client.

### Chat and Agent

- `ChatService` coordinates Chat and Agent sessions, run state, publish coalescing (`StreamPublishCoalescer`), reasoning timing, and persistence.
- `NativeAgentRunner` runs the function-calling loop: it streams a turn, normalizes and validates tool calls (`ToolArgumentNormalizer`), checks the policy, asks for approval, executes, and feeds results back. When the turn budget runs out, it makes one final tool-free summary turn rather than discarding the run.
- `NativeAgentTools` implements the native tools: files, cancellable process-group shell commands, AppleScript, screen capture, input events, memory, and planning.
- `ORBCore/Security/ToolPolicy` gates advertised tools and execution, denying unknown names. Interactive Agent offers Web Only (web, memory, planning); Workspace Files (those capabilities plus native file read/write, with a selected existing directory); and Full Computer Access (host-wide capabilities after explicit confirmation). Workspace Files excludes terminal, MCP, computer control, media-generation path tools, and ORB self-control. Full access uses `computerControl` with `constrainsFilesystem: false`; outside-workspace writes and reads of identified sensitive locations normally prompt, but not every outside read does, and a deliberately selected sensitive workspace has exceptions.
- `AgentView` stores the new mode separately from the legacy Computer Access toggle: absent or invalid mode values resolve to Web Only, so legacy full access is not silently carried forward. The selected workspace applies across Agent sessions; Workspace Files validates it before sending and again after preparing attachments, preserving the draft if it is unavailable. `ChatService` restricts effective OP Mode to Full Computer Access: only there does it bypass Agent approvals and enable ORB self-control. Although `ToolPolicy.agentSession` can add ORB control for Web Only if called directly with OP Mode, that is not the interactive `ChatService` path. A missing `ApprovalCoordinator` otherwise denies gated calls. Test Suite uses a fresh approval coordinator for each model run and denies calls when its UI is unavailable.
- Workspace Files and some internal policies, including Test Suite's project-build preset, use `WorkspacePathGuard` for best-effort native file path checks, not a race-resistant or adversarial filesystem boundary. Neither those checks nor a shell working directory sandbox commands. Local MCP subprocesses run with user permissions. Explicitly selected Agent attachments can be read and included as text in the prompt independently of the tool policy, including in Web Only and Workspace Files.
- `MCPConnection` (actor) is a JSON-RPC client for a stdio subprocess. An ordered nonblocking writer keeps cancellation/deadlines independent of a stalled reader; interrupted partial frames close the transport rather than corrupting later messages. `MCPRegistry` reconciles complete launch configurations and rejects obsolete startup/RPC results. Bounded collision-resistant server/tool keys fit provider naming limits; actual RPC names are recovered from advertised descriptors. Legacy Keychain secret references are unchanged. Cancellation during optional resource/prompt discovery propagates to startup cleanup rather than publishing a partial connection; ordinary discovery errors remain optional. Startup also checks that its original process is still running/current after each await, rejecting transport loss before publishing descriptors. Registry lifecycle waiters unregister on cancellation without cancelling the owner; cancelled initial startup remains retryable and does not publish a server error.
- `MessageTranscript` stores the presentation-only order of reasoning, text, and tool segments. It is kept separate from the wire `content` and `reasoning_details`.

### Generate studio and media

- `StudioHandoff` maps explicit catalog endpoints to six studio tasks. Only older catalog entries without route data use the output modality as a hint. `ORBApp` routes the request through the existing `ShellController`; the destination consumes its exact model ID once. Locking or leaving the destination discards an outstanding selection. Navigation does not submit a job. The four studios cover images, video, speech/transcription and embedding/rerank respectively.
- `ProviderMark` maps known author slugs to bundled Simple Icons SVGs, not remote URLs. SwiftPM packages `ProviderMarks` in `ORB_ORB.bundle`; the signed app looks under `Contents/Resources` and falls back to text for unknown authors. `scripts/verify_bundle.sh` compares the packaged assets and notice against source.

- `MediaServices` has clients for images, video, audio, files, and embeddings/rerank. Image/Video services and Speech/transcription/embedding/rerank `ModalityModelChoices` own shared discovery tasks; departing view cancellation does not strand replacement callers. `MediaEndpointURL` validates every polling URL against `https://openrouter.ai/api/…` before attaching credentials.
- `Jobs/JobController` (with its record types in `ORBCore/Jobs/JobRecord`) keeps a durable record of each video job before polling starts, so jobs can resume after relaunch without being submitted (and paid for) again. Controller queries use checked single-statement reads of core and media fields; failed preparation/iteration or invalid persisted identities block mutations and surface `lastPersistenceError`, rather than treating partial data as empty fields or a missing job. Core and media fields commit together in one checked upsert, including checked parameter bindings; this is not a durable retry queue for failed submissions.
- `ORBCore/Assets/AssetStore` provides content-addressed (SHA-256) atomic writes. `SavedCreations` indexes outputs for the Library. Streamed input files are consumed only after both metadata and Library index commits; failures retain the service-owned download for retry/export. Video polling validates the expected job ID before updating state and merges absent cost from the previous/durable job. New saved videos commit an optional remote job identity with the Library entry; download retries recover that entry and retry a failed separate SQLite link, including after reopening. Older manifests remain readable, but their missing identity cannot be reconstructed automatically.
- Library pending removals are store-owned so separate windows cannot purge each other's Undo bytes. Attachment/inventory SQLite-read failures (including partial iteration or undecodable rows) stop deletion. Single-item Library/Video/Speech and generated Image/Speech exports share managed-destination validation (including filesystem aliases and SQLite sidecars), stage beside the destination, and atomically rename only after a successful copy/write. Bulk export retains its separate no-overwrite behavior. Chat/Agent assistant image cards use `AssistantImageExport` to couple JPEG/PNG bytes to the save panel's suffix/content type and route writes through the same managed-destination exporter; only successful writes show Exported, while encoding/write failures appear inline.
- `RemoteFileList` owns the remote Files page's pagination for the whole app session (the local Library is separate). One shared page task is joined by every caller, so a departing view cannot strand a replacement; list results, errors and cleanup are generation-guarded so a stale GET can never restore a deleted row or overwrite a newer list. Confirmed deletes and successful uploads invalidate any GET begun before the mutation and then reconcile from a fresh first page. Malformed pages are bounded: duplicate IDs never render twice and a repeated cursor (including `A → B → A`) stops pagination with a visible message.

### Credentials

- `ORBCore/Auth/CredentialStore` separates the inference and management roles into different Keychain accounts.
- `KeychainOpenAccess` holds the current Keychain service. Legacy migration runs only after a confirmed missing current item; denied, unavailable, or malformed reads cannot replace current credentials or tombstones. Migration mirrors with add-only semantics. Opaque per-reference revisions invalidate account data and late responses across service instances without exposing credentials.
- `PKCECoordinator` handles browser sign-in with S256 PKCE over a loopback callback. It fails closed on replay or on an origin, path, or state mismatch.

### Recovery ownership boundaries

`JobController` owns complete pending snapshots independently of views. Production uses private versioned UUID envelopes in `Application Support/ORB/JobRecovery`; fixtures opt in explicitly. A scoped directory flock protects generation CAS through SQLite compare-base/save/commit and exact-generation acknowledgement. Recovery precedes launch demotion. Canonical expected-base comparison, not wall-clock ordering, detects changed durable records. Video exposes local Keep durable/Retry candidate/Use journal resolutions pinned to the displayed review token and distinguishes journal-backed from memory-only failures; different remote-owner UUIDs cannot be taken over. Failed reads and corrupt inventories fail closed. No recovery operation submits, downloads or bills remote work; dual-storage failure still loses memory-only state on quit.

Asset deletion uses durable SQLite cleanup inventory plus `BEGIN IMMEDIATE` reservations for participating stores, dedupe, attachments and cleanup. Old cleanup acknowledgement commits before replacement saves. Registered manifests, full creation payloads, expiring Undo tokens and import leases live in SQLite; JSON v2 is exported only after the authoritative commit. Export failure warns without pretending the creation failed. New managed roots collect only proven unowned Library allocations; standalone metadata, attachments, other manifests and live holds block collection. Managed eligibility requires both a durable pre-migration catalog origin from exclusive creation and an exclusive new-root claim tied to filesystem identity. Existing roots (even empty), old catalogs and v1 manifests remain `legacy_blocked`; opaque old pins are not cleared. Upgrade/downgrade quarantines uncertain deletion inventory transactionally without unlinking; conflicting paths stay reserved while unrelated saves remain usable. Safe copy-and-activate migration is not implemented. Bindings reject mixed identities. This protocol does not claim hardware power-loss durability or compatibility with old binaries ignoring the owner tables.

Direct MCP connects join one identity-bearing startup attempt; process existence does not mean initialization readiness. Cancellation detaches a joiner or aborts the owner, and obsolete completion cannot clear a replacement attempt.

### Persistence

`DatabaseManager` owns `~/Library/Application Support/ORB/favorites.sqlite3` (WAL mode). Migrations are idempotent (`CREATE TABLE IF NOT EXISTS`, `CREATE INDEX IF NOT EXISTS`, and `addColumnIfMissing`) and versioned through `PRAGMA user_version` (`DatabaseManager.schemaVersion`). The stored version is read before anything touches the file: a database from a newer ORB is left untouched and the session runs on a temporary in-memory database with an explanatory launch error, and the stamp is never lowered. If the file can't be opened or migrated, ORB also continues on an in-memory database. Originals are never moved or deleted; only genuine corruption (`SQLITE_CORRUPT`/`SQLITE_NOTADB`) makes byte-verified forensic copies under `.orb-database-backups/`, while busy, locked, or other operational failures leave the files alone. Under tests the manager isolates itself to a temporary database on its own.

One connection (`SQLITE_OPEN_FULLMUTEX`) is shared by the main thread and background work. Single-statement writers take the recursive `dbLock` (`locked { }`); transactions use `withImmediateTransaction { }` / `withAssetReservation { }`, which hold `dbLock` *and* SQLite's connection mutex around `BEGIN IMMEDIATE … COMMIT`, so another thread's statement waits instead of running inside the transaction and being rolled back with it. Hot paths are indexed: messages by `(conversation_id, sort_order)`, conversations by `(mode, created_at)`, and a partial index for rows still `streaming` at launch. `loadMessagesGroupedChecked(mode:)` loads every transcript in one query. `compact()` checkpoints the WAL and runs `VACUUM`; call it off the main thread.

Conversation loads use checked SQLite reads: preparation and mid-iteration failures cannot masquerade as empty transcripts. Edit truncation publishes memory only after a transactional replacement save. SQLite text is bound/read with explicit UTF-8 lengths, including embedded NULs.

`AgentUsageAccumulator` adds model-turn usage and keeps missing cost sticky across turns. Paid web-search helpers create separate `Agent Web Search` ledger events, avoiding double counting in the model-run event. `UsageLedger` retains rejected writes in a visible in-memory retry queue with stable event IDs; this is not a durable outbox.

### Experiments

`TestScenarios`, `TestRunner`, and `ORBCore/Experiments/ExperimentEvaluation` keep two things apart. *Completion status* says whether the run finished. The *verdict* says whether deterministic artifact checks passed. A text answer alone is never marked as passed, and spend ceilings check reported model-plus-helper dollars between model runs. They are not hard provider budgets. Model usage and task-local helper accounting remain separate ledger charges; any unknown component stops a budgeted batch while known subtotals are preserved.

## Testing approach

- Swift Testing (`@Test`, `#expect`) only. Network, Keychain, and persistence are injected, so the suite runs fully offline.
- MCP live tests start a local Node mock server (`Tests/ORBTests/Fixtures/mock-mcp-server.mjs`). The streaming latency tests start a local socket server.
- Snapshot rendering and live OpenRouter calls only run when their environment variables are set (see the README's Development section). Otherwise they are reported as skipped.
