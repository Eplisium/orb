import Foundation
import Testing

@testable import ORBCore

/// Audit B6: read_file and search_files number lines the way `sed -n`,
/// compilers and editors do, so the numbers agree with run_command output.
@Suite("ToolsFix: file tool line numbers")
struct ToolsFixLineNumberTests {
    private func read(_ contents: String, extra: [String: Any] = [:]) async throws -> String {
        let directory = try ToolsFixFixtures.directory("lines")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(contents.utf8).write(to: directory.appendingPathComponent("fixture.txt"))
        let result = try await ToolsFixFixtures.read("fixture.txt", in: directory, extra: extra)
        #expect(!result.isError)
        // Drop the "path: …" header, which names a random temp directory.
        return result.content.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init) ?? ""
    }

    @Test("a CRLF file reports one line per line, without carriage returns")
    func crlf() async throws {
        let body = try await read("one\r\ntwo\r\nthree\r\n")
        #expect(body == "lines: 3\n1|one\n2|two\n3|three")
    }

    @Test("a CRLF window covers the requested real lines")
    func crlfWindow() async throws {
        let contents = (1...100).map { "line \($0)" }.joined(separator: "\r\n")
        let body = try await read(contents, extra: ["offset": 10, "limit": 5])
        #expect(body == "lines: 100\n10|line 10\n11|line 11\n12|line 12\n13|line 13\n14|line 14")
    }

    @Test("a final newline does not add a phantom last line")
    func trailingNewline() async throws {
        let terminated = try await read("a\nb\n")
        let unterminated = try await read("a\nb")
        #expect(terminated == "lines: 2\n1|a\n2|b")
        #expect(unterminated == "lines: 2\n1|a\n2|b")
    }

    @Test("blank lines keep their numbers and only a line feed ends a line")
    func blankLinesAndOtherSeparators() async throws {
        let blanks = try await read("a\n\nb\n\n")
        #expect(blanks == "lines: 4\n1|a\n2|\n3|b\n4|")
        // Form feed and U+2028 are content to sed and to compilers, not line ends.
        let separators = try await read("a\u{0C}b\u{2028}c\nd\n")
        #expect(separators == "lines: 2\n1|a\u{0C}b\u{2028}c\n2|d")
    }

    @Test("search_files reports sed-compatible line numbers for a CRLF file")
    func searchCRLF() async throws {
        let directory = try ToolsFixFixtures.directory("search-crlf")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("windows.txt")
        try Data("alpha\r\nbeta\r\nNeedle here\r\ngamma\r\nneedle again\r\n".utf8).write(to: file)
        let result = try await NativeAgentTools.execute(
            name: "search_files", argumentsJSON: try ToolsFixFixtures.json(["path": ".", "query": "needle"]),
            workspace: directory.path, fullComputerAccess: true)
        #expect(!result.isError)
        let lines = result.content.components(separatedBy: "\n").filter { $0.contains("windows.txt") }
        #expect(lines.count == 2)
        #expect(lines.first?.hasSuffix("windows.txt:3: Needle here") == true)
        #expect(lines.last?.hasSuffix("windows.txt:5: needle again") == true)
        #expect(!result.content.contains("\r"))
    }
}
