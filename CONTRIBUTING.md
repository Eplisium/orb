# Contributing to ORB

Bug reports, fixes, and focused features are welcome.

## Setup

- Xcode 27 / Swift 6.4 or newer (Xcode or the Command Line Tools). ORB runs on macOS 15 or newer.
- No other dependencies.

```bash
git clone https://github.com/Eplisium/orb.git
cd orb
swift build --build-tests
swift test --skip-build --no-parallel
swift build -c release && bash build_app.sh --adhoc && open ORB.app   # optional: run the packaged app
```

[docs/build-and-release.md](docs/build-and-release.md) covers packaging (stripped app plus dSYM), formatting, the dead-code scan, the warnings gate, CI, and the release flow.

## Before you open a pull request

1. **Build and test cleanly.**
   ```bash
   set -o pipefail
   swift build --build-tests 2>&1 | tee build.log
   swift test --skip-build --no-parallel        # what CI runs
   bash scripts/check_warnings.sh build.log     # CI fails if warnings rise above the baseline
   ```
   Don't pipe test output through `grep` or `tail` without `pipefail`. Otherwise a failing run can look like it passed. Run the full suite serially (`--no-parallel`); a few streaming tests measure wall-clock timing. If you remove warnings, lower the numbers in `scripts/warnings-baseline.txt` in the same commit.
2. **Format what you touch.** `bash scripts/format.sh <changed files>` applies `.swift-format`; `bash scripts/lint_format.sh --summary` reports the rest. CI runs the lint with `--strict`, so any finding fails the build. Don't reformat files you aren't otherwise changing.
3. **Add tests.** Use Swift Testing (`import Testing`, `@Test`, `#expect`). For bug fixes, write a failing test first where practical.
4. **Keep tests offline and hermetic.** Tests must never read the real Keychain, call OpenRouter with a key, or write the production database (`~/Library/Application Support/ORB`). Inject stores, clients, and transports instead. `DatabaseManager` isolates itself to a temporary database under tests. Put on-disk fixtures under `ORBTestScratch.root` (the resolved system temporary directory), never a path in your home directory.
5. **Gate opt-in tests with traits**, not early returns, so they show as skipped:
   ```swift
   @Test("…", .enabled(if: ProcessInfo.processInfo.environment["MY_FLAG"] != nil, "why"))
   ```
   Run rendering snapshot tests separately from the full suite (see the README).
6. **Update docs.** Update the README, `docs/ARCHITECTURE.md`, and add an entry to the unreleased version's **Added**, **Changed**, or **Fixed** list in `CHANGELOG.md` if behavior changes.

## Conventions

- Commits follow [Conventional Commits](https://www.conventionalcommits.org/): `feat(agent): …`, `fix(chat): …`, `docs: …`, `ci: …`, `test: …`.
- Keep files focused. Prefer a new small file over making a 1,000-line file longer.
- UI services are `@MainActor`. Strict concurrency checking is on (as warnings), so don't add new data-race warnings.
- Database changes must be idempotent: use `CREATE TABLE IF NOT EXISTS` / `CREATE INDEX IF NOT EXISTS` / `addColumnIfMissing`. Bump `DatabaseManager.schemaVersion` only for a real schema migration that older builds can't safely use: ORB refuses to open a database stamped with a higher version than it supports.
- Writes and transactions in `DatabaseManager` go through `locked { }` / `withImmediateTransaction { }` so a statement from another thread can never run inside (and roll back with) someone else's transaction.
- Security-sensitive code (credentials, tool policy, approvals, MCP launch, URL validation) must fail closed. Add tests for the denial paths.

## Never commit

- API keys, `.env` files, or anything in `codesign/` (signing keys and certificates).
- Absolute paths that include a username (`/Users/<name>/…`). Use `NSHomeDirectory()` or relative paths.
- Built bundles (`ORB.app`), local databases, or agent and tool workspaces (`.hermes*`).

`.gitignore` covers these, but check the staged diff anyway (`git diff --cached`).

## Reporting bugs and security issues

Use the issue templates for bugs and feature requests. **Don't** file public issues for vulnerabilities. See [SECURITY.md](SECURITY.md).
