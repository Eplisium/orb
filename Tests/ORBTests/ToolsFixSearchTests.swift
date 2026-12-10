import Foundation
import Testing

@testable import ORBCore

/// Audit B3: search_files must stop when the run is stopped, and must keep
/// reporting exactly what it reported before the whole-file pre-check.
@Suite("ToolsFix: search_files cancellation and results")
struct ToolsFixSearchTests {
    private func search(_ query: String, in directory: URL) async throws -> NativeAgentToolResult {
        try await NativeAgentTools.execute(
            name: "search_files", argumentsJSON: try ToolsFixFixtures.json(["path": ".", "query": query]),
            workspace: directory.path, fullComputerAccess: true)
    }

    @Test("a cancelled search throws instead of scanning the tree")
    func cancellation() async throws {
        let directory = try ToolsFixFixtures.directory("search-cancel")
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<40 {
            try Data("needle \(index)".utf8).write(to: directory.appendingPathComponent("file-\(index).txt"))
        }
        let arguments = try ToolsFixFixtures.json(["path": ".", "query": "needle"])
        let workspace = directory.path
        let task = Task.detached { () -> NativeAgentToolResult in
            // Start the search only once Stop has been pressed.
            while !Task.isCancelled { await Task.yield() }
            return try await NativeAgentTools.execute(
                name: "search_files", argumentsJSON: arguments, workspace: workspace, fullComputerAccess: true)
        }
        task.cancel()
        do {
            let result = try await task.value
            Issue.record("search finished despite cancellation: \(result.content.prefix(80))")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test("matches, skipped files and notes are unchanged")
    func results() async throws {
        let directory = try ToolsFixFixtures.directory("search-results")
        defer { try? FileManager.default.removeItem(at: directory) }
        let nested = directory.appendingPathComponent("src/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("first\nA Needle in line two\nthird\nneedle again, NEEDLE twice\n".utf8).write(to: directory.appendingPathComponent("a.txt"))
        try Data("nothing to see\nhere\n".utf8).write(to: directory.appendingPathComponent("b.txt"))
        try Data("deep needle".utf8).write(to: nested.appendingPathComponent("c.swift"))
        // The credential file sits in the last directory visited, so no folder follows it.
        try Data("needle secret".utf8).write(to: nested.appendingPathComponent("server.key"))
        try Data([0xFF, 0xFE, 0x00, 0x6E]).write(to: directory.appendingPathComponent("blob.bin"))
        try Data("needle hidden".utf8).write(to: directory.appendingPathComponent(".hidden.txt"))

        let result = try await search("needle", in: directory)
        #expect(!result.isError)
        let parts = result.content.components(separatedBy: "\n\n[Search notes] ")
        let matches = (parts.first ?? "").components(separatedBy: "\n")
        #expect(matches.count == 3)
        #expect(matches.contains { $0.hasSuffix("/a.txt:2: A Needle in line two") })
        #expect(matches.contains { $0.hasSuffix("/a.txt:4: needle again, NEEDLE twice") })
        #expect(matches.contains { $0.hasSuffix("/src/deep/c.swift:1: deep needle") })
        #expect(!result.content.contains("secret"))
        #expect(!result.content.contains("hidden"))
        let notes = parts.count > 1 ? parts[1] : ""
        #expect(notes.contains("1 file(s) could not be read as UTF-8 text"))
        #expect(notes.contains("1 sensitive entry/entries skipped"))

        let none = try await search("absent-term", in: directory)
        #expect(none.content.hasPrefix("No matches found."))
    }

    @Test("the 100-match cap still stops the search with a note")
    func matchCap() async throws {
        let directory = try ToolsFixFixtures.directory("search-cap")
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = (1...150).map { "needle \($0)" }.joined(separator: "\n")
        try Data(body.utf8).write(to: directory.appendingPathComponent("many.txt"))
        let result = try await search("NEEDLE", in: directory)
        let matchLines = result.content.components(separatedBy: "\n").filter { $0.contains("many.txt:") }
        #expect(matchLines.count == 100)
        #expect(matchLines.last?.hasSuffix(":100: needle 100") == true)
        #expect(result.content.contains("stopped at 100 matches"))
    }
}
