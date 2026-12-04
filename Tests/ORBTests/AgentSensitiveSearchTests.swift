import Foundation
import Testing

@testable import ORBCore

@Suite("Sensitive recursive search")
struct AgentSensitiveSearchTests {
    @Test("full-access recursive search does not bypass sensitive-read approvals")
    func fullAccessSkipsSensitiveDescendants() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("orb-full-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("needle public".utf8).write(to: workspace.appendingPathComponent("public.txt"))
        try Data("needle private".utf8).write(to: workspace.appendingPathComponent("secret.key"))
        let result = try await NativeAgentTools.execute(
            name: "search_files", argumentsJSON: #"{"path":".","query":"needle"}"#,
            workspace: workspace.path, fullComputerAccess: true, constrainPathsToWorkspace: false)
        #expect(result.content.contains("needle public"))
        #expect(!result.content.contains("needle private"))
        #expect(result.content.contains("sensitive"))
    }

    @Test("selected sensitive workspace searches ordinary files but protects descendants")
    func selectedSensitiveWorkspace() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-mock-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = home.appendingPathComponent("Library/Application Support/ORB/TestProjects/project", isDirectory: true)
        let nestedProtected = workspace.appendingPathComponent("Library/Keychains", isDirectory: true)
        let external = home.appendingPathComponent("Library/Keychains", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedProtected, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try Data("needle ordinary".utf8).write(to: workspace.appendingPathComponent("readme.txt"))
        for name in ["server.key", "identity.PEM", "id_rsa"] {
            try Data("needle private".utf8).write(to: workspace.appendingPathComponent(name))
        }
        try Data("needle external-secret".utf8).write(to: external.appendingPathComponent("credentials.txt"))
        try FileManager.default.createSymbolicLink(
            at: workspace.appendingPathComponent("escape.txt"),
            withDestinationURL: external.appendingPathComponent("credentials.txt"))
        let result = try NativeAgentTools.searchFiles(
            ["path": ".", "query": "needle"], workspace: workspace.path, constrained: true, sensitiveHome: home)
        #expect(result.content.contains("needle ordinary"))
        #expect(!result.content.contains("needle private"))
        #expect(!result.content.contains("needle external-secret"))
        #expect(result.content.contains("sensitive"))
        #expect(result.content.contains("containment"))
        let fullResult = try NativeAgentTools.searchFiles(
            ["path": ".", "query": "needle"], workspace: workspace.path, sensitiveHome: home)
        #expect(fullResult.content.contains("needle ordinary"))
        #expect(!fullResult.content.contains("needle private"))
        #expect(!fullResult.content.contains("needle external-secret"))
        #expect(fullResult.content.contains("sensitive"))

        // Selecting a broader Library workspace must not exempt its ORB subtree.
        let broader = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try Data("needle broad-public".utf8).write(to: broader.appendingPathComponent("public.txt"))
        let broadResult = try NativeAgentTools.searchFiles(
            ["path": ".", "query": "needle"], workspace: broader.path, constrained: true, sensitiveHome: home)
        #expect(broadResult.content.contains("needle broad-public"))
        #expect(!broadResult.content.contains("needle ordinary"))
        #expect(broadResult.content.contains("sensitive"))
    }

    @Test("constrained search skips sensitive descendants and reports incomplete results")
    func skipsSensitiveDescendants() async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("orb-sensitive-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let nested = workspace.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("needle public-result".utf8).write(to: nested.appendingPathComponent("public.txt"))
        let sensitive = nested.appendingPathComponent("id_rsa")
        try Data("needle secret-result".utf8).write(to: sensitive)
        try Data("needle certificate-secret".utf8).write(to: nested.appendingPathComponent("identity.p12"))
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("alias.txt"), withDestinationURL: sensitive)
        let sensitiveDirectory = workspace.appendingPathComponent("id_rsa_private", isDirectory: true)
        try FileManager.default.createDirectory(at: sensitiveDirectory, withIntermediateDirectories: true)
        try Data("needle nested-secret".utf8).write(to: sensitiveDirectory.appendingPathComponent("notes.txt"))

        let result = try await NativeAgentTools.execute(
            name: "search_files", argumentsJSON: #"{"path":".","query":"needle"}"#,
            workspace: workspace.path, fullComputerAccess: true, constrainPathsToWorkspace: true)
        #expect(!result.isError)
        #expect(result.content.contains("needle public-result"))
        #expect(!result.content.contains("secret-result"))
        #expect(!result.content.contains("certificate-secret"))
        #expect(!result.content.contains("nested-secret"))
        #expect(!result.content.contains("id_rsa"))
        #expect(!result.content.contains("identity.p12"))
        #expect(!result.content.contains("alias.txt"))
        #expect(result.content.contains("sensitive"))
    }
}
