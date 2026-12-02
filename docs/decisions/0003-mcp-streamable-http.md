# 0003 — Remote MCP servers over Streamable HTTP (in-house client)

Status: accepted (Wave 5, Track K) · Decision: **GO — in-house client; the official SDK is rejected**

## Context

ORB could only reach MCP servers it launches itself (stdio). Many hosted MCP
servers are reachable only over the network through the Streamable HTTP
transport (MCP 2025-03-26 and later): JSON-RPC sent as HTTP POST, with each
reply returned as JSON or as a Server-Sent-Events stream. The stdio path
is proven and stays in-house. The question was how to add the remote
transport.

GO bar (wave brief):
- It builds in ORBCore under Swift 6 mode with no unsafe escapes.
- The executable grows by no more than 1.5 MB.
- An in-test loopback HTTP server (no internet) proves initialize → tools/list
  → tools/call → error mapping → cancellation through `MCPRegistry`.

## Options

### A. `modelcontextprotocol/swift-sdk` 0.12.1 (spec 2025-11-25)

Evaluated at tag 0.12.1 (a0ae212), pinned `.upToNextMinor`, and built into a
snapshot of ORB, with `Client` and `HTTPClientTransport` used from an ORBCore
actor.

| Criterion | Result |
|---|---|
| Builds in Swift 6 mode | Yes. Our side compiles cleanly. |
| No unsafe escapes | **Fails.** The SDK itself has 13: 7× `@unchecked Sendable` (Messages, TokenStorage, OAuth), 2× `@preconcurrency import SystemPackage`, 1× `@preconcurrency protocol` and 1× `nonisolated(unsafe) var connection` (NetworkTransport). |
| Executable growth ≤ 1.5 MB | **Fails.** The stripped ORB executable was 12,220,376 B, against 10,092,672 B on main: **+2.13 MB**. On its own, a minimal SDK client strips to 2,170,856 B, against 51,656 B for an empty executable. |
| Dependency surface | 13,749 LOC in `Sources/MCP`. It pulls 6 packages: swift-system, swift-log, eventsource, swift-nio, swift-atomics and swift-collections, plus docc-plugin pinned to `branch: main`. |
| Release build (`-c release --product ORB`, fresh) | 104 s. |

It also has API friction. `Client.callTool` has two overloads, and they make an
un-annotated call ambiguous. Its stdio transport would sit unused next to ORB's.

### B. A small in-house client (chosen)

A new `MCPServerConnection` actor protocol is the seam. `MCPRegistry` routes
through it to either the existing stdio `MCPConnection` or the new
`MCPHTTPConnection`. Tool-name compaction, the agent approval policy and output
caps all sit above this seam, so remote tools get exactly the treatment stdio
tools get. `MCPWire` now holds the JSON-RPC payload handling (paging,
descriptor parsing, error mapping, resource/prompt text) and both transports
share it.

| Criterion | Result |
|---|---|
| Unsafe escapes | None in Sources. The transport uses `Synchronization.Mutex` and checked continuations. |
| Executable growth | Packaged with `build_app.sh`, the stripped executable is 10,226,368 B: **+133,696 B (+0.13 MB)**. With the same plain `strip` used for the SDK figure, it is 10,286,032 B, which is 1.93 MB smaller than the SDK build. |
| New code | 1,005 LOC in `Sources/ORBCore/MCP/`. That is 158 LOC for the protocol and the shared wire code, 223 for the transport and SSE parser, and 624 for the connection. `MCPConnection.swift` lost 54 lines to the shared wire code. |
| Release build (same command, fresh) | 88 s. |
| Dependencies | None. |

## Decision

**GO with option B.** It is the lighter option. It meets every point of the
bar, and the SDK fails two (unsafe escapes and size).

## What ships

- **Config.** `MCPServerConfig` gains `url` and `bearerTokenRef`. Both are
  optional, so existing stdio configs decode and re-encode byte-for-byte.
- **Bearer token.** The token lives in the credential store under its own
  reference, `orb-mcp-http-v1-<id>-bearer`. The config keeps only that
  reference. Deleting a server deletes the token.
- **Transport.** Each request is a POST that accepts
  `application/json, text/event-stream`. Replies can be JSON, a batch or an SSE
  stream.
- **Session headers.** `Mcp-Session-Id` and `MCP-Protocol-Version` go on every
  request after `initialize`. `shutdown` ends the session with a DELETE. If the
  server forgets the session (HTTP 404), the row disconnects and says why.
- **Protocol versions.** The client offers 2025-11-25. It accepts 2025-11-25,
  2025-06-18 and 2025-03-26.
- **Deadlines and cancellation.** These match stdio. Every request has an
  absolute deadline. If the caller cancels, or the deadline passes, ORB sends
  `notifications/cancelled` with the request id ("Cancelled by client" or
  "Request timed out"). It never does this for `initialize`.
- **Server messages on a response stream.** `ping` gets a reply. Other server
  requests get "method not found". `*/list_changed` makes ORB re-list.
- **Safety.**
  - The URL must be https. Plain http is allowed only for localhost or
    127.0.0.1.
  - A user name or password inside the URL is rejected.
  - Redirects are refused and reported, so the bearer token never follows a 3xx.
  - Each SSE event, and each JSON body, is capped at 32 MB.
- **Settings UI.** An "Add Remote Server" button. A remote row shows a URL
  field and a write-only bearer-token field instead of the
  command, arguments, folder and environment fields.

Not implemented; both are optional in the spec:
- the standalone GET stream for unsolicited server messages;
- resuming a broken stream with `Last-Event-ID`.

OAuth authorization is out of scope. Only a static bearer token is supported.

## Evidence

`Tests/ORBTests/W5MCPHTTPTests.swift` has 19 tests in 3 suites. They run
against an in-process loopback server that speaks real HTTP: SSE with CRLF line
endings, comment lines and multi-line data. The tests cover:
- initialize → paged tools/list → tools/call through the registry, with the
  bearer, session and version headers checked;
- the resource and prompt bridges;
- JSON-RPC errors and `isError` mapping;
- 401 shown as the row's error, and a missing Keychain token failing closed;
- caller cancellation and a deadline timeout, each sending
  `notifications/cancelled`;
- DELETE on shutdown, and recovery from an expired session;
- the probe;
- list_changed;
- version negotiation;
- refusing redirects, and an unreachable server;
- URL validation, the SSE parser, config round-trips and the token lifecycle.

Red first: three targeted mutations made the matching tests fail.
- Following redirects failed the redirect test.
- Dropping the cancel notification failed the cancellation and timeout tests.
- Dropping the `MCP-Protocol-Version` header failed the end-to-end and probe
  tests.

Full suite: 1981 tests in 383 suites, green. Warnings: total 91, sources 14,
the same as main.
