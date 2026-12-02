import Foundation

/// What `MCPRegistry` needs from one live MCP server, whatever carries its
/// JSON-RPC: a local process over stdio (`MCPConnection`) or a remote URL over
/// Streamable HTTP (`MCPHTTPConnection`). Routing, tool-name compaction,
/// policy, approvals and output caps all live above this seam, so remote tools
/// get exactly the treatment stdio tools get.
protocol MCPServerConnection: Actor {
    var name: String { get }
    /// True while the connection can take calls (process alive / session open).
    var isRunning: Bool { get }
    var tools: [MCPToolDescriptor] { get }
    var resources: [MCPResourceDescriptor] { get }
    var prompts: [MCPPromptDescriptor] { get }
    var serverInfo: String? { get }
    /// Why a connection that was up is no longer usable.
    var lastError: String? { get }

    func connect() async throws
    func shutdown()
    func callTool(name: String, arguments: JSONValue) async throws -> NativeAgentToolResult
    func readResource(uri: String) async throws -> String
    func getPrompt(name: String, arguments: [String: String]) async throws -> String
}

extension MCPConnection: MCPServerConnection {}

enum MCPServerConnections {
    /// The production connection for `config`: remote configs speak
    /// Streamable HTTP, everything else launches the stdio server.
    static func make(
        _ config: MCPServerConfig,
        secretStore: CredentialSecretStore = KeychainCredentialStore()
    ) -> any MCPServerConnection {
        if config.isRemote {
            return MCPHTTPConnection(config: config, secretStore: secretStore)
        }
        return MCPConnection(config: config, secretStore: secretStore)
    }
}

/// Transport-independent MCP payload handling shared by every connection.
enum MCPWire {
    /// Follows `nextCursor` across pages of one list method. Runs on the
    /// caller's actor so `send` may touch that actor's state.
    static func listAllPages(
        key: String,
        maximumPages: Int,
        isolation: isolated (any Actor)? = #isolation,
        send: (JSONValue) async throws -> JSONValue
    ) async throws -> [JSONValue]? {
        var entries: [JSONValue] = []
        var cursor: String?
        var sawArray = false
        for _ in 0..<maximumPages {
            let params: JSONValue = cursor.map { .object(["cursor": .string($0)]) } ?? .object([:])
            let result = try await send(params)
            if let page = result.objectValue?[key]?.arrayValue {
                sawArray = true
                entries += page
            }
            guard let next = result.objectValue?["nextCursor"]?.stringValue, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return sawArray ? entries : nil
    }

    static func tools(_ entries: [JSONValue], server: String) -> [MCPToolDescriptor] {
        entries.compactMap { entry in
            guard let object = entry.objectValue,
                let name = object["name"]?.stringValue
            else { return nil }
            return MCPToolDescriptor(
                serverName: server,
                toolName: name,
                description: object["description"]?.stringValue ?? "MCP tool \(name)",
                inputSchema: object["inputSchema"]
                    ?? .object([
                        "type": .string("object"),
                        "properties": .object([:]),
                    ])
            )
        }
    }

    static func resources(_ entries: [JSONValue], server: String) -> [MCPResourceDescriptor] {
        entries.compactMap { entry in
            guard let object = entry.objectValue,
                let uri = object["uri"]?.stringValue
            else { return nil }
            return MCPResourceDescriptor(
                serverName: server,
                uri: uri,
                name: object["name"]?.stringValue ?? uri,
                description: object["description"]?.stringValue,
                mimeType: object["mimeType"]?.stringValue
            )
        }
    }

    static func prompts(_ entries: [JSONValue], server: String) -> [MCPPromptDescriptor] {
        entries.compactMap { entry in
            guard let object = entry.objectValue,
                let name = object["name"]?.stringValue
            else { return nil }
            let arguments = (object["arguments"]?.arrayValue ?? []).compactMap { raw -> MCPPromptDescriptor.Argument? in
                guard let argument = raw.objectValue,
                    let argumentName = argument["name"]?.stringValue
                else { return nil }
                return .init(
                    name: argumentName,
                    description: argument["description"]?.stringValue,
                    required: argument["required"]?.boolValue ?? false
                )
            }
            return MCPPromptDescriptor(
                serverName: server,
                name: name,
                description: object["description"]?.stringValue,
                arguments: arguments
            )
        }
    }

    /// Flattens a `resources/read` result to text the model can consume.
    static func resourceText(_ result: JSONValue) -> String {
        guard let contents = result.objectValue?["contents"]?.arrayValue else { return "" }
        return contents.compactMap { entry -> String? in
            guard let object = entry.objectValue else { return nil }
            if let text = object["text"]?.stringValue { return text }
            // Binary blobs cannot be inlined; describe them instead of
            // dumping base64 into the conversation.
            if object["blob"] != nil {
                let mime = object["mimeType"]?.stringValue ?? "application/octet-stream"
                return "[binary resource: \(mime)]"
            }
            return nil
        }.joined(separator: "\n\n")
    }

    /// Flattens a `prompts/get` result to message text.
    static func promptText(_ result: JSONValue) -> String {
        guard let messages = result.objectValue?["messages"]?.arrayValue else { return "" }
        return messages.compactMap { entry -> String? in
            guard let object = entry.objectValue else { return nil }
            let content = object["content"]
            if let text = content?.objectValue?["text"]?.stringValue { return text }
            if let text = content?.stringValue { return text }
            return nil
        }.joined(separator: "\n\n")
    }

    /// A JSON-RPC `error` object as ORB's error.
    static func serverError(_ error: [String: JSONValue]) -> MCPError {
        let rawCode = error["code"].flatMap { value -> Double? in
            if case .number(let number) = value { return number }
            return nil
        }
        // `Int(exactly:)`: an out-of-range server code must not trap.
        let code = rawCode.flatMap { Int(exactly: $0) } ?? 0
        return MCPError.server(code: code, message: error["message"]?.stringValue ?? "unknown error")
    }
}
