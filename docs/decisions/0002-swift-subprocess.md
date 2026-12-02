# 0002 — swift-subprocess 1.0 for agent process spawning: NO-GO

- Status: **Rejected (NO-GO)**, 2026-12-02
- Scope: the `posix_spawn` plumbing behind `run_command` and the other
  process-backed agent tools in `Sources/ORBCore/NativeAgentTools.swift`
  (`ProcessBox`, `spawn`, `runProcess`), and the stdio launch in
  `MCPConnection.swift`
- Spike: swiftlang/swift-subprocess 1.0.2 (pulls apple/swift-system 1.9.0
  into `Package.resolved`), `SubprocessFoundation` trait off, linked
  statically into `ORBCore`; measured on main `b7f4b91` with Swift 6.4 /
  Swift Build

## Context

ORB has no third-party dependencies. Agent commands are started with a
hand-written `posix_spawn` call (`POSIX_SPAWN_SETPGROUP |
POSIX_SPAWN_CLOEXEC_DEFAULT`, stdin `/dev/null`, inherited environment,
`addchdir_np` for the working directory). A lifecycle lock (`ProcessBox`)
serializes group signalling with process observation (pitfall 17): the
leader is observed with `waitid(WNOWAIT)` and reaped only after both pipes
reach EOF, or after a cancellation or time limit has sent the group
`SIGTERM` and, 0.5 s later, `SIGKILL`. Keeping the zombie leader reserves its
PID and process-group ID, so a late `kill(-pgid)` cannot reach an unrelated
group. This plumbing is about 300 lines.

The question was whether swift-subprocess 1.0 could replace that plumbing
and make it lighter. GO required that every process test pass unchanged,
that commands behave identically, that LOC drop, and that the executable
grow by no more than 1 MB.

## Options

1. **Keep the in-house `posix_spawn` plumbing** (status quo).
2. **Idiomatic Subprocess (variant A)**: `run(...)` with `.sequence`
   output, `processGroupID = 0`, and `teardownSequence = [.send(.terminate,
   toProcessGroup: true, 0.5 s)]` for cancellation and time limits.
3. **Subprocess as a spawn-and-reap wrapper (variant B)**: keep ORB's own
   pipes, signalling and lifecycle lock; run Subprocess in an unstructured
   task so its teardown never runs; observe leader exit with a
   `DispatchSource` process source; rely on Subprocess reaping only after the
   body returns.
4. Migrate the MCP stdio launch as well.

## Evidence

Both variants compiled in `ORBCore` under the Swift 6 language mode with no
new warnings and no unsafe escapes. Seven new parity tests were written first
and pass on main: a timed-out command's grandchild that ignores `SIGTERM` is
killed with the group; output from a grandchild that still holds the pipe
after the shell exits is collected; stdin is at end of file; exit codes and
fatal signals are reported as `128 + signal`; the environment and working
directory are inherited; a missing working directory gives the same error
text; and an unrelated open descriptor is not inherited.

**Variant A fails 5 of 32 process tests**, including 3 existing tests:

| Test | Why it fails |
|---|---|
| cancellation terminates spawned descendants (existing) | Teardown is abandoned when the leader exits on `SIGTERM`, so the final group `SIGKILL` is never sent. A grandchild that ignores TERM keeps running. |
| cancellation after leader exit terminates pipe-owning descendants (existing) | Subprocess cancels its pipe I/O when the leader exits, reaps it, and returns. The grandchild that holds the pipe is no longer tracked, so a later cancellation cannot reach it. |
| cancellation signals only the owned process group (existing) | Teardown signals outside ORB's injectable `sendSignal` seam, so no signal is recorded. |
| timed-out grandchild is killed (new) | Same cause as the first row: `sleep 30` survives the time limit. |
| pipe-owning grandchild output is collected (new) | Output written after the shell exits is lost, and the call returns early. |

Variant A therefore regresses pitfall 17.

**Variant B passes**: the 32 process tests and a full run of 1969 tests in
381 suites (main plus the 7 parity tests). Its numbers:

| Measure | main | variant B | Δ |
|---|---|---|---|
| `NativeAgentTools.swift` LOC (`wc -l`) | 1,389 | 1,302 | −87 (−6.3 %) |
| Spawn/lifecycle plumbing, non-blank non-comment lines | 298 | 213 | −85 |
| Stripped release executable | 10,092,672 B | 10,462,704 B | +370,032 B (+3.7 %) |
| Clean `swift build --build-tests` | 75.9 s | 79.2 s | +3.3 s |
| `swift build -c release --product ORB` | 87.5 s | 89.6 s | +2.0 s |
| Unique warnings, clean build (total / sources) | 91 / 14 | 91 / 14 | 0 |
| Packages in `Package.resolved` | 0 | 2 | +2 |
| Third-party Swift sources added to the build | 0 | ~12,400 lines (swift-subprocess) | |

Variant B still fails the brief's "behave identically" requirement:

- **Signal state changes.** Subprocess always spawns with
  `POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF`. Today a child inherits
  the signal mask of the libdispatch worker thread that spawns it. A probe
  command on main reported HUP, INT, QUIT, ABRT, ALRM, TERM, TSTP, CONT,
  TTIN, TTOU, IO, XCPU, XFSZ, VTALRM, INFO, USR1 and USR2 as blocked, and
  `kill -TERM $$` left the shell running (exit 0). Under variant B the mask
  is empty and the same command exits with 143. That is probably a fix (see
  follow-ups), but it is still a behaviour change.
- **The library is mostly bypassed.** Variant B uses only Subprocess's
  spawn, exit monitor and reap. It turns off Subprocess's structured
  cancellation by running it in an unstructured task, does not use its
  teardown sequences or pipe I/O, and adds its own `DispatchSource` exit
  observer. Pitfall-17 safety then depends on a Subprocess internal: the
  leader is reaped only after the body closure returns. The `Execution`
  signalling API implies this order, but no test can show that a future
  upstream change keeps it, because PID-reuse races cannot be reproduced on
  demand.

**MCP stdio launch (option 4).** Subprocess ties a process's lifetime to the
`run` closure. `MCPConnection` is an actor that owns a long-lived `Process`
and checks its identity in startup, termination and shutdown. Adopting
Subprocess would mean restructuring the whole connection lifecycle, not just
the spawn call, and that file belongs to Track K. Foundation `Process` would
therefore remain as a second spawn mechanism either way.

## Decision

**NO-GO; keep option 1.** The idiomatic API (variant A) regresses
pitfall 17. The variant that keeps the tests green (variant B) removes 87
lines but adds:

- two pinned packages and about 12,400 lines of third-party source;
- 361 KiB of executable;
- a network fetch at package resolution in CI, which needs none today;
- a dependency on an internal reap ordering, of which ORB uses about a tenth.

It also cannot serve the MCP path. This fails the Wave 5 principle that a
dependency must remove more weight or risk than it adds.

## Follow-ups (in-house, no dependency)

Status: all three are done — `2c339e7` (signal state, with `W6MProcessSignalTests`), `250f123` (event-driven wait; the 105 process tests pass with the 1 s fallback raised to 30 s) and `a3a62a3` (parity tests).

1. **Replace the 5 ms polling with events.** `ProcessBox.waitForExit` holds
   one libdispatch worker thread per running command for the command's whole
   life, up to the 30-minute limit, and wakes every 5 ms. Variant B's
   continuation-based box (a `DispatchSource` process exit source, a pipe-EOF
   count, and a timer that sends SIGKILL 0.5 s after SIGTERM) can be kept
   with ORB's own `spawn` and an explicit `waitid(WNOWAIT)` and `waitpid`
   reap. That gives the same structure without the package.
2. **Reset the child's signal state** (behaviour change; needs owner
   sign-off). Add `POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF` with an
   empty mask and a default set that covers every catchable signal. Today a
   script's `kill $!` cannot stop a background server it started, and the
   0.5 s SIGTERM grace period never takes effect, because TERM is blocked in
   the whole descendant tree. Cancellation works only because SIGKILL
   follows.
3. **Land the parity tests** with either follow-up: they pin the behaviour
   that a spawn refactor must keep.
