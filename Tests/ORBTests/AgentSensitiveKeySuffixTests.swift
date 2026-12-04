import Foundation
import Testing

@testable import ORBCore

@Suite("Sensitive key suffixes")
struct AgentSensitiveKeySuffixTests {
    @Test("recursive search skips key and PEM files regardless of case")
    func recursiveSearchSkipsKeys() async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-sensitive-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("needle public-result".utf8).write(to: workspace.appendingPathComponent("public.txt"))
        for name in ["server.key", "identity.PEM"] {
            try Data("needle private-result".utf8).write(to: workspace.appendingPathComponent(name))
        }
        let result = try await NativeAgentTools.execute(
            name: "search_files", argumentsJSON: #"{"path":".","query":"needle"}"#,
            workspace: workspace.path, fullComputerAccess: true, constrainPathsToWorkspace: true)
        #expect(!result.isError)
        #expect(result.content.contains("needle public-result"))
        #expect(!result.content.contains("private-result"))
        #expect(result.content.contains("sensitive"))
    }

    @Test("direct key reads require approval")
    func directReadRequiresApproval() {
        let policy = ToolPolicy.agentSession(mode: .fullComputerAccess, mcpServers: [])
        for path in ["server.key", "identity.PEM"] {
            let arguments = "{\"path\":\"\(path)\"}"
            #expect(policy.approvalRequirement(name: "read_file", argumentsJSON: arguments, workspace: "/tmp/orb-key-fixture") != nil)
        }
    }
}
