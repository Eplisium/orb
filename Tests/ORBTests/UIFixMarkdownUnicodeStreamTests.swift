import Foundation
import Testing

@testable import ORB

// The streaming Markdown cache keeps its parsed prefix by comparing UTF-8
// bytes. Non-ASCII answers must still render exactly as a full parse does,
// whatever scalar a streamed delta happens to end on.

@Suite("UI fix: Markdown cache with non-ASCII streams")
@MainActor
struct UIFixMarkdownUnicodeStreamTests {
    /// Emoji (ZWJ family, flag, keycap), an em dash, curly quotes, a
    /// decomposed "é", a combining mark that is the first scalar after a
    /// blank line, and a fence holding a blank line.
    private static let answer = [
        "Cafe\u{301} \u{2014} voil\u{E0} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}",
        "",
        "\u{301}Second \u{2018}para\u{2019} with e\u{301} and \u{1F1EF}\u{1F1F5} flags",
        "",
        "```swift",
        "let s = \"nai\u{308}ve \u{2014} \u{1F600}\"",
        "",
        "// blank line inside the fence",
        "```",
        "",
        "- item \u{2014} one",
        "- item 2\u{FE0F}\u{20E3}",
        "",
        "tail e",
    ].joined(separator: "\n")

    @Test("every scalar-by-scalar prefix renders exactly like a full parse")
    func incrementalEqualsFullParse() {
        let cache = MarkdownRenderCache()
        var streamed = String.UnicodeScalarView()
        for scalar in Self.answer.unicodeScalars {
            streamed.append(scalar)
            let content = String(streamed)
            #expect(cache.blocks(for: content) == MarkdownParser.parse(content), "diverged after \(streamed.count) scalars")
        }
        // The base character is already cached; its combining mark arrives alone.
        let completed = Self.answer + "\u{301}"
        #expect(completed.count == Self.answer.count, "the mark joins the last character")
        #expect(cache.blocks(for: completed) == MarkdownParser.parse(completed))
        #expect(cache.stableResetCount == 0, "appending never discards the parsed prefix")
    }

    @Test("a delta that splits a grapheme at the stable boundary keeps the prefix")
    func markAfterStableBoundary() {
        let cache = MarkdownRenderCache()
        let stable = "Stable \u{2014} paragraph \u{1F600}\n\n"
        _ = cache.blocks(for: stable + "e")
        let extended = stable + "e\u{301} more\n\n\u{301}next"
        #expect(cache.blocks(for: extended) == MarkdownParser.parse(extended))
        #expect(cache.stableResetCount == 0)
    }

    @Test("content that changes inside the parsed prefix is parsed afresh")
    func changedPrefixResets() {
        let cache = MarkdownRenderCache()
        _ = cache.blocks(for: "Cafe\u{301} one\n\ntail")
        // Same characters to a canonical comparison, different bytes: the
        // cached UTF-8 offsets no longer apply.
        let recomposed = "Caf\u{E9} one\n\ntail two"
        #expect(cache.blocks(for: recomposed) == MarkdownParser.parse(recomposed))
        #expect(cache.stableResetCount == 1)
        let replaced = "# Other \u{2014} answer\n\nBody"
        #expect(cache.blocks(for: replaced) == MarkdownParser.parse(replaced))
        #expect(cache.stableResetCount == 2)
    }
}
