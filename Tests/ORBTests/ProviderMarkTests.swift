import AppKit
import Testing

@testable import ORB

@Suite("Local provider marks")
@MainActor
struct ProviderMarkTests {
    @Test("All bundled marks load, aliases resolve, unknown providers use the fallback")
    func load() throws {
        for key in ProviderMark.assets.keys {
            let icon = try #require(ProviderMark.image(for: key))
            #expect(icon.isValid)
            #expect(icon.size.width > 0)
            #expect(icon.isTemplate)
        }
        #expect(ProviderMark.image(for: "~Anthropic") === ProviderMark.image(for: "anthropic"))
        #expect(ProviderMark.image(for: "../other") == nil)
        #expect(ProviderMark.image(for: "unknown") == nil)
    }
}
