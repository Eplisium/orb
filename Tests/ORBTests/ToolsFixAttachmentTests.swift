import Foundation
import Testing

@testable import ORBCore

/// Audit B7: the per-file limit may split one multi-byte character, which is
/// repaired by dropping at most three bytes. A file that is not UTF-8 at all
/// is a different case and must be reported as such.
@Suite("ToolsFix: attachment text decoding")
struct ToolsFixAttachmentTests {
    private func file(_ name: String, _ data: Data) throws -> (directory: URL, file: URL) {
        let directory = try ToolsFixFixtures.directory("attachment")
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return (directory, url)
    }

    /// "Café au lait, naïve résumé" in Windows-1252: é is 0xE9, ï is 0xEF.
    private var windows1252: Data {
        var data = Data("Caf".utf8)
        data.append(0xE9)
        data.append(Data(" au lait, na".utf8))
        data.append(0xEF)
        data.append(Data("ve r".utf8))
        data.append(0xE9)
        data.append(Data("sum".utf8))
        data.append(0xE9)
        data.append(Data("\nsecond line of the export\n".utf8))
        return data
    }

    @Test("a UTF-8 file cut inside a character loses only that character")
    func utf8CutMidCharacter() throws {
        let fixture = try file("accents.txt", Data(String(repeating: "é", count: 10).utf8))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let result = AgentAttachmentBuilder.build(urls: [fixture.file], perFileByteLimit: 5, totalByteLimit: 100)
        #expect(result.includedBytes == 4)
        #expect(result.promptSuffix.contains(">\néé\n<"))
        #expect(!result.promptSuffix.contains("\u{FFFD}"))
        #expect(result.warnings == ["accents.txt was truncated at the per-file limit."])
    }

    @Test("a Windows-1252 file keeps its text and is reported as not UTF-8, not as truncated")
    func windows1252File() throws {
        let fixture = try file("export.csv", windows1252)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let result = AgentAttachmentBuilder.build(urls: [fixture.file])
        #expect(result.includedFiles.count == 1)
        #expect(result.includedBytes == windows1252.count)
        #expect(result.promptSuffix.contains("Caf\u{FFFD} au lait, na\u{FFFD}ve r\u{FFFD}sum\u{FFFD}"))
        #expect(result.promptSuffix.contains("second line of the export"))
        #expect(result.warnings.count == 1)
        #expect(result.warnings.first?.contains("export.csv is not valid UTF-8 text") == true)
        #expect(!result.warnings.contains { $0.contains("truncated") })
    }

    @Test("a long non-UTF-8 file is reported as both not UTF-8 and truncated, and finishes quickly")
    func longNonUTF8File() throws {
        var data = Data([0xE9])
        data.append(Data(String(repeating: "plain ascii text ", count: 2_000).utf8))
        let fixture = try file("legacy.txt", data)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let result = AgentAttachmentBuilder.build(urls: [fixture.file], perFileByteLimit: 16_000, totalByteLimit: 40_000)
        #expect(result.includedBytes == 16_000)
        #expect(result.promptSuffix.contains("\u{FFFD}plain ascii text plain ascii text"))
        #expect(result.warnings.contains { $0.contains("legacy.txt is not valid UTF-8 text") })
        #expect(result.warnings.contains { $0 == "legacy.txt was truncated at the per-file limit." })
    }

    @Test("a complete file with a broken final character is not called truncated")
    func brokenTailWithinLimit() throws {
        var data = Data("whole file ".utf8)
        data.append(contentsOf: [0xE2, 0x82]) // first two bytes of "€"
        let fixture = try file("tail.txt", data)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let result = AgentAttachmentBuilder.build(urls: [fixture.file])
        #expect(result.promptSuffix.contains("whole file"))
        #expect(!result.warnings.contains { $0.contains("truncated") })
        #expect(result.warnings.contains { $0.contains("not valid UTF-8 text") })
    }

    @Test("a valid UTF-8 file inside the limits has no warnings")
    func cleanFile() throws {
        let fixture = try file("notes.md", Data("# Notes\ncafé ☕️\n".utf8))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let result = AgentAttachmentBuilder.build(urls: [fixture.file])
        #expect(result.warnings.isEmpty)
        #expect(result.promptSuffix.contains("café ☕️"))
    }
}
