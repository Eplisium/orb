import Foundation
import Testing

@testable import ORB
@testable import ORBCore

// The palette index the shell really builds (`PaletteIndex.make`), not a
// hand-assembled one: catalog search, last-activity recency and Copy Model ID
// only work when the live sources are passed through.

private func uiFixPaletteModel(_ id: String, _ name: String) -> ModelInfo {
    ModelInfo(
        id: id, canonicalSlug: nil, huggingFaceId: nil, name: name, created: nil,
        description: nil, contextLength: 128_000, architecture: nil, pricing: nil,
        topProvider: nil, supportedParameters: [], reasoning: nil, knowledgeCutoff: nil,
        expirationDate: nil, supportedVoices: nil, benchmarks: nil, perRequestLimits: nil,
        defaultParameters: nil
    )
}

@Suite("UI fix: command palette wiring")
struct UIFixPaletteWiringTests {
    private let catalog = [
        uiFixPaletteModel("anthropic/claude-fav", "Claude Favourite"),
        uiFixPaletteModel("anthropic/claude-sonnet", "Claude Sonnet"),
        uiFixPaletteModel("openai/gpt-4o", "GPT-4o"),
    ]

    private func conversations() -> [ChatConversation] {
        let continued = ChatConversation(
            title: "Old but active", modelId: "m", mode: .chat,
            messages: [ChatMessage(role: "user", content: "hi", createdAt: Date(timeIntervalSince1970: 10_000))],
            createdAt: Date(timeIntervalSince1970: 0))
        let idle = ChatConversation(title: "Newer, idle", modelId: "m", mode: .agent, createdAt: Date(timeIntervalSince1970: 5_000))
        return [idle, continued]
    }

    private func index(focused: String? = nil) -> PaletteIndex {
        PaletteIndex.make(
            catalog: catalog, favoriteIDs: ["anthropic/claude-fav"], conversations: conversations(),
            focusedModelID: focused)
    }

    @Test("Typing finds a model that is not a favourite; favourites still lead")
    func wholeCatalogIsSearched() {
        let gpt = index().results(query: "gpt").first { $0.group == .models }?.items ?? []
        #expect(gpt.map(\.action) == [.selectModel("openai/gpt-4o")])
        let claude = index().results(query: "claude").first { $0.group == .models }?.items ?? []
        #expect(claude.map(\.subtitle) == ["anthropic/claude-fav", "anthropic/claude-sonnet"])
        let empty = index().results(query: "").first { $0.group == .models }?.items ?? []
        #expect(empty.map(\.subtitle) == ["anthropic/claude-fav"], "an empty query lists favourites only")
    }

    @Test("A repeated catalog id yields one row")
    func duplicateCatalogIDs() {
        let doubled = PaletteIndex.make(
            catalog: catalog + [uiFixPaletteModel("openai/gpt-4o", "GPT-4o")], favoriteIDs: [], conversations: [],
            focusedModelID: nil)
        #expect(doubled.catalogModels.map(\.id) == catalog.map(\.id))
    }

    @Test("Recent conversations sort by each conversation's newest message")
    func recencyUsesLastActivity() {
        let made = index()
        #expect(made.conversations.first { $0.title == "Old but active" }?.lastActivityAt == Date(timeIntervalSince1970: 10_000))
        let recent = made.results(query: "").first { $0.group == .conversations }?.items ?? []
        #expect(recent.map(\.title) == ["Old but active", "Newer, idle"])
        if case .openConversation(_, let mode)? = recent.last?.action { #expect(mode == .agent) } else { Issue.record("wrong action") }
    }

    @Test("Copy Model ID is offered for the browser's selected model only")
    func copyModelID() {
        let focused = index(focused: "openai/gpt-4o").results(query: "").first { $0.group == .actions }?.items ?? []
        #expect(focused.first { $0.id == "act.copyModelID" }?.action == .copyModelID("openai/gpt-4o"))
        let none = index().results(query: "").first { $0.group == .actions }?.items ?? []
        #expect(!none.contains { $0.id == "act.copyModelID" })
    }

    @Test("The shell builds its palette index through PaletteIndex.make with the live sources")
    func shellUsesTheFactory() throws {
        let source = try ORBSourceTree.readOrThrow("ContentView.swift")
        #expect(source.contains("PaletteIndex.make("))
        #expect(source.contains("focusedModelID: shell.focusedModelID"))
        #expect(!source.contains("PaletteIndex(favoriteModels:"), "a hand-built index drops the catalog, recency and focus")
    }
}

@Suite("UI fix: command palette search cost")
struct UIFixPaletteSearchTests {
    @Test("Scores are unchanged by folding the query once")
    func pinnedScores() throws {
        let cases: [(query: String, text: String, expected: Double)] = [
            ("chat", "Chat", 1000.0),
            ("chat", "Chat history", 798.8),
            ("chat", "New Chat", 597.2),
            ("hat", "New Chat", 396.7),
            ("ts", "Test Suite", 113.5),
            ("CLAUDE", "anthropic/claude-sonnet", 592.7),
        ]
        for item in cases {
            let score = try #require(FuzzyMatcher.score(query: item.query, in: item.text))
            #expect(abs(score - item.expected) < 0.000_001, "\(item.query) in \(item.text): \(score)")
            #expect(FuzzyMatcher.score(folded: FuzzyMatcher.fold(item.query), in: item.text) == score)
        }
    }

    @Test("No match and empty query behave as before")
    func edges() {
        #expect(FuzzyMatcher.score(query: "tset", in: "Test Suite") == nil)
        #expect(FuzzyMatcher.score(query: "longer than text", in: "short") == nil)
        #expect(FuzzyMatcher.score(query: "", in: "") == 0)
        #expect(FuzzyMatcher.score(folded: [], in: "Anything") == 0)
    }

    @Test("The palette ranks once per query and index, not once per read")
    @MainActor
    func memoized() {
        let memo = PaletteResultsMemo()
        var index = PaletteIndex(
            favoriteModels: [], conversations: [],
            catalogModels: (0..<50).map { PaletteModel(id: "p/model-\($0)", name: "Model \($0)") })
        let first = memo.results(for: index, query: "model-4")
        #expect(memo.results(for: index, query: "model-4") == first)
        #expect(memo.results(for: index, query: "model-4") == index.results(query: "model-4"))
        #expect(memo.searchCount == 1, "three reads in one render cost one search")
        #expect(memo.results(for: index, query: "model-41").first?.items.first?.subtitle == "p/model-41")
        #expect(memo.searchCount == 2)
        index.canLock = true
        _ = memo.results(for: index, query: "model-41")
        #expect(memo.searchCount == 3, "a changed index is searched again")
    }
}
