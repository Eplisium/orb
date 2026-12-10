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

final class MCPFixRevisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var revisions: [String: UInt64] = [:]
    var value: [String: UInt64] { lock.lock(); defer { lock.unlock() }; return revisions }
    func bump(_ name: String) { lock.lock(); defer { lock.unlock() }; revisions[name, default: 0] += 1 }
}
