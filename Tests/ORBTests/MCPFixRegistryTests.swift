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
}
