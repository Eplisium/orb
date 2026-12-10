import Foundation
import Testing

@testable import ORB
@testable import ORBCore

// Session search: the filter is debounced, memoized on cheap keys, and a
// streaming reply does not rescan every message on every frame.

@Suite("UI fix: session search cost")
@MainActor
struct UIFixSessionSearchTests {
    private func conversation(_ title: String, _ texts: [String]) -> ChatConversation {
        ChatConversation(
            title: title, modelId: "m", mode: .chat,
            messages: texts.map { ChatMessage(role: "assistant", content: $0, createdAt: Date(timeIntervalSince1970: 100)) },
            createdAt: Date(timeIntervalSince1970: 50))
    }

    private func titles(_ sections: [ConversationListModel.Section]) -> [String] {
        sections.flatMap(\.items).map(\.title)
    }

    @Test("a streaming reply is searched when its run ends, not on every frame")
    func streamingConversationIsNotRescannedPerFrame() {
        let cache = ConversationSectionsCache()
        let other = conversation("Other", ["nothing here"])
        var live = conversation("Live", ["question", ""])
        let running: (UUID) -> Bool = { $0 == live.id }

        #expect(titles(cache.sections([live, other], query: "docker", pinned: [], pinOrder: [], isStreaming: running)).isEmpty)
        for token in ["Use ", "docker ", "compose ", "up"] {
            live.messages[1].content += token
            _ = cache.sections([live, other], query: "docker", pinned: [], pinOrder: [], isStreaming: running)
        }
        #expect(cache.computeCount == 1, "streamed frames reuse the sections")

        // The run ends: the finished reply is searched once and now matches.
        let finished = cache.sections([live, other], query: "docker", pinned: [], pinOrder: [], isStreaming: { _ in false })
        #expect(titles(finished) == ["Live"])
        #expect(cache.computeCount == 2)
        _ = cache.sections([live, other], query: "docker", pinned: [], pinOrder: [], isStreaming: { _ in false })
        #expect(cache.computeCount == 2)
    }

    @Test("while one session streams, the others and the query still invalidate")
    func otherChangesStillRecompute() {
        let cache = ConversationSectionsCache()
        var other = conversation("Other", ["nothing here"])
        var live = conversation("Live", ["question", ""])
        let running: (UUID) -> Bool = { $0 == live.id }
        _ = cache.sections([live, other], query: "docker", pinned: [], pinOrder: [], isStreaming: running)

        other.messages[0].content = "docker compose notes"
        #expect(titles(cache.sections([live, other], query: "docker", pinned: [], pinOrder: [], isStreaming: running)) == ["Other"])
        #expect(cache.computeCount == 2, "a completed message change in another session recomputes")

        live.messages[1].content = "podman"
        #expect(titles(cache.sections([live, other], query: "podman", pinned: [], pinOrder: [], isStreaming: running)) == ["Live"])
        #expect(cache.computeCount == 3, "a new query searches the streaming text as it stands")

        // A new message in the streaming session (count change) recomputes.
        live.messages.append(ChatMessage(role: "assistant", content: "", createdAt: Date(timeIntervalSince1970: 100)))
        _ = cache.sections([live, other], query: "podman", pinned: [], pinOrder: [], isStreaming: running)
        #expect(cache.computeCount == 4)
    }

    @Test("an edit that keeps the character count but changes the bytes is seen")
    func byteLengthDetectsSameCountEdit() {
        let cache = ConversationSectionsCache()
        var chat = conversation("Menu", ["cafe"])
        #expect(titles(cache.sections([chat], query: "caf\u{E9}", pinned: [], pinOrder: [])).isEmpty)
        chat.messages[0].content = "caf\u{E9}"
        #expect(titles(cache.sections([chat], query: "caf\u{E9}", pinned: [], pinOrder: [])) == ["Menu"])
        #expect(cache.computeCount == 2)
    }

    @Test("typing is applied once, after a pause; the intermediate text never filters")
    func debounced() async throws {
        let search = SessionSearchQuery(delay: .milliseconds(40))
        let recorder = ObservationRecorder({ search.applied })
        search.update("d")
        search.update("do")
        search.update("doc")
        #expect(search.applied == "" && search.isPending)

        let deadline = ContinuousClock.now + .seconds(20)
        while search.applied != "doc", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(search.applied == "doc")
        #expect(!search.isPending)
        #expect(recorder.changeCount == 1, "\"d\" and \"do\" were never applied")
        recorder.cancel()
    }

    @Test("clearing applies at once and drops the pending text")
    func clearingIsImmediate() async throws {
        let search = SessionSearchQuery(delay: .milliseconds(1))
        search.update("doc")
        let deadline = ContinuousClock.now + .seconds(20)
        while search.applied != "doc", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(search.applied == "doc")

        let slow = SessionSearchQuery(delay: .seconds(3_600))
        slow.update("doc")
        #expect(slow.applied == "" && slow.isPending)
        slow.update("   ")
        #expect(!slow.isPending, "the pending text is dropped")

        search.update("docker")
        #expect(search.isPending)
        search.update("")
        #expect(search.applied == "" && !search.isPending)
        // Retyping the applied text has nothing to wait for.
        search.update("")
        #expect(!search.isPending)
    }

    @Test("the screen filters on the applied query and skips the scan with no selection")
    func screenWiring() throws {
        let screen = try ORBSourceTree.readOrThrow("ConversationScreen.swift")
        #expect(screen.contains("guard !selectedSessionIDs.isEmpty else { return }"))
        #expect(screen.contains("query: sessionSearch.applied"))
        #expect(!screen.contains("ConversationListModel.filter("), "the screen reads the memoized sections, never a second scan")
        #expect(SessionSearchQuery.debounce == .milliseconds(150))
    }
}
