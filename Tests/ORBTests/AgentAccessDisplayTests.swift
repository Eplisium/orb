import Testing

@testable import ORB
@testable import ORBCore

@Suite("Agent access display")
@MainActor
struct AgentAccessDisplayTests {
    @Test("Active agent displays its captured authority, OP setting and workspace")
    func runningSnapshotWins() throws {
        let running = AgentAccessSelection.snapshot(mode: .fullComputerAccess, workspace: "/running", opMode: true)
        let changed = AgentAccessSelection.snapshot(mode: .webOnly, workspace: "/changed", opMode: false)
        let shown = try #require(AgentAccessSelection.displayed(configured: changed, runningAgent: true, running: running))
        #expect(shown.mode == .fullComputerAccess)
        #expect(shown.workspace == "/running")
        #expect(shown.opMode)
        #expect(AgentAccessCopy.compactTitle(shown) == "Full · OP")
        #expect(AgentAccessCopy.displayHelp(shown).contains("approvals are bypassed"))
        let idle = try #require(AgentAccessSelection.displayed(configured: changed, runningAgent: false, running: running))
        #expect(idle.mode == .webOnly)
        #expect(!idle.opMode)
    }

    @Test("Missing run snapshot never falls back to changed preferences")
    func missingSnapshot() {
        let configured = AgentAccessSelection.snapshot(mode: .webOnly, workspace: "/changed", opMode: false)
        let shown = AgentAccessSelection.displayed(configured: configured, runningAgent: true, running: nil)
        #expect(shown?.mode == nil)
        #expect(AgentAccessCopy.compactTitle(shown) == "Unknown")
        #expect(AgentAccessCopy.welcomePills(nil).isEmpty)
    }

    @Test("Workspace display and send share the selected workspace")
    func workspaceSelection() {
        #expect(AgentAccessSelection.effectiveWorkspace(mode: .workspaceFiles, selected: "/selected", fallback: "/old") == "/selected")
        #expect(AgentAccessSelection.effectiveWorkspace(mode: .webOnly, selected: "/selected", fallback: "/old") == "/old")
    }

    @Test("Welcome capabilities match each access level")
    func capabilities() {
        let web = Set(AgentAccessCopy.welcomePills(.webOnly).map(\.title))
        let files = Set(AgentAccessCopy.welcomePills(.workspaceFiles).map(\.title))
        let full = Set(AgentAccessCopy.welcomePills(.fullComputerAccess).map(\.title))
        #expect(web.contains("Web"))
        #expect(!web.contains("Files"))
        #expect(files.contains("Files"))
        #expect(!files.contains("Terminal"))
        #expect(!files.contains("Computer"))
        #expect(full.contains("Terminal"))
        #expect(full.contains("Computer"))
    }

    @Test("OP cannot imply bypass in a restricted mode")
    func restrictedOP() {
        let snapshot = AgentAccessSelection.snapshot(mode: .workspaceFiles, workspace: "/selected", opMode: true)
        #expect(AgentAccessCopy.compactTitle(snapshot) == "Files · OP")
        #expect(AgentAccessCopy.displayHelp(snapshot).contains("does not bypass approvals"))
    }
}
