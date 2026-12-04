import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@Suite("Agent run authority")
@MainActor
struct AgentRunAuthorityTests {
    @Test("Workspace run preserves its captured authority and never grants OP control")
    func workspaceRunAuthority() async throws {
        var serverLookups = 0
        let service = ChatService(
            client: WaveScriptedClient([]), store: CountingConversationStore(),
            apiKeyProvider: { "fixture" },
            mcpServerProvider: {
                serverLookups += 1; return []
            })
        let directory = FileManager.default.homeDirectoryForCurrentUser.path
        await service.sendAgentMessage(
            "fixture", modelId: "fixture/model", workspace: directory,
            mode: .workspaceFiles, opMode: true)
        try await waitUntilIdle(service)
        let captured = try #require(service.activeAgentAccess)
        #expect(captured.mode == .workspaceFiles)
        #expect(captured.workspace == directory)
        #expect(captured.opMode)
        let policy = try #require(service.lastAgentPolicy)
        #expect(policy.constrainsFilesystem)
        #expect(!policy.capabilities.contains(.orbControl))
        #expect(!policy.capabilities.contains(.mcp))
        #expect(serverLookups == 0)
    }
}
