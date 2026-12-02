import Darwin
import Foundation
import Testing

@testable import ORB
@testable import ORBCore

// Track K (wave 5): remote MCP servers over Streamable HTTP. Every network
// test talks to an in-process loopback server on 127.0.0.1 — no internet.

/// A loopback listening socket whose accept thread is the ONLY code that ever
/// closes it. Closing a listener while another thread may still call
/// `accept()` on its fd number lets a stale thread steal connections from a
/// later test's server that reused the number, so `stop()` only flags the
/// listener and wakes the thread with a self-connect.
// @unchecked: mutable state is guarded by an NSLock (test-only socket server).
private final class W5LoopbackListener: @unchecked Sendable {
    let port: UInt16
    private let lock = NSLock()
    private var stopped = false

    init(backlog: Int32, onClient: @escaping @Sendable (Int32) -> Void) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, backlog) == 0 else {
            close(fd)
            throw NSError(domain: "W5LoopbackListener", code: 1)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: actual.sin_port)
        Thread.detachNewThread { [self] in
            defer { close(fd) }
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if isStopped {
                    if client >= 0 { close(client) }
                    return
                }
                guard client >= 0 else {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                var noSignal: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
                onClient(client)
            }
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        guard !already else { return }
        // Wake the blocked accept(); the accept thread then closes the socket.
        let waker = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(waker, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        close(waker)
    }
}

/// A scripted Streamable-HTTP MCP server on a loopback socket. One request per
/// connection (`Connection: close`), one thread per connection, so a held
/// `tools/call` never blocks other requests.
// @unchecked: mutable state is guarded by an NSLock (test-only socket server).
private final class W5HTTPMCPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: [String: JSONValue]?

        var rpcMethod: String? { body?["method"]?.stringValue }
    }

    var port: UInt16 { listener.port }
    var endpoint: String { "http://127.0.0.1:\(port)/mcp" }

    private var listener: W5LoopbackListener!
    private let lock = NSLock()
    private var requests: [Request] = []
    private var heldClients: [Int32] = []
    private var sessionCounter = 0
    private var liveSession: String?
    private let token: String?
    private let protocolVersion: String

    init(token: String? = nil, protocolVersion: String = "2025-11-25") throws {
        self.token = token
        self.protocolVersion = protocolVersion
        listener = try W5LoopbackListener(backlog: 32) { [weak self] client in
            guard let self else { close(client); return }
            Thread.detachNewThread { self.serve(client) }
        }
    }

    func stop() {
        listener.stop()
        lock.lock()
        let held = heldClients
        heldClients.removeAll()
        lock.unlock()
        held.forEach { close($0) }
    }

    /// The server forgets its session; later requests get HTTP 404.
    func expireSession() {
        lock.lock()
        liveSession = nil
        lock.unlock()
    }

    var recorded: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func requests(rpc method: String) -> [Request] { recorded.filter { $0.rpcMethod == method } }

    /// Waits (bounded) until a recorded request satisfies `predicate`.
    func waitFor(_ timeout: Duration = .seconds(30), _ predicate: @escaping (Request) -> Bool) async -> Request? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let match = recorded.first(where: predicate) { return match }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    // MARK: Socket plumbing

    private func readRequest(_ client: Int32) -> Request? {
        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: 16_384)
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            let count = Darwin.recv(client, &scratch, scratch.count, 0)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: scratch[0..<count])
        }
        guard let headerEnd = buffer.range(of: separator) else { return nil }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(buffer[headerEnd.upperBound...])
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            let count = Darwin.recv(client, &scratch, scratch.count, 0)
            guard count > 0 else { return nil }
            body.append(contentsOf: scratch[0..<count])
        }
        return Request(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headers: headers,
            body: JSONValue.parse(String(decoding: body, as: UTF8.self))?.objectValue
        )
    }

    private func write(_ client: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes[offset...].withUnsafeBufferPointer { Darwin.send(client, $0.baseAddress, $0.count, 0) }
            guard sent > 0 else { return }
            offset += sent
        }
    }

    private func respond(_ client: Int32, status: String, headers: [String: String] = [:], body: String = "") {
        var text = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        write(client, text + "\r\n" + body)
        close(client)
    }

    private func respondJSON(_ client: Int32, _ message: JSONValue, headers: [String: String] = [:]) {
        var all = headers
        all["Content-Type"] = "application/json"
        respond(client, status: "200 OK", headers: all, body: message.jsonText)
    }

    /// SSE with CRLF line endings, a comment line and multi-line data, so the
    /// client's parser is exercised on real wire bytes.
    private func respondSSE(_ client: Int32, _ messages: [JSONValue], close shouldClose: Bool = true) {
        write(client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n")
        write(client, ": keepalive\r\n\r\n")
        for message in messages {
            // Split the JSON over two data lines after its opening brace;
            // joined with "\n" (JSON whitespace) it is the same value.
            let text = message.jsonText
            write(client, "event: message\r\nid: \(UUID().uuidString)\r\ndata: {\r\ndata:\(text.dropFirst())\r\n\r\n")
            Thread.sleep(forTimeInterval: 0.01)
        }
        if shouldClose { close(client) }
    }

    private func result(_ id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    private func text(_ string: String, isError: Bool = false) -> JSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(string)])]),
            "isError": .bool(isError),
        ])
    }

    // MARK: MCP behaviour

    private func serve(_ client: Int32) {
        guard let request = readRequest(client) else {
            close(client)
            return
        }
        lock.lock()
        requests.append(request)
        let session = liveSession
        lock.unlock()

        guard request.path == "/mcp" else {
            respond(client, status: "404 Not Found")
            return
        }
        if request.method == "DELETE" {
            lock.lock()
            if request.headers["mcp-session-id"] == liveSession { liveSession = nil }
            lock.unlock()
            respond(client, status: "200 OK")
            return
        }
        if let token, request.headers["authorization"] != "Bearer \(token)" {
            respond(client, status: "401 Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            return
        }
        guard let body = request.body else {
            respond(client, status: "400 Bad Request")
            return
        }
        let method = body["method"]?.stringValue
        if method == "initialize" {
            guard request.headers["accept"]?.contains("application/json") == true,
                request.headers["accept"]?.contains("text/event-stream") == true
            else {
                respond(client, status: "406 Not Acceptable")
                return
            }
            lock.lock()
            sessionCounter += 1
            let fresh = "session-\(sessionCounter)"
            liveSession = fresh
            lock.unlock()
            respondJSON(
                client,
                result(
                    body["id"] ?? .null,
                    .object([
                        "protocolVersion": .string(protocolVersion),
                        "capabilities": .object(["tools": .object([:]), "resources": .object([:]), "prompts": .object([:])]),
                        "serverInfo": .object(["name": .string("loopback-http")]),
                    ])), headers: ["Mcp-Session-Id": fresh])
            return
        }
        // Everything after initialize needs the live session and version.
        guard let current = session, request.headers["mcp-session-id"] == current else {
            respond(client, status: "404 Not Found")
            return
        }
        guard request.headers["mcp-protocol-version"] == protocolVersion else {
            respond(client, status: "400 Bad Request", body: "missing MCP-Protocol-Version")
            return
        }
        guard let method else {
            // A reply to one of our server requests (the ping).
            respond(client, status: "202 Accepted")
            return
        }
        let id = body["id"] ?? .null
        let params = body["params"]?.objectValue ?? [:]
        switch method {
        case "notifications/initialized", "notifications/cancelled":
            respond(client, status: "202 Accepted")
            if method == "notifications/cancelled" {
                lock.lock()
                let held = heldClients
                heldClients.removeAll()
                lock.unlock()
                held.forEach { close($0) }
            }
        case "tools/list" where params["cursor"] == nil:
            // Page 1 over SSE, preceded by a server ping that must be answered.
            respondSSE(
                client,
                [
                    .object(["jsonrpc": .string("2.0"), "id": .string("server-ping-1"), "method": .string("ping")]),
                    result(
                        id,
                        .object([
                            "tools": .array([
                                Self.tool("echo"), Self.tool("fail"), Self.tool("boom"),
                            ]),
                            "nextCursor": .string("page-2"),
                        ])),
                ])
        case "tools/list":
            respondJSON(
                client,
                result(
                    id,
                    .object([
                        "tools": .array([
                            Self.tool("slow"),
                            Self.tool("a_remote_tool_name_well_beyond_thirty_bytes"),
                        ])
                    ])))
        case "resources/list":
            respondJSON(
                client,
                result(
                    id,
                    .object([
                        "resources": .array([
                            .object([
                                "uri": .string("memo://greeting"), "name": .string("Greeting"),
                            ])
                        ])
                    ])))
        case "resources/read":
            respondJSON(
                client,
                result(
                    id,
                    .object([
                        "contents": .array([
                            .object([
                                "uri": params["uri"] ?? .null, "text": .string("hello from a remote resource"),
                            ])
                        ])
                    ])))
        case "prompts/list":
            respondJSON(
                client,
                result(
                    id,
                    .object([
                        "prompts": .array([
                            .object([
                                "name": .string("greet"), "arguments": .array([.object(["name": .string("who"), "required": .bool(true)])]),
                            ])
                        ])
                    ])))
        case "prompts/get":
            let who = params["arguments"]?.objectValue?["who"]?.stringValue ?? "?"
            respondJSON(
                client,
                result(
                    id,
                    .object([
                        "messages": .array([
                            .object([
                                "role": .string("user"), "content": .object(["type": .string("text"), "text": .string("Say hi to \(who)")]),
                            ])
                        ])
                    ])))
        case "tools/call":
            let name = params["name"]?.stringValue ?? ""
            let arguments = params["arguments"]?.objectValue ?? [:]
            switch name {
            case "echo":
                respondSSE(
                    client,
                    [
                        .object(["jsonrpc": .string("2.0"), "method": .string("notifications/tools/list_changed")]),
                        result(id, text("echo: \(arguments["text"]?.stringValue ?? "")")),
                    ])
            case "a_remote_tool_name_well_beyond_thirty_bytes":
                respondJSON(client, result(id, text("long name reached")))
            case "fail":
                respondJSON(
                    client,
                    .object([
                        "jsonrpc": .string("2.0"), "id": id,
                        "error": .object(["code": .number(-32602), "message": .string("bad arguments")]),
                    ]))
            case "boom":
                respondSSE(client, [result(id, text("it broke", isError: true))])
            case "slow":
                // Open the stream, then hold it until cancelled.
                write(client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
                lock.lock()
                heldClients.append(client)
                lock.unlock()
            default:
                respondJSON(
                    client,
                    .object([
                        "jsonrpc": .string("2.0"), "id": id,
                        "error": .object(["code": .number(-32601), "message": .string("no tool \(name)")]),
                    ]))
            }
        default:
            respondJSON(
                client,
                .object([
                    "jsonrpc": .string("2.0"), "id": id,
                    "error": .object(["code": .number(-32601), "message": .string("Method not found")]),
                ]))
        }
    }

    private static func tool(_ name: String) -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string("Loopback \(name)"),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(["text": .object(["type": .string("string")])]),
            ]),
        ])
    }
}

/// A one-shot HTTP responder: answers every request with the same canned
/// response and records the paths it was asked for.
// @unchecked: mutable state is guarded by an NSLock (test-only socket server).
private final class W5HTTPCannedServer: @unchecked Sendable {
    var port: UInt16 { listener.port }
    private var listener: W5LoopbackListener!
    private let lock = NSLock()
    private var paths: [String] = []

    var requestedPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    init(response: String) throws {
        listener = try W5LoopbackListener(backlog: 8) { [weak self] client in
            guard let self else { close(client); return }
            var scratch = [UInt8](repeating: 0, count: 16_384)
            let count = Darwin.recv(client, &scratch, scratch.count, 0)
            if count > 0 {
                let head = String(decoding: scratch[0..<count], as: UTF8.self)
                let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                lock.lock()
                paths.append(path)
                lock.unlock()
            }
            _ = response.withCString { Darwin.send(client, $0, strlen($0), 0) }
            close(client)
        }
    }

    func stop() { listener.stop() }
}

@Suite("W5 MCP HTTP — remote servers through the registry", .serialized)
struct W5MCPHTTPRegistryTests {
    private static func remoteConfig(_ server: W5HTTPMCPServer, name: String = "remote", tokenReference: String? = "w5-bearer") -> MCPServerConfig {
        MCPServerConfig(name: name, command: "", url: server.endpoint, bearerTokenReference: tokenReference)
    }

    private static func registry(
        _ config: MCPServerConfig,
        store: InMemoryCredentialStore,
        requestTimeout: Duration = .seconds(30)
    ) -> MCPRegistry {
        MCPRegistry(
            configProvider: { [config] },
            connectionFactory: { config in
                MCPHTTPConnection(config: config, secretStore: store, requestTimeout: requestTimeout, initializeTimeout: .seconds(10))
            })
    }

    @Test("initialize → tools/list → tools/call, with session, version and bearer headers", .timeLimit(.minutes(1)))
    func endToEnd() async throws {
        let server = try W5HTTPMCPServer(token: "secret-token")
        defer { server.stop() }
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("secret-token", forReference: "w5-bearer")
        let registry = Self.registry(Self.remoteConfig(server), store: store)

        let names = await registry.toolDefinitions().map(\.function.name)
        #expect(names.contains("mcp__remote__echo"))
        #expect(names.contains("mcp__remote__read_resource"))
        #expect(names.contains("mcp__remote__get_prompt"))
        // Both pages of tools/list were followed.
        #expect(names.contains("mcp__remote__slow"))
        // Tool-name compaction applies to remote tools exactly as to stdio.
        let longName = MCPToolNaming.qualify(server: "remote", tool: "a_remote_tool_name_well_beyond_thirty_bytes")
        #expect(longName.contains("z-h"))
        #expect(longName.utf8.count <= 64)
        #expect(names.contains(longName))

        let echo = await registry.call(qualifiedName: "mcp__remote__echo", argumentsJSON: #"{"text":"over http"}"#)
        #expect(echo == NativeAgentToolResult(content: "echo: over http", isError: false))
        let long = await registry.call(qualifiedName: longName, argumentsJSON: "{}")
        #expect(long == NativeAgentToolResult(content: "long name reached", isError: false))

        let initialize = try #require(server.requests(rpc: "initialize").first)
        #expect(initialize.headers["authorization"] == "Bearer secret-token")
        #expect(initialize.headers["mcp-session-id"] == nil)
        #expect(initialize.body?["params"]?.objectValue?["protocolVersion"]?.stringValue == "2025-11-25")
        let call = try #require(server.requests(rpc: "tools/call").first)
        #expect(call.headers["mcp-session-id"] == "session-1")
        #expect(call.headers["mcp-protocol-version"] == "2025-11-25")
        #expect(call.headers["authorization"] == "Bearer secret-token")
        #expect(call.headers["content-type"] == "application/json")
        #expect(server.requests(rpc: "notifications/initialized").count == 1)

        // The server's ping inside the tools/list stream got an empty result.
        let pong = await server.waitFor { $0.body?["id"]?.stringValue == "server-ping-1" }
        #expect(pong?.body?["result"] == .object([:]))

        let statuses = await registry.rowStatuses()
        #expect(statuses.values.first?.connected == true)
        #expect(statuses.values.first?.toolCount == 5)
        await registry.shutdownAll()
    }

    @Test("resource and prompt bridges route to the remote server", .timeLimit(.minutes(1)))
    func bridges() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let registry = Self.registry(Self.remoteConfig(server, tokenReference: nil), store: InMemoryCredentialStore())
        let read = await registry.call(qualifiedName: "mcp__remote__read_resource", argumentsJSON: #"{"uri":"memo://greeting"}"#)
        #expect(read == NativeAgentToolResult(content: "hello from a remote resource", isError: false))
        let prompt = await registry.call(qualifiedName: "mcp__remote__get_prompt", argumentsJSON: #"{"name":"greet","arguments":{"who":"Zach"}}"#)
        #expect(prompt == NativeAgentToolResult(content: "Say hi to Zach", isError: false))
        // No bearer configured: no Authorization header is invented.
        #expect(server.recorded.allSatisfy { $0.headers["authorization"] == nil })
        await registry.shutdownAll()
    }

    @Test("JSON-RPC errors and isError results map like stdio", .timeLimit(.minutes(1)))
    func errorMapping() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let registry = Self.registry(Self.remoteConfig(server, tokenReference: nil), store: InMemoryCredentialStore())
        let failed = await registry.call(qualifiedName: "mcp__remote__fail", argumentsJSON: "{}")
        #expect(failed == NativeAgentToolResult(content: "MCP call failed: MCP server error -32602: bad arguments", isError: true))
        let broke = await registry.call(qualifiedName: "mcp__remote__boom", argumentsJSON: "{}")
        #expect(broke == NativeAgentToolResult(content: "it broke", isError: true))
        let unknown = await registry.call(qualifiedName: "mcp__remote__missing", argumentsJSON: "{}")
        #expect(unknown.isError)
        await registry.shutdownAll()
    }

    @Test("a rejected bearer token surfaces as the row's error", .timeLimit(.minutes(1)))
    func unauthorized() async throws {
        let server = try W5HTTPMCPServer(token: "right")
        defer { server.stop() }
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("wrong", forReference: "w5-bearer")
        let registry = Self.registry(Self.remoteConfig(server), store: store)
        await registry.startEnabledServers()
        let row = try #require(await registry.rowStatuses().values.first)
        #expect(row.connected == false)
        #expect(row.error?.contains("HTTP 401") == true)
        #expect(await registry.toolDefinitions().isEmpty)
    }

    @Test("a missing Keychain token fails closed without contacting the server", .timeLimit(.minutes(1)))
    func missingToken() async throws {
        let server = try W5HTTPMCPServer(token: "right")
        defer { server.stop() }
        let registry = Self.registry(Self.remoteConfig(server), store: InMemoryCredentialStore())
        await registry.startEnabledServers()
        let row = try #require(await registry.rowStatuses().values.first)
        #expect(row.error?.contains("bearer token") == true)
        #expect(server.recorded.isEmpty)
    }

    @Test("caller cancellation ends the call promptly and notifies the server", .timeLimit(.minutes(1)))
    func cancellation() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let registry = Self.registry(Self.remoteConfig(server, tokenReference: nil), store: InMemoryCredentialStore())
        await registry.startEnabledServers()
        let row = try #require(await registry.rowStatuses().values.first)
        try #require(row.connected, "row error: \(String(describing: row.error))")
        let call = Task { await registry.call(qualifiedName: "mcp__remote__slow", argumentsJSON: "{}") }
        let held = try #require(await server.waitFor { $0.body?["params"]?.objectValue?["name"]?.stringValue == "slow" })
        let started = ContinuousClock.now
        call.cancel()
        let result = await call.value
        #expect(result.isError)
        #expect(ContinuousClock.now - started < .seconds(5))
        let cancelled = await server.waitFor { $0.rpcMethod == "notifications/cancelled" }
        #expect(cancelled?.body?["params"]?.objectValue?["requestId"] == held.body?["id"])
        #expect(cancelled?.body?["params"]?.objectValue?["reason"]?.stringValue == "Cancelled by client")
        // The session survives a cancelled call.
        let echo = await registry.call(qualifiedName: "mcp__remote__echo", argumentsJSON: #"{"text":"still here"}"#)
        #expect(echo.content == "echo: still here")
        await registry.shutdownAll()
    }

    @Test("a request deadline times out and tells the server why", .timeLimit(.minutes(1)))
    func timeout() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let registry = Self.registry(Self.remoteConfig(server, tokenReference: nil), store: InMemoryCredentialStore(), requestTimeout: .milliseconds(800))
        await registry.startEnabledServers()
        let result = await registry.call(qualifiedName: "mcp__remote__slow", argumentsJSON: "{}")
        #expect(result == NativeAgentToolResult(content: "MCP call failed: MCP request timed out: tools/call", isError: true))
        let cancelled = await server.waitFor { $0.rpcMethod == "notifications/cancelled" }
        #expect(cancelled?.body?["params"]?.objectValue?["reason"]?.stringValue == "Request timed out")
        await registry.shutdownAll()
    }

    @Test("shutdown ends the session with DELETE; an expired session disconnects", .timeLimit(.minutes(1)))
    func sessionLifecycle() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let registry = Self.registry(Self.remoteConfig(server, tokenReference: nil), store: InMemoryCredentialStore())
        await registry.startEnabledServers()
        await registry.shutdownAll()
        let goodbye = await server.waitFor { $0.method == "DELETE" }
        #expect(goodbye?.headers["mcp-session-id"] == "session-1")

        await registry.startEnabledServers()
        #expect(await registry.rowStatuses().values.first?.connected == true)
        server.expireSession()
        let result = await registry.call(qualifiedName: "mcp__remote__echo", argumentsJSON: "{}")
        #expect(result.isError)
        #expect(result.content.contains("ended the MCP session"))
        let row = try #require(await registry.rowStatuses().values.first)
        #expect(row.connected == false)
        #expect(row.error?.contains("ended the MCP session") == true)
        // Reconnecting opens a fresh session.
        await registry.shutdownAll()
        await registry.startEnabledServers()
        #expect(await registry.rowStatuses().values.first?.connected == true)
        await registry.shutdownAll()
    }

    @Test("Test (probe) connects a remote config and never keeps the session", .timeLimit(.minutes(1)))
    func probe() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let registry = MCPRegistry(configProvider: { [] })
        let report = try await registry.probe(Self.remoteConfig(server, tokenReference: nil)).get()
        #expect(report.serverInfo == "loopback-http")
        #expect(report.summary == "5 tool(s), 1 resource(s), 1 prompt(s)")
        #expect(await server.waitFor { $0.method == "DELETE" } != nil)
    }
}

@Suite("W5 MCP HTTP — connection details")
struct W5MCPHTTPConnectionTests {
    @Test("list_changed on a response stream re-lists tools", .timeLimit(.minutes(1)))
    func listChanged() async throws {
        let server = try W5HTTPMCPServer()
        defer { server.stop() }
        let connection = MCPHTTPConnection(
            config: MCPServerConfig(name: "remote", command: "", url: server.endpoint),
            secretStore: InMemoryCredentialStore()
        )
        try await connection.connect()
        #expect(await connection.isRunning)
        _ = try await connection.callTool(name: "echo", arguments: .object([:]))
        let deadline = ContinuousClock.now + .seconds(30)
        while await connection.listRefreshCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await connection.listRefreshCount == 1)
        await connection.shutdown()
        #expect(await connection.isRunning == false)
        #expect(await connection.tools.isEmpty)
    }

    @Test("an unsupported negotiated protocol version fails the handshake", .timeLimit(.minutes(1)))
    func unsupportedVersion() async throws {
        let server = try W5HTTPMCPServer(protocolVersion: "2024-11-05")
        defer { server.stop() }
        let connection = MCPHTTPConnection(
            config: MCPServerConfig(name: "remote", command: "", url: server.endpoint),
            secretStore: InMemoryCredentialStore()
        )
        await #expect(throws: MCPError.self) { try await connection.connect() }
        #expect(await connection.isRunning == false)
        let lastError = await connection.lastError
        #expect(lastError?.contains("2024-11-05") == true, "lastError: \(String(describing: lastError))")
    }

    @Test("redirects are reported, never followed with the bearer token", .timeLimit(.minutes(1)))
    func redirectRefused() async throws {
        let canned = try W5HTTPCannedServer(
            response: "HTTP/1.1 307 Temporary Redirect\r\nLocation: /elsewhere\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { canned.stop() }
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("token", forReference: "ref")
        let connection = MCPHTTPConnection(
            config: MCPServerConfig(name: "remote", command: "", url: "http://127.0.0.1:\(canned.port)/mcp", bearerTokenReference: "ref"),
            secretStore: store
        )
        do {
            try await connection.connect()
            Issue.record("a redirect must not connect")
        } catch {
            #expect(error.localizedDescription.contains("redirected to /elsewhere"))
        }
        #expect(canned.requestedPaths == ["/mcp"])
    }

    @Test("a server that is down fails startup with a transport error", .timeLimit(.minutes(1)))
    func serverDown() async throws {
        let canned = try W5HTTPCannedServer(response: "")
        let port = canned.port
        canned.stop()
        let connection = MCPHTTPConnection(
            config: MCPServerConfig(name: "remote", command: "", url: "http://127.0.0.1:\(port)/mcp"),
            secretStore: InMemoryCredentialStore()
        )
        await #expect(throws: (any Error).self) { try await connection.connect() }
        #expect(await connection.lastError != nil)
    }

    @Test("endpoint rules: http(s) only, plain http only on this Mac, no embedded credentials")
    func endpointValidation() throws {
        #expect(try MCPHTTPConnection.validatedEndpoint("https://mcp.example.com/mcp").host == "mcp.example.com")
        #expect(try MCPHTTPConnection.validatedEndpoint("  http://localhost:8080/mcp ").port == 8080)
        #expect(try MCPHTTPConnection.validatedEndpoint("http://127.0.0.1:9/mcp").port == 9)
        for bad in ["", "   ", "ftp://example.com/mcp", "http://example.com/mcp", "https://user:pw@example.com/mcp", "not a url"] {
            #expect(throws: MCPError.self, "\(bad)") { try MCPHTTPConnection.validatedEndpoint(bad) }
        }
    }

    @Test("SSE parser: CRLF/CR/LF, comments, multi-line data, chunk splits, size cap")
    func sseParser() throws {
        var parser = MCPSSEParser(limit: 64)
        let wire = ": hi\r\nevent: message\r\ndata: {\"a\":\r\ndata: 1}\r\n\r\ndata: two\rdata: lines\r\rdata:x\n\n"
        var events: [String] = []
        for byte in Data(wire.utf8) {
            events += try parser.consume(Data([byte])).map { String(decoding: $0, as: UTF8.self) }
        }
        #expect(events == ["{\"a\":\n1}", "two\nlines", "x"])

        var tail = MCPSSEParser(limit: 64)
        #expect(try tail.consume(Data("data: last".utf8)).isEmpty)
        #expect(tail.finish().map { String(decoding: $0, as: UTF8.self) } == ["last"])

        var capped = MCPSSEParser(limit: 8)
        #expect(throws: MCPError.self) { try capped.consume(Data("data: 0123456789\n\n".utf8)) }
    }
}

@Suite("W5 MCP HTTP — config and settings helpers")
struct W5MCPHTTPConfigTests {
    @Test("stdio configs decode and re-encode exactly as before")
    func stdioCompatibility() throws {
        let legacy = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"files","command":"npx","args":["-y"],"env":{},"isEnabled":true}"#
        let config = try JSONDecoder().decode(MCPServerConfig.self, from: Data(legacy.utf8))
        #expect(config.url == nil)
        #expect(config.bearerTokenReference == nil)
        #expect(!config.isRemote)
        let encoded = try #require(JSONValue.parse(String(decoding: try JSONEncoder().encode(config), as: UTF8.self))?.objectValue)
        #expect(Set(encoded.keys) == ["id", "name", "command", "args", "env", "isEnabled"])
    }

    @Test("remote configs round-trip their URL and token reference only")
    func remoteRoundTrip() throws {
        let config = MCPServerConfig(name: "remote", command: "", url: "https://mcp.example.com/mcp", bearerTokenReference: "ref")
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(MCPServerConfig.self, from: data) == config)
        let object = try #require(JSONValue.parse(String(decoding: data, as: UTF8.self))?.objectValue)
        #expect(object["url"]?.stringValue == "https://mcp.example.com/mcp")
        #expect(object["bearerTokenRef"]?.stringValue == "ref")
        #expect(config.isRemote)
        #expect(
            MCPRowEdit.classify(
                old: config,
                new: {
                    var c = config; c.url = "https://other/mcp"; return c
                }()) == .launchInputsChanged)
    }

    @Test("bearer token goes to the store; config keeps a reference; removal deletes it")
    func bearerTokenLifecycle() throws {
        let store = InMemoryCredentialStore()
        let config = MCPServerConfig(name: "remote", command: "", url: "https://mcp.example.com/mcp")
        #expect(MCPRegistry.settingBearerToken("   ", in: config, store: store).error != nil)
        let (saved, error) = MCPRegistry.settingBearerToken(" tok-123 ", in: config, store: store)
        #expect(error == nil)
        let reference = try #require(saved.bearerTokenReference)
        #expect(reference == MCPServerConfig.bearerTokenReference(configID: config.id))
        #expect(store.secret(forReference: reference) == "tok-123")
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("tok-123"))
        // Never equal to an env-variable reference of the same config.
        #expect(reference != MCPServerConfig.secretReference(configID: config.id, variable: "Authorization"))

        #expect(MCPServerRemoval.confirmationMessage(for: saved).contains("Its 1 Keychain value will be deleted."))
        #expect(MCPRegistry.deleteSecrets(of: saved, store: store).isEmpty)
        #expect(store.secret(forReference: reference) == nil)

        let (again, _) = MCPRegistry.settingBearerToken("tok-456", in: saved, store: store)
        let removed = MCPRegistry.removingBearerToken(from: again, store: store)
        #expect(removed.bearerTokenReference == nil)
        #expect(store.allSecrets.isEmpty)
    }

    @Test("the production factory picks the transport from the config")
    func factory() {
        let store = InMemoryCredentialStore()
        #expect(MCPServerConnections.make(MCPServerConfig(name: "a", command: "npx"), secretStore: store) is MCPConnection)
        #expect(MCPServerConnections.make(MCPServerConfig(name: "b", command: "", url: "https://x/mcp"), secretStore: store) is MCPHTTPConnection)
    }
}
