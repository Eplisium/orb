import Foundation
import Testing

@testable import ORBCore

/// A stdio MCP server that announces `tools/list_changed` in a burst: each
/// `burst` call adds 30 tools one by one, with a notification for each, and
/// `stats` reports how many `tools/list` requests it has answered.
private let listChangedBurstServer = #"""
    import json, sys
    extra = 0
    lists = 0
    def send(obj):
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
    def tool(name):
        return {"name": name, "description": name, "inputSchema": {"type": "object", "properties": {}}}
    for line in sys.stdin:
        line = line.strip()
        if not line: continue
        msg = json.loads(line)
        method = msg.get("method"); mid = msg.get("id")
        if mid is None: continue
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2024-11-05", "capabilities": {"tools": {"listChanged": True}}, "serverInfo": {"name": "burst"}}})
        elif method == "tools/list":
            lists += 1
            names = ["burst", "stats"] + ["extra%02d" % i for i in range(extra)]
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": [tool(n) for n in names]}})
        elif method == "tools/call":
            name = (msg.get("params") or {}).get("name")
            if name == "burst":
                for _ in range(30):
                    extra += 1
                    send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
            send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": str(lists)}]}})
        else:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "nope"}})
    """#

private let listChangedPython = "/usr/bin/python3"

private let listChangedPythonWorks: Bool = {
    guard FileManager.default.isExecutableFile(atPath: listChangedPython) else { return false }
    // /usr/bin/python3 is a shim that can lack a real interpreter.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: listChangedPython)
    process.arguments = ["-c", "print(1)"]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    do { try process.run() } catch { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
}()

/// Audit C8: a burst of `list_changed` notifications is one re-list plus at
/// most one follow-up, never one per notification.
@Suite("Audit fix: list_changed coalescing")
struct AuditFixListChangedTests {
    @Test(
        "30 notifications in a row cost two re-lists and end on the newest list",
        .enabled(if: listChangedPythonWorks, "requires a working /usr/bin/python3"), .timeLimit(.minutes(1)))
    func burstIsCoalesced() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("orb-auditfix-burst-\(UUID().uuidString).py")
        try listChangedBurstServer.write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }
        let connection = MCPConnection(
            config: MCPServerConfig(name: "auditfix-burst", command: listChangedPython, args: [script.path]),
            secretStore: InMemoryCredentialStore())
        try await connection.connect()
        #expect(await connection.tools.count == 2)

        for round in 1...2 {
            _ = try await connection.callTool(name: "burst", arguments: .object([:]))
            let expected = 2 + 30 * round
            let deadline = ContinuousClock.now + .seconds(30)
            while await connection.tools.count < expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await connection.tools.count == expected)
            // Every notification of the burst was written before the server
            // read the first re-list, so that one already saw all 30 tools;
            // the follow-up pass is the only other request allowed.
            try await Task.sleep(for: .milliseconds(300))
            #expect(await connection.listRefreshCount <= 2 * round)
            #expect(await connection.listRefreshCount >= round)
        }
        // The server's own count: one list at connect, at most two per burst.
        let stats = try await connection.callTool(name: "stats", arguments: .object([:]))
        let lists = try #require(Int(stats.content.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(lists <= 5, "\(lists) tools/list requests for two bursts")
        #expect(await connection.tools.last?.toolName == "extra59")
        await connection.shutdown()
    }
}
