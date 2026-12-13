# Changelog

All notable changes to ORB are listed here. The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/). The marketing version lives in [`VERSION`](VERSION); the bundle build number is the git commit count. Each released version has one **Added**, **Changed**, and **Fixed** list. Pushing a `vX.Y.Z` tag publishes that version's section as the GitHub Release notes (`.github/workflows/release.yml`).

## [Unreleased]

### Added
- **Model browser:** Open a supported model directly in the image, video, speech, transcription, embedding or reranking workspace without submitting a request. Recognized authors use bundled marks with no network lookup.
- **Workspace:** Collapse the main sidebar to an icon rail, hide Chat or Agent history independently, or use Focus to hide both. Reopen recent sessions from the welcome screen and expand grouped tool activity to inspect individual calls.
- **Discovery:** Choose a list density, explore favorites, recent models and new releases, or start with a suggested comparison.
- **Test Suite:** Search scenarios, switch between adaptive cards and a compact list, and compare recorded outcomes, latency, throughput and costs in charts.

### Changed
- **Navigation:** Grouped destinations into Discover, Workspace, Studio and Developer. Updated themes, selection indicators, conversation layouts and Agent access labels.
- **Studios:** Search model choices, expand prompts, choose aspect ratios visually and reveal advanced options as needed. Improved generation status and recovery controls.
- **Library and Settings:** Added date and format filtering, richer previews and quick actions. Clarified usage reporting and automatic masking of key drafts.

### Fixed
- **Compact windows:** Keep the Test Suite header and navigation visible, and prevent the Library layout picker from covering the sort and refresh controls. Speech and Embeddings now prompt for input before estimating cost.
- **Chat and Agent:** Cancel pending attachment sends if the destination changes, and keep session search from taking focus again when history reopens. Restored tool activity distinguishes interrupted calls from completed ones.
- **Chat settings:** Quick controls and advanced settings now agree on the temperature and token limit sent with a request, including after reset.
- **Studios:** Exclude batch-only transcription choices, clear stale vectors and rankings before submitting a new request, and identify the model behind the results.
- **Test Suite:** Switching scenarios in the comparison picker no longer forwards the previous scenario’s instructions.
- **Pricing:** Keep flat image charges separate from per-token prices in provider rows and comparisons.

## [1.3.1] — 2026-12-12

Fixes from the December 2026 backend audit.

### Changed
- **Chat and Agent:** a streaming checkpoint writes only what changed. It no longer re-encodes the conversation's agent history or rewrites every tool row of the run every 750 ms; a checkpoint the throttle skipped is retried, and quitting flushes the visible reply and any pending prompt edit.
- **Chat:** chat sessions no longer store an agent wire history, which duplicated every attachment as base64.
- **MCP:** enabled servers start side by side (up to 6 at once) instead of one after another, so one slow or silent server no longer delays the rest or the first Agent run.
- **Test Suite:** the artifact check runs off the main thread, skips dependency and build folders (`node_modules`, `.git`, `.build`, `Pods`, `target`, virtual environments), stops after 5,000 entries and lists at most 20 file names.
- **Generate:** large image, video and audio request bodies are built off the main thread; the model catalog is decoded off the main thread and an identical refresh is skipped; a video poll that reports nothing new no longer rewrites the job record.
- **Generate:** a studio's model list is reused for 10 minutes instead of being fetched every time the studio opens (**Retry** always asks again), and a stalled model-list request gives up after 15 seconds instead of the generation timeout.
- **Chat and Agent:** a pasted image that needs converting (copied from Preview or a browser) is converted off the main thread, so the composer no longer freezes on a large one.
- **Library:** the list is filtered and sorted once per redraw, and the Library revision is read from one row instead of every saved creation.
- **Interface:** session search, the reasoning panel, the results table and the scroll-follow key no longer redo their work on every keystroke or streamed frame; the API-key presence check is cached instead of querying the Keychain from view bodies; Settings loads credits, activity and key info at the same time.

### Fixed
- **Usage:** one absurdly large provider-reported token count could empty the whole Usage view and trap on save. Counts are now stored as 64-bit, totals saturate, and the summary still lists every model.
- **MCP:** an Agent run is bound to the server connection, configuration and launch secret that existed when it was approved. A server that was replaced, edited and edited back, or given a new secret is refused until the next run.
- **MCP:** a server response larger than 32 MiB closes the connection instead of growing memory without limit, and a server that closes its output is no longer read in a loop.
- **MCP:** **Import from JSON** now imports remote (URL) servers as Streamable HTTP servers instead of skipping them. Headers are not imported: add a token as the bearer token in the server's settings. Entries that use the older SSE transport are skipped with a note.
- **MCP:** a server that announces many tool changes in a row is re-listed once, plus once more if a change arrived meanwhile, instead of once per announcement; an older list can no longer replace a newer one.
- **MCP:** after replacing a remote server's token, Settings says that the next Agent run restarts the server with it (it used to ask for a manual reconnect that is no longer needed).
- **Agent:** `read_file` and `view_image` check the file's kind and size before reading; `read_file` and `search_files` number CRLF files the way editors do; `search_files` stops when the run is cancelled; an attachment cut in the middle of a character is repaired, and non-UTF-8 files are labelled.
- **Agent:** ORB's own control tools say that they cover Agent sessions only.
- **Network:** a `Retry-After` longer than ORB will wait now reports the real status and message (a 503 was shown as a 429); Agent turns wait at least as long as the server asked.
- **Network:** `web_search`, `view_image` and Enhance Prompt no longer leak a network session per call.
- **Command palette:** it searches the whole catalog, shows last activity and acts on the focused model.
- **Chat:** streamed Markdown no longer reuses a cached render for text that differs only in Unicode normalization.

## [1.3.0] — 2026-12-02

### Added
- **MCP:** remote MCP servers over Streamable HTTP. Settings → MCP → **Add Remote Server** takes a URL (https, or plain http for servers on this Mac) and an optional bearer token kept in the Keychain. Remote tools get the same name compaction, approvals and output caps as local ones. Built in-house: +0.13 MB, where the official SDK would have added 2.1 MB ([decision 0003](docs/decisions/0003-mcp-streamable-http.md)).
- **Releases:** each release also publishes `ORB-<version>.dSYM.zip` (listed in `SHA256SUMS`) so crash reports can be symbolicated.
- **Docs:** [`docs/build-and-release.md`](docs/build-and-release.md), and decision records in [`docs/decisions/`](docs/decisions/) for GRDB (not adopted), swift-subprocess (not adopted) and the MCP HTTP transport.

### Changed
- **Requires macOS 15** (was 14), for `Synchronization.Mutex` and the scroll-geometry APIs.
- **Smaller download:** the bundled executable is stripped and its symbols ship separately: about 10 MB instead of 28.6 MB; the app zip is about 5.4 MB instead of 7.7 MB.
- **Architecture:** the code is split into three SwiftPM modules: `ORBCore` (UI-free logic and storage), `ORBDesign` (design system) and the `ORB` app. All three build in the Swift 6 language mode with full data-race checking. Small edits rebuild up to 3× faster.
- **State:** every app model uses Observation (`@Observable`) instead of `ObservableObject`, so a view redraws only when a value it reads changes. Combine remains only where a real publisher is needed.
- **Chat and Agent** share one conversation screen (`ConversationScreen`) instead of two near-copies, and follow streaming output with scroll-geometry tracking.
- **Logging:** runtime logs go through `os.Logger` (`ORBLog`) with privacy annotations; a test fails if a log call could expose keys, prompts or message text.
- **Agent:** `run_command` waits for exit, output and cancellation events instead of polling every 5 ms.
- **Code health:** the whole tree is formatted with swift-format (blocking in CI), Periphery-reported dead code is removed, and the build has zero compiler warnings outside the known baseline.

### Fixed
- **Agent:** commands started by `run_command` no longer inherit a blocked signal mask, so a script's `kill $!` stops a background process it started and the 0.5 s SIGTERM grace period on cancel works.
- **Chat and Agent:** at the 960-pt minimum window, opening Session settings no longer pushes the app sidebar off the left edge. The session list steps aside while the inspector is open, and a long model name truncates instead of widening the window.
- **Images and Library:** Open, Copy, Reveal and Share failures in the creation menu now show an error instead of failing silently.
- **Stability:** a crash when `NSApp` was not yet created (seen in tests) and a notification-permission callback that could have tripped Swift 6's main-actor check are fixed.

## [1.2.0] — 2026-11-14

### Added
- **Releases:** tagged builds (`v*`) publish an optimized, ad-hoc signed `ORB.app` zip with a `SHA256SUMS` file on the GitHub Releases page.
- **Storage:** Settings → Advanced → Storage & Diagnostics shows what ORB's data uses on disk, reveals it in Finder, copies a key-free diagnostics summary, and has **Compact Database** (reclaims space left by deleted conversations and images, with before/after sizes).
- **Chat:** syntax highlighting for closed code blocks in common languages, with a scroll hint for long lines; Choose Model (⌘L), Find in Conversation (⇧⌘F), Continue for replies cut off at the length limit, and Up in an empty composer to edit the last message.
- **Chat and Agent:** message delete is undoable, and "Delete with reply" removes a question together with its answer. Session deletes from the sidebar row are undoable too.
- **Agent:** `run_command` shows live output in its card while it runs, takes an optional timeout (default 120 s, max 30 min) and returns partial output on timeout. Quitting ORB stops every command the agent started.
- **Agent:** `write_file` reports created/modified with a line diff, shown in the approval sheet before writing; tool cards show commands, scripts and file contents readably instead of escaped JSON.
- **Agent:** while a tool waits for approval the run strip and sidebar say so, the Agent sidebar item shows a shield badge, and a notification reaches you in another app.
- **MCP:** live server status, Apply for edited servers, an environment and Keychain-secret editor, a working folder setting, stderr in failure messages, and paging through large tool/resource/prompt lists.
- **Model browser:** the whole catalog (image, video, speech and embedding models too) with relevance-ranked search, Batch API variants (hidden by default), p50 latency/throughput with percentiles, Markdown descriptions, and an API tab with curl/Python/TypeScript snippets.
- **Generate:** saved videos play inside the studio with poster thumbnails; an audio player in Speech; an embeddings similarity heat map; estimated pre-run cost; per-studio prompt history and "Open in Studio"; drag and drop into studios; Dismiss for finished jobs and "Show in Library".
- **Test Suite:** text-mode custom tests with an expected output, editing and confirmed delete; time to first token and tokens/second for text probes (stored with results); side-by-side Markdown answers; a response column in CSV export.
- **App:** Check for Updates… plus a quiet daily release check, Lock ORB (⌃⌘L), a complete grouped shortcut sheet, and a Help menu that opens the project README, issues and release notes.

### Changed
- **Packaging:** `build_app.sh` packages the optimized release configuration by default; `--debug` opts in to the unoptimized build. CI compiles and packages the release configuration.
- **Info.plist:** adds an Apple Events usage description (Agent automation, only with Computer Access on), the Developer Tools app category, a copyright line, and the development region.
- **CI:** runs on `main` are no longer cancelled by a newer push (only superseded pull-request runs are). The build fails if unique compiler warnings rise above `scripts/warnings-baseline.txt`.
- **App shell:** ORB has a single main window; menu commands and `orb://` links reuse it (or reopen it after ⌘W). ⌘F searches the current section: the collection on screen in the browser, sessions in Chat and Agent.
- **Defaults:** Chat, Agent, Test Suite and ⌘N pick their default model from the live catalog (pinned, then favourites, then recents, then a current model from a well-known family) instead of a hard-coded ID, and never a batch, image or embedding model.
- **Files:** opens on the local Library, which no longer shows the "add a key" banner; uploading still needs a key.
- **Images:** Enhance with AI works without an Agent-pinned model (it uses the Chat default or a fast text model) and says which model it will use.
- **Agent:** a tool call cut off by the output limit goes back to the model as an error and the run continues; only repeated overflows stop the run. Approve is a click or ⌘Return, never plain Return. File tools ask before writing outside the workspace or touching credential or code-running locations.
- **Settings:** OP Mode and App Lock live in General → Security; Network timeouts moved into Advanced. The text-size control was withdrawn until every view scales.
- **Model menu:** reads "Remove from Compare" for a compared model and disables Chat with Model for models that cannot chat.

### Fixed
- **Model browser:** image and audio models that charge per image, per image token or per request no longer show as "Free"; rows show that price instead, and a zero context length is hidden rather than shown as "0 ctx".
- **Launch speed:** messages, conversations, and interrupted-stream recovery use indexes, so opening ORB with a long chat history no longer scans the whole messages table once per conversation.
- **Database safety:** ORB refuses to open a database written by a newer version (it shows an error and runs with a temporary database instead) and never lowers the stored schema version.
- **Database safety:** a write from one thread can no longer be rolled back by another thread's failed asset or Library transaction.
- **MCP / tool cards:** top-level JSON strings are escaped correctly, and NaN or infinite numbers are written as `null` instead of invalid JSON.
- **Launch speed:** Chat and Agent load every transcript in one query instead of one query per conversation.
- **Chat:** a failed or stopped regeneration restores the original reply; sends and finished replies save only the changed rows; HEIC/BMP/TIFF attachments are re-encoded (long edge 2048 px) off the main thread; text and code files are inlined with an honest size cap; sent messages show image thumbnails and file chips; the context gauge starts from the last reported usage; sessions are ordered by last activity.
- **Agent:** the status reads "Waiting for your approval" instead of "Running tool" while a prompt is open; error hints name only controls that exist in Agent; fetch_url stops at its size cap and skips binary downloads; the system prompt lists only advertised tools.
- **Model browser:** endpoint latency/throughput decode the current API shape; the cached catalog shows at once and refreshes when stale; ⌘F and "reveal model" keep the current collection, filters and search; Agent is disabled for models without tool calling.
- **Generate:** catalogs load without a key; Generate Video frees up once the job is accepted (up to four polling jobs); embedding and rerank runs track progress separately; file reads happen off the main thread; one no-key notice per studio.
- **Test Suite:** comparisons and failed or cancelled runs record partial spend, the spend ceiling is checked after every agent turn (30-turn budget), latency excludes approval waits, exact-output probes can pass, the leaderboard ignores cancelled runs, and custom-test results open.
- **Settings and shell:** the sidebar credit balance refreshes after spending; App Lock prompts once per lock and treats Cancel as cancel; the onboarding sheet never appears over the lock screen; the in-app Reduce Motion setting reaches every animation.

## [1.1.0] — 2026-11-13

Never tagged; this is the version stamped into builds from `main` between 1.0.0 and 1.2.0.

### Added
- **App shell:** regrouped sidebar (Browse / Create / Evaluate), command palette, tabbed Settings scene, first-run onboarding, empty states for a missing key, app toasts, a job notification sound, and an About window.
- **Model browser:** filters, side-by-side compare, redesigned rows and detail view, and offline and empty states.
- **Chat and Agent:** session search, date groups, pinning, a context gauge, slash commands, presets, a run strip, jump-to-unread, message actions, rename, duplicate/branch, undoable delete, an inspector, and a drop target.
- **Agent:** a real approval prompt for terminal, computer-control, and MCP tools, with approve-for-run; stopping a run denies pending approvals. OP Mode (off by default) skips the prompt without granting extra capabilities.
- **Generate:** a shared Library with grid and list views, search, type filters, bulk export, Quick Look, and delete with Undo. Presets for Images, Speech, and Embeddings, spend-ceiling progress, and honest job states in Video.
- **Accessibility:** 11 pt minimum text size, labelled icon buttons, Reduce Motion and Increase Contrast support, a working text-size setting, and accent color choice.
- **Test Suite:** sortable results with a verdict legend.
- **Repository:** GitHub Actions CI (build, warning count, test, ad-hoc `ORB.app` artifact, logs), `VERSION`-driven versioning, a committed app icon (`Resources/AppIcon.icns`, generated by `scripts/make_icon.swift`), the `orb://` URL scheme, strict concurrency checking (`targeted`, as warnings), a README, architecture notes, contributing and security guides, and issue/PR templates.

### Changed
- **Packaging:** `build_app.sh` runs in strict mode, finds the binary with `swift build --show-bin-path`, and gained `--release`, `--build`, `--adhoc` (automatic under `CI`), and `--output`.
- **Storage:** registered Library contents, expiring Undo tokens, and import ownership commit to SQLite first; `creations.json` is a compatibility export written afterwards. New managed Library roots reclaim unowned files once their Undo/import holds expire. Existing (legacy) roots still keep removed files' bytes.
- **Storage:** asset deletion commits metadata removal and a cleanup inventory before unlinking files, and interrupted cleanup resumes on the next open.
- **Corruption recovery:** ORB makes byte-verified copies of the database and its sidecars and never moves or deletes the originals. It stays on a temporary database until the original is repaired.
- **Video:** failed job writes keep complete snapshots in a private local recovery journal. Changed records need an explicit local choice instead of a timestamp overwrite, and records that exist only in memory are labelled as lost on quit.
- **Tests:** opt-in integration and snapshot tests report as skipped instead of silently passing. `.gitignore` covers signing material, env files, local databases, and agent workspaces.

### Fixed
- **Chat and Agent:** Shift-Return inserts a new line, and a restored draft keeps the caret at its end. Editing a message no longer deletes the rest of the conversation until the edit is sent. Sessions open at the latest message. Chat sampling settings persist. Stop is recorded as interrupted. A missing API key is no longer reported as a rejected key. First-run Chat defaults to a well-known model.
- **Agent and MCP:** a startup race that orphaned server processes, crashed servers still being advertised, enabling a server not connecting it, arguments with spaces being split, oversized tool results (now capped at 100 KB), tool-call IDs reused across turns, and four crash paths. Concurrent connects share one startup; cancelled startup or discovery never publishes a half-connected server and can be retried. MCP tool names stay unique and within provider length limits.
- **Approvals:** missing approval infrastructure denies the call. Test Suite project commands always ask, even in OP Mode.
- **Generate:** a video job that was polling when ORB quit can be resumed; a rejected submission is recorded as failed; a remote failure is no longer shown as a network error; split image requests get distinct seeds; Generate waits for the model's options; `.mov` and `.gif` creations keep their extension. Video polls check the job ID and keep known costs, including an explicit $0.
- **Generate:** failed saves keep the paid output for retry; a video re-download after a failed link write no longer duplicates the Library entry; shared bytes stay while another window still offers Undo; failed metadata reads stop cleanup instead of orphaning files. Exports refuse managed assets, manifests, and database files (including aliases) and never destroy an existing destination on failure. Assistant image exports report write failures and use a filename matching the JPEG/PNG encoding.
- **Files:** pagination has one owner, so a stale page can't restore a deleted file or overwrite a newer list; uploads and deletes refresh from page one; duplicate rows or repeating cursors stop loading instead of looping. Deleting a remote file requires confirmation.
- **Model browser:** compare selections are pruned against the catalog, the detail pane refreshes with the catalog, loading state renders during a refresh, free endpoints rank first, uptime is rounded, notes are flushed on quit, endpoint rows stay distinct, and switching collections no longer leaves another collection's model in detail. Favorites badge and list agree; favorites missing from the catalog show as "N unavailable" and are kept.
- **Settings and shell:** switching Light → System no longer leaves mismatched text and controls. JSON Schema fields are saved, `orb://` links arriving while locked run after unlock, Open Compare moved to ⌃⌘C, usage totals match the chart (with a dated axis and hover readout), and removing the inference key leaves management-key data alone. Credential migration never overwrites a current key or a deletion; account data refreshes after a key change.
- **Core:** thread-safe database access, checked conversation reads, transactional edit truncation, lossless Unicode in SQLite and streams, streamed events up to 32 MB (images), `Retry-After` honoured only up to the retry ceiling, string error codes in streams, offline sends that fail fast, and checked numeric conversions that prevent malformed-input crashes. Responses/Messages/Batch adapters frame events independent of network chunk boundaries and only count explicit 2xx batch items as successes. Reasoning details keep unexpected field shapes for tool continuation.
- **Usage:** missing prices stay unknown instead of $0, web-search helper costs are recorded separately, and failed ledger writes can be retried from Settings → Usage.
- **Interface:** the Chat and Agent welcome fits above the composer, Generate is pinned in Images, the lock screen is readable in light mode, Appearance controls are aligned, the inspector attaches to the pane root, the Library grid is uniform, and there is no stray focus ring. Accessibility labels name each model row, sidebar destination, and detail action.

## [1.0.0] — 2026-10-01

First public release under the MIT license.

### Added
- **Model browser:** Public OpenRouter catalog with search, modality and capability filters, sorting, per-provider endpoint details, favorites, and notes.
- **Model browser:** Model picker recents and sorting. Separate Chat and Agent default models.
- **Chat:** Streaming chat completions with full generation settings, multimodal attachments, Markdown rendering (incremental block parsing, tables, nested and task lists), cost and token tracking.
- **Chat:** Inline reasoning disclosures, grouped tool rows, and a persisted transcript order.
- **Chat:** Multi-select bulk session deletion, conversation export, and recovery of interrupted streams after relaunch.
- **Agent:** Native function-calling agent: files, shell (process-group cancellation), AppleScript, screen capture, input events, memory, and planning.
- **Agent:** Deny-by-default tool policy, workspace path guard, and turn-budget final summary.
- **Agent:** Recovery from phantom or malformed tool calls, reasoning-only turns, TLS and 5xx retries, and 400 responses caused by reasoning payloads.
- **MCP:** Stdio MCP servers with namespaced tools, resources, and prompts bridged as synthetic tools. Configuration import, probing, and migration of secret environment variables to the Keychain.
- **Generate:** Unified studio for Images (multi-image, editing, reference images, full-screen viewer, prompt enhance), Video (durable resumable jobs), Speech and transcription, Files, and Embeddings and rerank.
- **Generate:** Saved creations, a content-addressed asset store, and a permanent usage and cost ledger with a Settings Usage tab.
- **Generate:** Studio work keeps running across navigation.
- **Account and security:** Separate inference and management key roles in the Keychain. Credits and activity use the management key only.
- **Account and security:** Touch ID / password lock screen with auto-lock. Keychain storage restricted to ORB, with a one-time migration of legacy items.
- **Account and security:** PKCE sign-in coordinator.
- **Account and security:** Responses, Messages, and Batch API adapters plus read-only management inventory (contract-tested).
- **Test Suite:** Built-in project scenarios and text probes. Deterministic verdicts separate project builds from unverified text answers. Dollar spend ceiling for comparison batches. Optional user input added to scenarios.
- **Platform:** SQLite persistence with graceful recovery, configurable network timeouts, and a stable self-signed code-signing identity for local builds.

## Pre-1.0 (2026-08)

- Initial SwiftUI model browser ("OpenRouterBrowser"), renamed to ORB.
- API key management, credits and activity, chat playground.
- First native function-calling agent, MCP support, conversation store, streaming and Markdown rendering, and the `StreamPublishCoalescer`.

[1.3.1]: https://github.com/Eplisium/orb/releases/tag/v1.3.1
[1.3.0]: https://github.com/Eplisium/orb/releases/tag/v1.3.0
[1.2.0]: https://github.com/Eplisium/orb/releases/tag/v1.2.0
