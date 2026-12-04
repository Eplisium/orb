import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@Suite("Agent access modes")
struct AgentAccessModeTests {
    private func check(_ policy: ToolPolicy, allowed: [String], denied: [String]) {
        for name in allowed {
            #expect(policy.allowsDefinition(name: name), "Must advertise \(name)")
            #expect(policy.allowsExecution(name: name), "Must execute \(name)")
        }
        for name in denied {
            #expect(!policy.allowsDefinition(name: name), "Must not advertise \(name)")
            #expect(!policy.allowsExecution(name: name), "Must not execute \(name)")
        }
    }

    @Test("mode matrix gates advertisement and execution, including OP")
    func modeMatrix() {
        let servers = [
            MCPServerConfig(name: "files", command: "unused"),
            MCPServerConfig(name: "disabled", command: "unused", isEnabled: false),
        ]
        for op in [false, true] {
            let web = ToolPolicy.agentSession(mode: .webOnly, mcpServers: servers, opMode: op)
            #expect(web.capabilities == Set<ToolCapability>([.web, .memory, .planning]))
            #expect(!web.constrainsFilesystem)
            check(
                web, allowed: ["fetch_url", "web_search"],
                denied: [
                    "read_file", "write_file", "run_command", "capture_screen", "view_image", "generate_image", "speak_text", "mcp__files__read_file",
                    "orb_overview", "not_a_tool",
                ])

            let workspace = ToolPolicy.agentSession(mode: .workspaceFiles, mcpServers: servers, opMode: op)
            #expect(workspace.capabilities == Set<ToolCapability>([.web, .memory, .planning, .workspaceRead, .workspaceWrite]))
            #expect(workspace.constrainsFilesystem)
            check(
                workspace, allowed: ["fetch_url", "read_file", "list_directory", "search_files", "write_file"],
                denied: [
                    "run_command", "run_applescript", "capture_screen", "view_image", "generate_image", "speak_text", "mcp__files__read_file", "orb_overview",
                    "not_a_tool",
                ])

            let full = ToolPolicy.agentSession(mode: .fullComputerAccess, mcpServers: servers, opMode: op)
            let expectedFull = Set(ToolCapability.allCases).subtracting(op ? [] : [.orbControl])
            #expect(full.capabilities == expectedFull)
            #expect(!full.constrainsFilesystem)
            check(
                full, allowed: ["read_file", "write_file", "run_command", "capture_screen", "mcp__files__read_file"],
                denied: ["mcp__disabled__read_file", "mcp__other__read_file", "not_a_tool"])
            #expect(full.allowsExecution(name: "orb_overview") == op)
            #expect(full.allowsDefinition(name: "orb_overview") == op)
            for definition in ORBControlTools.definitions() {
                let name = definition.function.name
                #expect(!web.allowsDefinition(name: name))
                #expect(!web.allowsExecution(name: name))
                #expect(!workspace.allowsDefinition(name: name))
                #expect(!workspace.allowsExecution(name: name))
                #expect(full.allowsDefinition(name: name) == op)
                #expect(full.allowsExecution(name: name) == op)
            }
            #expect(full.requiresApproval(name: "mcp__files__read_file"))
            #expect(full.approvalRequirement(name: "mcp__files__read_file", argumentsJSON: "{}", workspace: "/") != nil)
            let legacyWeb = ToolPolicy.agentSession(fullComputerAccess: false, mcpServers: servers, opMode: op)
            #expect(legacyWeb.allowsDefinition(name: "orb_overview") == op)
            #expect(legacyWeb.allowsExecution(name: "orb_overview") == op)
            #expect(legacyWeb.capabilities == (op ? web.capabilities.union([.orbControl]) : web.capabilities))
            #expect(!legacyWeb.allowsExecution(name: "run_command"))
            #expect(full == ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: servers, opMode: op))
        }
    }

    @Test("workspace grant cannot be changed through ORB control")
    @MainActor
    func workspaceSettingIsUserOnly() {
        let host = ORBControlTests.Host([])
        let result = ORBControlTools.execute(name: "orb_set_setting", argumentsJSON: #"{"key":"playground.agentWorkspace","value":"/"}"#, host: host)
        #expect(result.isError)
        #expect(host.defaults.object(forKey: "playground.agentWorkspace") == nil)
        let listing = ORBControlTools.execute(name: "orb_get_settings", argumentsJSON: "{}", host: host)
        #expect(!listing.content.contains("playground.agentWorkspace"))
    }

    @Test("path checks reject traversal, sibling prefix and symlink escapes")
    func pathGuard() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("orb-mode-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let workspace = base.appendingPathComponent("work", isDirectory: true)
        let sibling = base.appendingPathComponent("work-other", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: sibling.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("dirlink"), withDestinationURL: sibling)
        try FileManager.default.createSymbolicLink(
            at: workspace.appendingPathComponent("filelink"), withDestinationURL: sibling.appendingPathComponent("secret.txt"))
        for path in ["../work-other/secret.txt", sibling.path, "dirlink/secret.txt", "dirlink/missing/new.txt", "filelink", "~/Documents"] {
            #expect(throws: ToolPolicyError.self) {
                try WorkspacePathGuard.containedURL(forRawPath: path, workspace: workspace.path)
            }
        }
        _ = try WorkspacePathGuard.containedURL(forRawPath: "new/missing.txt", workspace: workspace.path)
        _ = try WorkspacePathGuard.containedURL(forRawPath: workspace.path, workspace: "/")
    }

    @Test("constrained recursive search does not read outside symlink targets")
    func searchDoesNotEscape() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("orb-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let workspace = base.appendingPathComponent("work", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("needle inside".utf8).write(to: workspace.appendingPathComponent("inside.txt"))
        try Data("needle secret-outside".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: workspace.appendingPathComponent("leak.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("leakdir"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("loop"), withDestinationURL: workspace)
        let result = try await NativeAgentTools.execute(
            name: "search_files", argumentsJSON: #"{"path":".","query":"needle"}"#, workspace: workspace.path, fullComputerAccess: true,
            constrainPathsToWorkspace: true)
        #expect(!result.isError)
        #expect(result.content.contains("needle inside"))
        #expect(!result.content.contains("secret-outside"))
        #expect(!result.content.contains("leak.txt"))
    }
}
