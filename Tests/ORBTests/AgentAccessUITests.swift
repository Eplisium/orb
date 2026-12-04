import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@Suite("Agent access selection")
struct AgentAccessUITests {
    @Test("Absent, invalid and legacy switches resolve to web only")
    func persistedModeFailsClosed() {
        #expect(AgentAccessSelection.persistedMode(nil) == .webOnly)
        #expect(AgentAccessSelection.persistedMode("unknown") == .webOnly)
        #expect(AgentAccessSelection.persistedMode("workspaceFiles") == .workspaceFiles)
        #expect(AgentAccessSelection.persistedMode("fullComputerAccess") == .fullComputerAccess)
    }

    @Test("Workspace mode requires a freshly selected existing directory")
    func workspaceConsent() {
        let exists: (String) -> Bool = { $0 == "/selected" }
        #expect(!AgentAccessSelection.isValidWorkspace("", directoryExists: exists))
        #expect(!AgentAccessSelection.isValidWorkspace("/missing", directoryExists: exists))
        #expect(!AgentAccessSelection.isValidWorkspace("relative", directoryExists: { _ in true }))
        #expect(AgentAccessSelection.isValidWorkspace("/selected", directoryExists: exists))
    }

    @Test("Run snapshot holds mode workspace and OP setting")
    func snapshot() {
        var mode = AgentAccessMode.workspaceFiles
        var workspace = "/selected"
        var opMode = false
        let captured = AgentAccessSelection.snapshot(mode: mode, workspace: workspace, opMode: opMode)
        mode = .fullComputerAccess
        workspace = "/other"
        opMode = true
        #expect(captured.mode == .workspaceFiles)
        #expect(captured.workspace == "/selected")
        #expect(!captured.opMode)
        #expect(mode == .fullComputerAccess && workspace == "/other" && opMode)
    }

    @Test("Invalid workspace is rejected before credentials or MCP lookup")
    @MainActor
    func rejectsBeforeDependencies() async {
        var credentialLookups = 0
        var mcpLookups = 0
        let service = ChatService(
            client: WaveScriptedClient([]), store: CountingConversationStore(),
            apiKeyProvider: {
                credentialLookups += 1; return "fixture"
            },
            mcpServerProvider: {
                mcpLookups += 1; return []
            })
        await service.sendAgentMessage(
            "fixture", modelId: "fixture", workspace: "relative-not-a-workspace",
            mode: .workspaceFiles, opMode: true)
        #expect(credentialLookups == 0)
        #expect(mcpLookups == 0)
        #expect(service.lastError != nil)
        #expect(!service.isStreaming)
    }

    @Test("Prompt describes scoped files without claiming terminal access")
    func workspacePrompt() {
        let prompt = NativeAgentRunner.systemPrompt(
            workspace: "/fixture", fullComputerAccess: false,
            availableTools: ["read_file", "write_file", "fetch_url"], constrainsFilesystem: true)
        #expect(prompt.contains("best-effort"))
        #expect(prompt.contains("not a sandbox"))
        #expect(prompt.contains("read_file"))
        #expect(!prompt.contains("run_command"))
    }
}
