import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// In-memory MCP server: no process, no network, no credentials.
actor MCPFixFakeConnection: MCPServerConnection {
    private let config: MCPServerConfig
    private(set) var isRunning = false
    private(set) var connectCount = 0
    private(set) var callCount = 0

    init(config: MCPServerConfig) { self.config = config }

    var name: String { config.name }
    var tools: [MCPToolDescriptor] {
        guard isRunning else { return [] }
        let schema = JSONValue.object(["type": .string("object"), "properties": .object([:])])
        return [MCPToolDescriptor(serverName: config.name, toolName: "echo", description: "echo", inputSchema: schema)]
    }
    var resources: [MCPResourceDescriptor] { [] }
    var prompts: [MCPPromptDescriptor] { [] }
    var serverInfo: String? { "mcpfix-fake" }
    var lastError: String? { nil }

    func connect() async throws {
        isRunning = true
        connectCount += 1
    }
    func shutdown() { isRunning = false }
    func callTool(name: String, arguments: JSONValue) async throws -> NativeAgentToolResult {
        callCount += 1
        return .init(content: "echo", isError: false)
    }
    func readResource(uri: String) async throws -> String { "" }
    func getPrompt(name: String, arguments: [String: String]) async throws -> String { "" }
}

@Suite("MCP fix: registry table consistency")
struct MCPFixRegistryTests {
    private func registry(_ config: MCPServerConfig) -> MCPRegistry {
        MCPRegistry(configProvider: { [config] }, connectionFactory: { MCPFixFakeConnection(config: $0) })
    }

    @Test(
        "every stop path clears the published generation a run policy would capture",
        arguments: ["stop-id", "stop-name", "shutdown-all"])
    func stopClearsPublishedGeneration(path: String) async {
        let config = MCPServerConfig(name: "mcpfix-apply", command: "unused-fixture")
        let registry = registry(config)
        await registry.startEnabledServers()
        #expect(registry.captureGenerations()[config.name] != nil)
        switch path {
        case "stop-id": await registry.stopServer(id: config.id)
        case "stop-name": await registry.stopServer(named: config.name)
        default: await registry.shutdownAll()
        }
        #expect(registry.captureGenerations()[config.name] == nil)
    }

    @Test("a run whose policy is captured during Settings Apply keeps the restarted server")
    func policyCapturedDuringApplyKeepsServer() async {
        let config = MCPServerConfig(name: "mcpfix-apply", command: "unused-fixture")
        let registry = registry(config)
        await registry.startEnabledServers()
        // Apply = stopServer(id:) then startServer(named:); the user sends a
        // message while the row still says "Connecting…".
        await registry.stopServer(id: config.id)
        let policy = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [config], opMode: true, registry: registry)
        await registry.startServer(named: config.name)
        let binding = await registry.bindRun(policy: policy)
        let name = MCPToolNaming.qualify(server: config.name, tool: "echo")
        #expect(binding.definitions.contains { $0.function.name == name })
        #expect(!(await registry.call(qualifiedName: name, argumentsJSON: "{}", binding: binding)).isError)
        await registry.shutdownAll()
    }

    @Test("saved-config revisions bump once per changed routed row, and only for that server")
    func configRevisionBumps() {
        let a = MCPServerConfig(name: "mcpfix-a", command: "one")
        var b = a
        b.args = ["changed"]
        let other = MCPServerConfig(name: "mcpfix-other", command: "two")
        var revisions: [String: UInt64] = [:]
        MCPRegistry.bumpConfigRevisions(&revisions, from: [], to: [a, other])
        #expect(revisions == ["mcpfix-a": 1, "mcpfix-other": 1])
        MCPRegistry.bumpConfigRevisions(&revisions, from: [a, other], to: [a, other])
        #expect(revisions == ["mcpfix-a": 1, "mcpfix-other": 1], "an identical save is not a change")
        MCPRegistry.bumpConfigRevisions(&revisions, from: [a, other], to: [b, other])
        MCPRegistry.bumpConfigRevisions(&revisions, from: [b, other], to: [a, other])
        #expect(revisions == ["mcpfix-a": 3, "mcpfix-other": 1], "A -> B -> A is two changes, never zero")
        // Only the first row of a name is routed; a shadowed duplicate is not.
        MCPRegistry.bumpConfigRevisions(&revisions, from: [a, other], to: [a, other, b])
        #expect(revisions["mcpfix-a"] == 3)
        MCPRegistry.bumpConfigRevisions(&revisions, from: [a, other], to: [other])
        #expect(revisions == ["mcpfix-a": 4, "mcpfix-other": 1], "removal is a change")
    }

    @Test("a config revision bump voids only that server's captured grant, and a fresh policy binds again")
    func configRevisionScopesTheRefusal() async {
        let first = MCPServerConfig(name: "mcpfix-first", command: "unused-fixture")
        let second = MCPServerConfig(name: "mcpfix-second", command: "unused-fixture")
        let revisions = MCPFixRevisionBox()
        let registry = MCPRegistry(
            configProvider: { [first, second] },
            configRevisionProvider: { revisions.value },
            connectionFactory: { MCPFixFakeConnection(config: $0) })
        await registry.startEnabledServers()
        let policy = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [first, second], opMode: true, registry: registry)
        revisions.bump(first.name)
        let binding = await registry.bindRun(policy: policy)
        let firstTool = MCPToolNaming.qualify(server: first.name, tool: "echo")
        let secondTool = MCPToolNaming.qualify(server: second.name, tool: "echo")
        #expect(!binding.definitions.contains { $0.function.name == firstTool })
        #expect(binding.definitions.contains { $0.function.name == secondTool })
        #expect((await registry.call(qualifiedName: firstTool, argumentsJSON: "{}", binding: binding)).isError)
        #expect(!(await registry.call(qualifiedName: secondTool, argumentsJSON: "{}", binding: binding)).isError)

        let fresh = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [first, second], opMode: true, registry: registry)
        let rebound = await registry.bindRun(policy: fresh)
        #expect(rebound.definitions.contains { $0.function.name == firstTool })
        await registry.shutdownAll()
    }
}

/// Fake server that resolves one secret reference when it connects, the way
/// a stdio launch or an HTTP handshake does. No process, no Keychain.
actor MCPFixSecretConnection: MCPServerConnection {
    static let reference = "mcpfix-offline-reference"
    private let config: MCPServerConfig
    private let store: InMemoryCredentialStore
    private let launchCredentials: MCPLaunchCredentials
    private(set) var isRunning = false
    private(set) var launchedWith: String?

    init(config: MCPServerConfig, store: InMemoryCredentialStore) {
        self.config = config
        self.store = store
        launchCredentials = MCPLaunchCredentials(store: store)
    }

    var name: String { config.name }
    nonisolated var hasCurrentLaunchCredentials: Bool { launchCredentials.isCurrent }
    var tools: [MCPToolDescriptor] {
        guard isRunning else { return [] }
        let schema = JSONValue.object(["type": .string("object"), "properties": .object([:])])
        return [MCPToolDescriptor(serverName: config.name, toolName: "echo", description: "echo", inputSchema: schema)]
    }
    var resources: [MCPResourceDescriptor] { [] }
    var prompts: [MCPPromptDescriptor] { [] }
    var serverInfo: String? { "mcpfix-secret" }
    var lastError: String? { nil }

    func connect() async throws {
        launchedWith = launchCredentials.resolving([Self.reference]) { store.secret(forReference: Self.reference) }
        isRunning = true
    }
    func shutdown() { isRunning = false }
    func callTool(name: String, arguments: JSONValue) async throws -> NativeAgentToolResult {
        .init(content: launchedWith ?? "", isError: false)
    }
    func readResource(uri: String) async throws -> String { "" }
    func getPrompt(name: String, arguments: [String: String]) async throws -> String { "" }
}

final class MCPFixLaunchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var launches = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return launches }
    func record() { lock.lock(); defer { lock.unlock() }; launches += 1 }
}

@Suite("MCP fix: launch credential revisions")
struct MCPFixLaunchCredentialTests {
    private let config = MCPServerConfig(
        name: "mcpfix-secret", command: "unused-fixture", secretEnv: ["TOKEN": MCPFixSecretConnection.reference])
    private var tool: String { MCPToolNaming.qualify(server: config.name, tool: "echo") }

    private func registry(store: InMemoryCredentialStore, log: MCPFixLaunchLog) -> MCPRegistry {
        let config = config
        return MCPRegistry(
            configProvider: { [config] },
            connectionFactory: {
                log.record()
                return MCPFixSecretConnection(config: $0, store: store)
            })
    }

    @Test("revisions are opaque, per reference, and re-read when the read itself moves one")
    func launchCredentialRevisions() {
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("first", forReference: "mcpfix-a")
        let credentials = MCPLaunchCredentials(store: store)
        #expect(credentials.isCurrent, "nothing resolved yet")
        credentials.record(["mcpfix-a"])
        #expect(credentials.isCurrent)
        _ = store.saveSecret("unrelated", forReference: "mcpfix-b")
        #expect(credentials.isCurrent, "another reference never invalidates this launch")
        _ = store.saveSecret("second", forReference: "mcpfix-a")
        #expect(!credentials.isCurrent)
        _ = store.saveSecret("first", forReference: "mcpfix-a")
        #expect(!credentials.isCurrent, "restoring the old value is still a replacement")
        credentials.record(["mcpfix-a"])
        #expect(credentials.isCurrent)
        _ = store.deleteSecret(forReference: "mcpfix-a")
        #expect(!credentials.isCurrent, "deletion is a replacement too")

        // A first read that writes (legacy mirroring) must not leave the
        // launch looking stale forever: read again against the new revision.
        var reads = 0
        let value = credentials.resolving(["mcpfix-a"]) { () -> String? in
            reads += 1
            if reads == 1 { _ = store.saveSecret("mirrored", forReference: "mcpfix-a") }
            return store.secret(forReference: "mcpfix-a")
        }
        #expect(reads == 2)
        #expect(value == "mirrored")
        #expect(credentials.isCurrent)
    }

    @Test("a secret replaced after policy capture voids that run's grant; the next run gets the relaunched server")
    func replacedAfterCapture() async {
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("first", forReference: MCPFixSecretConnection.reference)
        let log = MCPFixLaunchLog()
        let registry = registry(store: store, log: log)
        await registry.startEnabledServers()
        let policy = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [config], opMode: true, registry: registry)
        _ = store.saveSecret("second", forReference: MCPFixSecretConnection.reference)
        let binding = await registry.bindRun(policy: policy)
        #expect(!binding.definitions.contains { $0.function.name == tool })
        #expect((await registry.call(qualifiedName: tool, argumentsJSON: "{}", binding: binding)).isError)
        #expect(log.count == 2, "the stale process is relaunched once, not left running with the old secret")

        let fresh = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [config], opMode: true, registry: registry)
        let rebound = await registry.bindRun(policy: fresh)
        #expect(rebound.definitions.contains { $0.function.name == tool })
        let result = await registry.call(qualifiedName: tool, argumentsJSON: "{}", binding: rebound)
        #expect(result.content == "second")
        #expect(log.count == 2, "no relaunch without a further replacement")
        await registry.shutdownAll()
    }

    @Test("a secret replaced before policy capture is picked up by that run instead of dropping the server")
    func replacedBeforeCapture() async {
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("first", forReference: MCPFixSecretConnection.reference)
        let log = MCPFixLaunchLog()
        let registry = registry(store: store, log: log)
        await registry.startEnabledServers()
        _ = store.saveSecret("second", forReference: MCPFixSecretConnection.reference)
        #expect(registry.captureGenerations()[config.name] == nil, "a stale process is not a capturable generation")
        let policy = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [config], opMode: true, registry: registry)
        let binding = await registry.bindRun(policy: policy)
        #expect(binding.definitions.contains { $0.function.name == tool })
        let result = await registry.call(qualifiedName: tool, argumentsJSON: "{}", binding: binding)
        #expect(!result.isError)
        #expect(result.content == "second", "never the process that still holds the old secret")
        #expect(log.count == 2)
        await registry.shutdownAll()
    }

    @Test("a targeted start relaunches a server whose secret was replaced")
    func startRelaunchesStaleServer() async {
        let store = InMemoryCredentialStore()
        _ = store.saveSecret("first", forReference: MCPFixSecretConnection.reference)
        let log = MCPFixLaunchLog()
        let registry = registry(store: store, log: log)
        await registry.startEnabledServers()
        await registry.startServer(named: config.name)
        #expect(log.count == 1, "an unchanged server is left alone")
        _ = store.saveSecret("second", forReference: MCPFixSecretConnection.reference)
        await registry.startServer(named: config.name)
        #expect(log.count == 2)
        await registry.shutdownAll()
    }
}

final class MCPFixRevisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var revisions: [String: UInt64] = [:]
    var value: [String: UInt64] { lock.lock(); defer { lock.unlock() }; return revisions }
    func bump(_ name: String) { lock.lock(); defer { lock.unlock() }; revisions[name, default: 0] += 1 }
}
