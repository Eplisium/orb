import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/*
 Efficiency regressions for the registered Library. Every test uses a disposable
 SQLite catalog and asset root; no shared store, Keychain or network.

 These pin WASTE removal only. Ordering, reservations and fail-closed validation
 are covered by the LibraryOwnership*, RegisteredLibraryProtocol and Asset* suites
 and must stay green unchanged.
 */

@Suite("Library efficiency", .serialized)
@MainActor
struct LibraryFixEfficiencyTests {
    @Test("The Library view filters and sorts once per body, not once per reader")
    func visibleIsComputedOncePerBody() throws {
        let source = try ORBSourceTree.readOrThrow("LibraryView.swift")
        let start = try #require(source.range(of: "var body: some View {"))
        let end = try #require(source.range(of: "// MARK: Toolbar"))
        let body = String(source[start.upperBound..<end.lowerBound])
        #expect(body.components(separatedBy: "let shown = visible").count == 2)
        #expect(body.contains("toolbar(shown)"))
        #expect(body.contains("content(shown)"))
        #expect(body.contains(".onChange(of: shown.map(\\.id))"))
        // The render builders take the evaluated list instead of re-deriving it.
        #expect(source.contains("private func toolbar(_ shown: [SavedCreation]) -> some View"))
        #expect(source.contains("private func content(_ shown: [SavedCreation]) -> some View"))
        for rederived in ["ForEach(visible)", "visible.isEmpty", "shown: visible.count", "onChange(of: visible"] {
            #expect(!source.contains(rederived), "render path re-derives the list: \(rederived)")
        }
        #expect(source.components(separatedBy: "query.apply(to:").count == 2)
    }
}
