import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@Suite("MCP fix: stdout line framing")
struct MCPFixLineBufferTests {
    private func feed(_ buffer: inout MCPLineBuffer, _ bytes: Data, chunk: Int) -> (lines: [Data], overflowed: Bool) {
        var lines: [Data] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + chunk, bytes.count)
            let framed = buffer.append(bytes.subdata(in: offset..<end))
            lines += framed.lines
            if framed.overflowed { return (lines, true) }
            offset = end
        }
        return (lines, false)
    }

    @Test("a multi-MB line delivered in small chunks is searched once per byte and parsed once")
    func largeLineInSmallChunks() throws {
        let text = String(repeating: "x", count: 4 * 1024 * 1024)
        let line = Data(#"{"jsonrpc":"2.0","id":7,"result":{"text":""#.utf8) + Data(text.utf8) + Data(#""}}"#.utf8)
        var buffer = MCPLineBuffer()
        let framed = feed(&buffer, line + Data([0x0A]), chunk: 1_000)
        #expect(!framed.overflowed)
        #expect(framed.lines.count == 1)
        #expect(framed.lines.first == line)
        #expect(buffer.bufferedByteCount == 0)
        // The old reader rescanned from byte 0 on every chunk (about 8.8 GB here).
        #expect(buffer.searchedByteCount == line.count + 1)
        let only = try #require(framed.lines.first)
        let parsed = try #require(MCPConnection.parseLine(only)?.objectValue)
        #expect(parsed["result"]?.objectValue?["text"]?.stringValue?.utf8.count == text.utf8.count)
    }

    @Test("lines split across chunks, several lines per chunk, empty lines and banners", arguments: [1, 2, 3, 7, 64, 4_096])
    func splitLines(chunk: Int) {
        let stream = "banner text\n\n{\"id\":1}\n\r\n{\"id\":2}\r\n\n\n{\"id\":3}\npartial"
        var buffer = MCPLineBuffer()
        let framed = feed(&buffer, Data(stream.utf8), chunk: chunk)
        #expect(!framed.overflowed)
        let lines = framed.lines.map { String(decoding: $0, as: UTF8.self) }
        // Empty lines are skipped; everything else is handed on untouched.
        #expect(lines == ["banner text", "{\"id\":1}", "\r", "{\"id\":2}\r", "{\"id\":3}"])
        #expect(buffer.bufferedByteCount == "partial".utf8.count)
        #expect(buffer.searchedByteCount == stream.utf8.count)
        let ids = framed.lines.compactMap { MCPConnection.parseLine($0)?.objectValue?["id"] }
        #expect(ids == [.number(1), .number(2), .number(3)], "banner and blank lines are not messages")
        let rest = buffer.append(Data(" line\n".utf8))
        #expect(rest.lines.map { String(decoding: $0, as: UTF8.self) } == ["partial line"])
    }

    @Test("a line may be exactly the cap; one byte more overflows, with or without a newline")
    func lineCap() {
        var exact = MCPLineBuffer(maximumLineBytes: 1_024)
        let fits = exact.append(Data(repeating: 0x61, count: 1_024) + Data([0x0A]))
        #expect(!fits.overflowed)
        #expect(fits.lines.first?.count == 1_024)

        var terminated = MCPLineBuffer(maximumLineBytes: 1_024)
        let tooLong = feed(&terminated, Data(repeating: 0x61, count: 1_025) + Data([0x0A]), chunk: 4_096)
        #expect(tooLong.overflowed)
        #expect(tooLong.lines.isEmpty)

        var flood = MCPLineBuffer(maximumLineBytes: 1_024)
        let open = feed(&flood, Data(repeating: 0x61, count: 64 * 1_024), chunk: 100)
        #expect(open.overflowed)
        #expect(flood.bufferedByteCount <= 1_024 + 100, "the flood is stopped at the cap, not buffered")

        var mixed = MCPLineBuffer(maximumLineBytes: 16)
        let before = mixed.append(Data("{\"id\":1}\n".utf8) + Data(repeating: 0x61, count: 64))
        #expect(before.overflowed)
        #expect(before.lines.count == 1, "a complete line before the flood is still delivered")
    }

    @Test("a line that is not valid UTF-8 still parses the way the String route did")
    func invalidUTF8Line() {
        let line = Data(#"{"id":4,"result":{"text":"a"#.utf8) + Data([0xFF]) + Data(#"b"}}"#.utf8)
        let parsed = MCPConnection.parseLine(line)?.objectValue
        #expect(parsed?["id"] == .number(4))
        #expect(parsed?["result"]?.objectValue?["text"]?.stringValue == "a\u{FFFD}b")
        #expect(MCPConnection.parseLine(Data("npm WARN deprecated".utf8))?.objectValue == nil)
    }
}

/// Offline stdio fixture. No files, network, credentials or children; exits
/// when stdin closes and after 20 s at the latest. It writes with `writeSync`
/// so closing fd 1 leaves the process alive.
private let mcpFixReaderFixture = #"""
    import fs from "node:fs";
    import readline from "node:readline";
    if (process.argv[2] === "no-stderr") fs.closeSync(2);
    const lifetime = setTimeout(() => process.exit(0), 20000);
    process.stdin.on("end", () => process.exit(0));
    process.on("exit", () => clearTimeout(lifetime));
    function out(value) {
      const data = Buffer.from(value);
      let offset = 0;
      while (offset < data.length) {
        try { offset += fs.writeSync(1, data, offset); }
        catch (error) { if (error.code !== "EAGAIN") process.exit(0); }
      }
    }
    const reply = (id, result) => out(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    const text = value => ({ content: [{ type: "text", text: value }] });
    const names = ["ok", "big", "flood", "close_stdout", "exit"];
    readline.createInterface({ input: process.stdin }).on("line", line => {
      const { id, method, params } = JSON.parse(line);
      if (id === undefined) return;
      if (method === "initialize") return reply(id, { protocolVersion: "2024-11-05", capabilities: { tools: {} }, serverInfo: { name: "mcpfix-reader", version: "1" } });
      if (method === "tools/list") return reply(id, { tools: names.map(name => ({ name, description: name, inputSchema: { type: "object", properties: {} } })) });
      if (method !== "tools/call") return reply(id, {});
      if (params.name === "big") return reply(id, text("x".repeat(3 * 1024 * 1024)));
      if (params.name === "flood") return out("x".repeat(1024 * 1024));
      if (params.name === "close_stdout") return fs.closeSync(1);
      if (params.name === "exit") return process.exit(3);
      reply(id, text("ok"));
    });
    """#

@Suite("MCP fix: stdio reader against a live fixture", .serialized)
struct MCPFixStdioReaderTests {
    private static var node: String? {
        ([ProcessInfo.processInfo.environment["NODE_BINARY"]].compactMap { $0 } + ["/opt/homebrew/bin/node", "/usr/local/bin/node"])
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func connection(mode: String = "", maxLineBytes: Int = MCPLineBuffer.defaultMaximumLineBytes) throws -> (MCPConnection, URL) {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("orb-mcpfix-reader-\(UUID().uuidString).mjs")
        try mcpFixReaderFixture.write(to: script, atomically: true, encoding: .utf8)
        let config = MCPServerConfig(name: "mcpfix-reader", command: try #require(Self.node), args: [script.path, mode])
        let connection = MCPConnection(
            config: config, secretStore: InMemoryCredentialStore(), requestTimeout: .seconds(30), maxLineBytes: maxLineBytes)
        return (connection, script)
    }

    private func failure(of connection: MCPConnection, tool: String) async -> String? {
        do {
            _ = try await connection.callTool(name: tool, arguments: .object([:]))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func waitUntil(_ predicate: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test("a 3 MB reply arriving in pipe-sized chunks is delivered intact", .enabled(if: Self.node != nil, "requires Node"))
    func largeReply() async throws {
        let (connection, script) = try connection()
        defer { try? FileManager.default.removeItem(at: script) }
        try await connection.connect()
        let result = try await connection.callTool(name: "big", arguments: .object([:]))
        #expect(result.content.utf8.count == 3 * 1024 * 1024)
        #expect(try await connection.callTool(name: "ok", arguments: .object([:])).content == "ok")
        await connection.shutdown()
    }

    @Test("a newline-free flood over the cap closes the transport and fails the pending request", .enabled(if: Self.node != nil, "requires Node"))
    func floodClosesTransport() async throws {
        let (connection, script) = try connection(maxLineBytes: 256 * 1024)
        defer { try? FileManager.default.removeItem(at: script) }
        try await connection.connect()
        let start = ContinuousClock.now
        let message = await failure(of: connection, tool: "flood")
        #expect(message?.contains("a server response exceeded 262144 bytes") == true)
        #expect(ContinuousClock.now - start < .seconds(15), "failed by the cap, not by the 30 s request timeout")
        #expect(await connection.isRunning == false)
        #expect(await connection.lastError?.contains("exceeded 262144 bytes") == true)
        #expect(await failure(of: connection, tool: "ok") != nil)
        await connection.shutdown()
    }

    @Test("a server that closes stdout but stays alive loses its transport instead of timing out", .enabled(if: Self.node != nil, "requires Node"))
    func stdoutEOFWhileRunning() async throws {
        let (connection, script) = try connection()
        defer { try? FileManager.default.removeItem(at: script) }
        try await connection.connect()
        let start = ContinuousClock.now
        let message = await failure(of: connection, tool: "close_stdout")
        #expect(message?.contains("server closed its output stream") == true)
        #expect(ContinuousClock.now - start < .seconds(15), "failed by the EOF, not by the 30 s request timeout")
        #expect(await connection.isRunning == false)
        #expect(await connection.lastError?.contains("closed its output stream") == true)
        await connection.shutdown()
    }

    @Test("a server that exits is still reported by its exit code, not as a closed stream", .enabled(if: Self.node != nil, "requires Node"))
    func normalExitUnchanged() async throws {
        let (connection, script) = try connection()
        defer { try? FileManager.default.removeItem(at: script) }
        try await connection.connect()
        let message = await failure(of: connection, tool: "exit")
        #expect(message?.contains("server exited unexpectedly (exit code 3)") == true)
        #expect(await connection.lastError?.contains("exited unexpectedly (exit code 3)") == true)
        await connection.shutdown()
    }

    @Test("the stderr drain uninstalls itself at EOF while the server keeps working", .enabled(if: Self.node != nil, "requires Node"))
    func stderrEOFStopsWatching() async throws {
        let (open, openScript) = try connection()
        defer { try? FileManager.default.removeItem(at: openScript) }
        try await open.connect()
        #expect(await open.isWatchingStderr, "an open stderr stays drained")
        await open.shutdown()

        let (closed, closedScript) = try connection(mode: "no-stderr")
        defer { try? FileManager.default.removeItem(at: closedScript) }
        try await closed.connect()
        #expect(await waitUntil { await closed.isWatchingStderr == false })
        #expect(await closed.isRunning)
        #expect(try await closed.callTool(name: "ok", arguments: .object([:])).content == "ok")
        await closed.shutdown()
    }
}
