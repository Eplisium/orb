import Foundation

/// A remote MCP server over the Streamable HTTP transport (MCP 2025-03-26 and
/// later). Every client message is an HTTP POST to the one endpoint; the
/// server answers a request with either a JSON body or an SSE stream that
/// carries the response, possibly after server requests and notifications.
///
/// The session is opened by `initialize`; its `Mcp-Session-Id` and the
/// negotiated `MCP-Protocol-Version` go on every later request, and `shutdown`
/// ends it with a best-effort DELETE. Deadlines and cancellation match the
/// stdio connection: an absolute per-request deadline, and a cancelled or
/// timed-out call sends `notifications/cancelled` (never for `initialize`).
///
/// Not implemented (both optional in the spec): the standalone GET stream for
/// unsolicited server messages, and resuming a broken stream (`Last-Event-ID`).
/// A `list_changed` notification that arrives on a response stream is honoured.
actor MCPHTTPConnection: MCPServerConnection {
    static let protocolVersion = "2025-11-25"
    /// Versions whose Streamable HTTP transport this client speaks.
    static let supportedProtocolVersions: Set<String> = ["2025-11-25", "2025-06-18", "2025-03-26"]

    private let config: MCPServerConfig
    private let secretStore: CredentialSecretStore
    private let launchCredentials: MCPLaunchCredentials
    private let requestTimeout: Duration
    private let initializeTimeout: Duration
    /// Largest single JSON-RPC message accepted (same as the stream event cap).
    private let maxMessageBytes: Int

    private var transport: MCPHTTPTransport?
    private var endpoint: URL?
    private var bearerToken: String?
    private var sessionID: String?
    private var negotiatedVersion: String?
    /// Bumped by every connect and close; a result from an older generation
    /// never describes (or tears down) the current session.
    private var generation = 0
    private var startingGeneration: Int?
    private var startupJoiners: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var isReady = false
    private var nextID = 1

    private(set) var tools: [MCPToolDescriptor] = []
    private(set) var resources: [MCPResourceDescriptor] = []
    private(set) var prompts: [MCPPromptDescriptor] = []
    private(set) var supportsResources = false
    private(set) var supportsPrompts = false
    private(set) var serverInfo: String?
    private(set) var lastError: String?
    /// Completed list refreshes triggered by notifications (tests).
    private(set) var listRefreshCount = 0

    init(
        config: MCPServerConfig,
        secretStore: CredentialSecretStore = KeychainCredentialStore(),
        requestTimeout: Duration = .seconds(120),
        initializeTimeout: Duration = .seconds(30),
        maxMessageBytes: Int = 32 * 1024 * 1024
    ) {
        self.config = config
        self.secretStore = secretStore
        self.launchCredentials = MCPLaunchCredentials(store: secretStore)
        self.requestTimeout = requestTimeout
        self.initializeTimeout = min(initializeTimeout, requestTimeout)
        self.maxMessageBytes = maxMessageBytes
    }

    var name: String { config.name }
    var isRunning: Bool { isReady }
    nonisolated var hasCurrentLaunchCredentials: Bool { launchCredentials.isCurrent }

    // MARK: Lifecycle

    func connect() async throws {
        try Task.checkCancellation()
        if startingGeneration != nil {
            try await joinStartup()
            return
        }
        if isReady { return }
        closeSession(with: MCPError.notConnected, sendDelete: true)
        generation += 1
        let gen = generation
        startingGeneration = gen
        transport = MCPHTTPTransport()
        lastError = nil
        let startedAt = ContinuousClock.now
        do {
            try await handshake(gen)
            try check(gen)
            isReady = true
            finishStartup(gen, with: nil)
            // swift-format-ignore
            ORBLog.mcp.info("remote server connected name=\(self.config.name, privacy: .private) tools=\(self.tools.count, privacy: .public) after \(ORBLog.milliseconds(since: startedAt), privacy: .public) ms")
        } catch {
            let failure: Error = Task.isCancelled ? CancellationError() : error
            // Shutdown may already have closed this attempt; never close a
            // newer session or overwrite its status.
            if generation == gen {
                closeSession(with: failure, sendDelete: true)
                if !(failure is CancellationError) { lastError = failure.localizedDescription }
            }
            // swift-format-ignore
            ORBLog.mcp.error("remote server connect failed name=\(self.config.name, privacy: .private) error=\(ORBLog.kind(of: failure), privacy: .public) after \(ORBLog.milliseconds(since: startedAt), privacy: .public) ms")
            throw failure
        }
    }

    /// A second caller waits for the startup in flight. Its own cancellation
    /// releases only itself, never the owner's handshake.
    private func joinStartup() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || startingGeneration == nil {
                    continuation.resume(throwing: Task.isCancelled ? CancellationError() as Error : MCPError.notConnected)
                } else {
                    startupJoiners[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelJoiner(id) }
        }
    }

    private func cancelJoiner(_ id: UUID) {
        startupJoiners.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func finishStartup(_ gen: Int, with error: Error?) {
        guard startingGeneration == gen else { return }
        startingGeneration = nil
        let joiners = startupJoiners.values
        startupJoiners.removeAll()
        for joiner in joiners {
            if let error { joiner.resume(throwing: error) } else { joiner.resume() }
        }
    }

    private func handshake(_ gen: Int) async throws {
        endpoint = try Self.validatedEndpoint(config.url)
        bearerToken = nil
        launchCredentials.record([])
        if let reference = config.bearerTokenReference {
            let stored = launchCredentials.resolving([reference]) { secretStore.secret(forReference: reference) }
            guard let token = stored, !token.isEmpty else {
                throw MCPError.launchFailed(
                    "could not read the bearer token of \"\(config.name)\" from the Keychain. Enter it again in MCP settings."
                )
            }
            bearerToken = token
        }

        let result = try await send(
            method: "initialize",
            params: .object([
                "protocolVersion": .string(Self.protocolVersion),
                // Same advertisement as the stdio client.
                "capabilities": .object([
                    "tools": .object([:]),
                    "resources": .object([:]),
                    "prompts": .object([:]),
                ]),
                "clientInfo": .object([
                    "name": .string("ORB"),
                    "version": .string("1.0.0"),
                ]),
            ]),
            timeout: initializeTimeout,
            generation: gen
        )
        try check(gen)
        let object = result.objectValue ?? [:]
        guard let version = object["protocolVersion"]?.stringValue,
            Self.supportedProtocolVersions.contains(version)
        else {
            throw MCPError.protocolError(
                "the server requires MCP protocol version \(object["protocolVersion"]?.stringValue ?? "(none)"), which ORB does not support over HTTP"
            )
        }
        negotiatedVersion = version
        serverInfo = object["serverInfo"]?.objectValue?["name"]?.stringValue
        let capabilities = object["capabilities"]?.objectValue ?? [:]
        supportsResources = capabilities["resources"] != nil
        supportsPrompts = capabilities["prompts"] != nil

        try await post(notification: "notifications/initialized", params: .object([:]), generation: gen)
        try check(gen)
        let discoveredTools = try await listTools(generation: gen)
        try check(gen)
        tools = discoveredTools
        // Optional lists may fail without failing startup, but cancellation
        // or a replaced session never publishes success.
        if supportsResources {
            let discovered = (try? await listResources(generation: gen)) ?? []
            try check(gen)
            resources = discovered
        }
        if supportsPrompts {
            let discovered = (try? await listPrompts(generation: gen)) ?? []
            try check(gen)
            prompts = discovered
        }
    }

    private func check(_ gen: Int) throws {
        try Task.checkCancellation()
        guard generation == gen, transport != nil else { throw MCPError.notConnected }
    }

    func shutdown() {
        if transport != nil { ORBLog.mcp.info("remote server stop name=\(self.config.name, privacy: .private)") }
        closeSession(with: MCPError.notConnected, sendDelete: true)
    }

    /// Fails everything in flight and forgets the session. With `sendDelete`,
    /// the server is told the session is over (best effort, bounded).
    private func closeSession(with error: Error, sendDelete: Bool) {
        if let starting = startingGeneration { finishStartup(starting, with: error) }
        generation += 1
        isReady = false
        let old = transport
        let goodbye = sendDelete && sessionID != nil ? makeRequest(httpMethod: "DELETE", body: nil, timeout: .seconds(5)) : nil
        transport = nil
        sessionID = nil
        negotiatedVersion = nil
        bearerToken = nil
        tools = []
        resources = []
        prompts = []
        supportsResources = false
        supportsPrompts = false
        serverInfo = nil
        guard let old else { return }
        old.cancelAll(with: error)
        if let goodbye {
            Task {
                _ = try? await old.send(goodbye)
                old.close()
            }
        } else {
            old.close()
        }
    }

    // MARK: Requests

    private func listTools(generation gen: Int? = nil) async throws -> [MCPToolDescriptor] {
        let entries = try await MCPWire.listAllPages(key: "tools", maximumPages: MCPConnection.maximumListPages) { params in
            try await send(method: "tools/list", params: params, generation: gen)
        }
        guard let entries else { throw MCPError.protocolError("tools/list did not return a tools array") }
        return MCPWire.tools(entries, server: config.name)
    }

    private func listResources(generation gen: Int? = nil) async throws -> [MCPResourceDescriptor] {
        let entries = try await MCPWire.listAllPages(key: "resources", maximumPages: MCPConnection.maximumListPages) { params in
            try await send(method: "resources/list", params: params, generation: gen)
        }
        return MCPWire.resources(entries ?? [], server: config.name)
    }

    private func listPrompts(generation gen: Int? = nil) async throws -> [MCPPromptDescriptor] {
        let entries = try await MCPWire.listAllPages(key: "prompts", maximumPages: MCPConnection.maximumListPages) { params in
            try await send(method: "prompts/list", params: params, generation: gen)
        }
        return MCPWire.prompts(entries ?? [], server: config.name)
    }

    func readResource(uri: String) async throws -> String {
        MCPWire.resourceText(try await send(method: "resources/read", params: .object(["uri": .string(uri)])))
    }

    func getPrompt(name: String, arguments: [String: String]) async throws -> String {
        let mapped = arguments.mapValues { JSONValue.string($0) }
        let result = try await send(
            method: "prompts/get",
            params: .object(["name": .string(name), "arguments": .object(mapped)])
        )
        return MCPWire.promptText(result)
    }

    func callTool(name: String, arguments: JSONValue) async throws -> NativeAgentToolResult {
        let result = try await send(
            method: "tools/call",
            params: .object(["name": .string(name), "arguments": arguments])
        )
        return MCPConnection.flatten(result)
    }

    // MARK: JSON-RPC over HTTP

    /// One request → its response, within one absolute deadline. A cancelled
    /// or timed-out request is reported to the server with
    /// `notifications/cancelled`; closing the HTTP stream alone does not
    /// cancel anything under the Streamable HTTP rules.
    private func send(
        method: String,
        params: JSONValue,
        timeout: Duration? = nil,
        generation gen: Int? = nil
    ) async throws -> JSONValue {
        try Task.checkCancellation()
        let gen = gen ?? generation
        guard let transport, generation == gen, isReady || startingGeneration == gen else {
            throw MCPError.notConnected
        }
        let id = nextID
        nextID += 1
        let limit = timeout ?? requestTimeout
        let envelope = JSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .number(Double(id)),
            "method": .string(method),
            "params": params,
        ])
        guard let request = makeRequest(httpMethod: "POST", body: envelope, timeout: limit) else {
            throw MCPError.notConnected
        }
        let hadSession = sessionID != nil
        let maxBytes = maxMessageBytes
        do {
            let reply = try await Self.withDeadline(ContinuousClock.now + limit, method: method) {
                try await self.exchange(
                    request, method: method, expecting: id, transport: transport,
                    generation: gen, hadSession: hadSession, maxBytes: maxBytes
                )
            }
            try check(gen)
            if method == "initialize", let session = reply.sessionID {
                guard session.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
                    throw MCPError.protocolError("the server sent an invalid Mcp-Session-Id")
                }
                sessionID = session
            }
            guard let message = reply.message else {
                throw MCPError.protocolError("the server accepted \(method) without answering it")
            }
            return message
        } catch MCPHTTPFailure.sessionExpired {
            let error = MCPError.transport("the server ended the MCP session (HTTP 404). Reconnect the server to continue.")
            if generation == gen {
                closeSession(with: error, sendDelete: false)
                lastError = error.localizedDescription
            }
            throw error
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled
            var timedOut = false
            if case MCPError.timedOut = error { timedOut = true }
            if cancelled || timedOut {
                if timedOut {
                    ORBLog.mcp.error("remote request timed out method=\(method, privacy: .public) name=\(self.config.name, privacy: .private)")
                }
                // initialize MUST NOT be cancelled by notification (MCP spec).
                if method != "initialize", generation == gen {
                    let reason = cancelled ? "Cancelled by client" : "Request timed out"
                    Task { [weak self] in
                        try? await self?.post(
                            notification: "notifications/cancelled",
                            params: .object(["requestId": .number(Double(id)), "reason": .string(reason)]),
                            generation: gen
                        )
                    }
                }
                throw cancelled ? CancellationError() as Error : error
            }
            throw error
        }
    }

    /// Sends a notification or a reply (no response expected beyond 202).
    private func post(notification method: String, params: JSONValue, generation gen: Int) async throws {
        try await post(
            .object([
                "jsonrpc": .string("2.0"),
                "method": .string(method),
                "params": params,
            ]), label: method, generation: gen)
    }

    private func post(_ envelope: JSONValue, label: String, generation gen: Int) async throws {
        guard let transport, generation == gen,
            let request = makeRequest(httpMethod: "POST", body: envelope, timeout: .seconds(10))
        else {
            throw MCPError.notConnected
        }
        let hadSession = sessionID != nil
        let maxBytes = maxMessageBytes
        do {
            _ = try await Self.withDeadline(ContinuousClock.now + .seconds(10), method: label) {
                try await self.exchange(
                    request, method: label, expecting: nil, transport: transport,
                    generation: gen, hadSession: hadSession, maxBytes: maxBytes
                )
            }
        } catch MCPHTTPFailure.sessionExpired {
            throw MCPError.transport("the server ended the MCP session (HTTP 404).")
        }
    }

    private func makeRequest(httpMethod: String, body: JSONValue?, timeout: Duration) -> URLRequest? {
        guard let endpoint else { return nil }
        var request = URLRequest(url: endpoint)
        request.httpMethod = httpMethod
        // URLSession's timeout is an idle limit; keep it past the deadline so
        // the connection's own deadline is what fires.
        request.timeoutInterval = TimeInterval(timeout.components.seconds) + 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.httpBody = Data(body.jsonText.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        if let negotiatedVersion { request.setValue(negotiatedVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let bearerToken { request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// The HTTP half of one exchange, off the actor. Server requests and
    /// notifications met on the way are handed back to the actor.
    private nonisolated func exchange(
        _ request: URLRequest,
        method: String,
        expecting id: Int?,
        transport: MCPHTTPTransport,
        generation gen: Int,
        hadSession: Bool,
        maxBytes: Int
    ) async throws -> MCPHTTPReply {
        let response = try await transport.send(request)
        let session = response.header("Mcp-Session-Id")
        switch response.status {
        case 200..<300:
            break
        case 404 where hadSession:
            throw MCPHTTPFailure.sessionExpired
        default:
            let prefix = (try? await Self.collect(response.body, limit: 4_096, truncate: true)) ?? Data()
            if let id, let error = Self.errorReply(in: prefix, for: id) { throw error }
            throw MCPError.transport(Self.describe(status: response.status, location: response.header("Location"), body: prefix))
        }
        guard let id else { return MCPHTTPReply(message: nil, sessionID: session) }
        let contentType = response.header("Content-Type")?.lowercased() ?? ""
        if contentType.hasPrefix("text/event-stream") {
            var parser = MCPSSEParser(limit: maxBytes)
            for try await chunk in response.body {
                for event in try parser.consume(chunk) {
                    if let result = try await handle(event, expecting: id, generation: gen) {
                        return MCPHTTPReply(message: result, sessionID: session)
                    }
                }
            }
            for event in parser.finish() {
                if let result = try await handle(event, expecting: id, generation: gen) {
                    return MCPHTTPReply(message: result, sessionID: session)
                }
            }
            throw MCPError.transport("the server closed the event stream before answering \(method)")
        }
        guard contentType.hasPrefix("application/json") else {
            if response.status == 202 { return MCPHTTPReply(message: nil, sessionID: session) }
            throw MCPError.protocolError("unexpected response type \"\(contentType)\" for \(method)")
        }
        let body = try await Self.collect(response.body, limit: maxBytes, truncate: false)
        let messages: [JSONValue]
        switch JSONValue.parse(String(decoding: body, as: UTF8.self)) {
        case .array(let batch)?: messages = batch
        case let single?: messages = [single]
        case nil: throw MCPError.protocolError("the server sent malformed JSON for \(method)")
        }
        for message in messages {
            if let result = try await handle(message, expecting: id, generation: gen) {
                return MCPHTTPReply(message: result, sessionID: session)
            }
        }
        throw MCPError.protocolError("the server's reply did not answer \(method)")
    }

    private nonisolated func handle(_ event: Data, expecting id: Int, generation gen: Int) async throws -> JSONValue? {
        // Like stdio banner lines, a non-JSON event is skipped.
        guard let message = JSONValue.parse(String(decoding: event, as: UTF8.self)) else { return nil }
        return try await handle(message, expecting: id, generation: gen)
    }

    private nonisolated func handle(_ message: JSONValue, expecting id: Int, generation gen: Int) async throws -> JSONValue? {
        guard let object = message.objectValue else { return nil }
        // A message WITH a method is a server request or notification, never
        // our response, even if its id collides with ours.
        if let method = object["method"]?.stringValue {
            await handleServerMessage(method: method, id: object["id"], generation: gen)
            return nil
        }
        guard case .number(let raw)? = object["id"], Int(exactly: raw) == id else { return nil }
        if let error = object["error"]?.objectValue { throw MCPWire.serverError(error) }
        return object["result"] ?? .object([:])
    }

    /// `ping` gets an empty result, any other request "method not found";
    /// `list_changed` notifications re-list like the stdio connection.
    private func handleServerMessage(method: String, id: JSONValue?, generation gen: Int) {
        guard generation == gen else { return }
        if let id {
            let reply: JSONValue =
                method == "ping"
                ? .object(["jsonrpc": .string("2.0"), "id": id, "result": .object([:])])
                : .object([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "error": .object([
                        "code": .number(-32601),
                        "message": .string("Method not found: \(method)"),
                    ]),
                ])
            Task { [weak self] in try? await self?.post(reply, label: "reply/" + method, generation: gen) }
            return
        }
        guard isReady else { return }
        switch method {
        case "notifications/tools/list_changed":
            Task { [weak self] in await self?.refresh(.tools, generation: gen) }
        case "notifications/resources/list_changed" where supportsResources:
            Task { [weak self] in await self?.refresh(.resources, generation: gen) }
        case "notifications/prompts/list_changed" where supportsPrompts:
            Task { [weak self] in await self?.refresh(.prompts, generation: gen) }
        default:
            break
        }
    }

    private enum ListKind { case tools, resources, prompts }

    /// The session generation each list kind is being re-listed for, and the
    /// kinds a notification arrived for while that was in flight.
    private var listRefreshOwner: [ListKind: Int] = [:]
    private var listRefreshDirty: Set<ListKind> = []

    /// One re-list per kind at a time, like the stdio connection: a
    /// notification during a re-list asks for exactly one more pass after it,
    /// so a burst cannot finish out of order and leave an older list in place.
    private func refresh(_ kind: ListKind, generation gen: Int) async {
        guard generation == gen, isReady else { return }
        if listRefreshOwner[kind] == gen {
            listRefreshDirty.insert(kind)
            return
        }
        listRefreshOwner[kind] = gen
        defer {
            if listRefreshOwner[kind] == gen {
                listRefreshOwner[kind] = nil
                listRefreshDirty.remove(kind)
            }
        }
        repeat {
            listRefreshDirty.remove(kind)
            let applied = await applyFreshList(kind, generation: gen)
            guard generation == gen, listRefreshOwner[kind] == gen else { return }
            if applied { listRefreshCount += 1 }
        } while listRefreshDirty.contains(kind)
    }

    /// False when the list failed or the session changed meanwhile.
    private func applyFreshList(_ kind: ListKind, generation gen: Int) async -> Bool {
        switch kind {
        case .tools:
            guard let fresh = try? await listTools(generation: gen), generation == gen else { return false }
            tools = fresh
        case .resources:
            guard let fresh = try? await listResources(generation: gen), generation == gen else { return false }
            resources = fresh
        case .prompts:
            guard let fresh = try? await listPrompts(generation: gen), generation == gen else { return false }
            prompts = fresh
        }
        return true
    }

    // MARK: Helpers

    /// Runs `operation`, failing with `.timedOut(method)` at `deadline`.
    /// Cancellation of either side cancels the URLSession task underneath.
    private static func withDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant,
        method: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw MCPError.timedOut(method)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    private static func collect(_ body: AsyncThrowingStream<Data, Error>, limit: Int, truncate: Bool) async throws -> Data {
        var data = Data()
        for try await chunk in body {
            data.append(chunk)
            if data.count > limit {
                guard truncate else { throw MCPError.transport("a server response exceeded \(limit) bytes") }
                return data.prefix(limit)
            }
        }
        return data
    }

    /// A JSON-RPC error for request `id` carried by an HTTP error response.
    private static func errorReply(in body: Data, for id: Int) -> MCPError? {
        guard let object = JSONValue.parse(String(decoding: body, as: UTF8.self))?.objectValue,
            let error = object["error"]?.objectValue
        else { return nil }
        if case .number(let raw)? = object["id"], Int(exactly: raw) != id { return nil }
        return MCPWire.serverError(error)
    }

    static func describe(status: Int, location: String?, body: Data) -> String {
        switch status {
        case 401, 403:
            return "the server rejected ORB's credentials (HTTP \(status)). Check the bearer token in MCP settings."
        case 300..<400:
            return
                "the server redirected to \(location ?? "another address") (HTTP \(status)). ORB does not follow redirects for MCP servers; enter the final URL."
        case 404:
            return "nothing answers at this URL (HTTP 404). Check the server URL."
        case 405:
            return "the server does not accept MCP requests at this URL (HTTP 405). Only Streamable HTTP servers are supported."
        default:
            let text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(text.prefix(300))"
        }
    }

    /// The endpoint ORB may send credentials to: http(s) only, plain http only
    /// for this Mac, and no user:password embedded in the URL.
    static func validatedEndpoint(_ raw: String?) throws -> URL {
        let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw MCPError.launchFailed("enter the server URL.") }
        guard let url = URL(string: text),
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host(percentEncoded: false), !host.isEmpty
        else {
            throw MCPError.launchFailed("\"\(text)\" is not an http:// or https:// URL.")
        }
        guard url.user == nil, url.password == nil else {
            throw MCPError.launchFailed("remove the user name and password from the URL; use the bearer token field instead.")
        }
        guard scheme == "https" || ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) else {
            throw MCPError.launchFailed("use an https:// URL. Plain http:// is allowed only for servers on this Mac (localhost).")
        }
        return url
    }
}

struct MCPHTTPReply: Sendable {
    let message: JSONValue?
    let sessionID: String?
}

enum MCPHTTPFailure: Error {
    /// HTTP 404 on a request carrying a session id: the server forgot it.
    case sessionExpired
}
