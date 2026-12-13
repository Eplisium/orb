import Foundation
import Testing

@testable import ORB
@testable import ORBCore

@Suite("Interrupted tool history")
@MainActor
struct InterruptedToolUndoTests {
    @Test("Undo after live output but before the tool result preserves an interrupted card")
    func undoDuringExecution() async throws {
        let arguments = #"{"command":"make"}"#
        let fragment = OpenRouterStreamEvent.toolCallFragment(
            choiceIndex: 0, toolIndex: 0, id: "live", type: "function", name: "run_command", arguments: arguments)
        let client = WaveScriptedClient([.init(events: [fragment, .finishReason(choiceIndex: 0, reason: "tool_calls"), .done])])
        let store = CountingConversationStore()
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" }, usageLedger: UsageLedger(recordEvent: { _ in }))
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer {
            service.stopStreaming()
            release.finish()
        }
        service.agentToolExecutor = { _ in
            ToolOutputRelay.current?("partial output")
            for await _ in gate { break }
            return .init(content: "final result", isError: false)
        }
        await service.sendAgentMessage("go", modelId: "test/model", workspace: FileManager.default.temporaryDirectory.path, fullComputerAccess: true)
        _ = await waitForObservation { service.approvalPresenter.queue.current != nil }
        let request = try #require(service.approvalPresenter.queue.current)
        service.approvalPresenter.decide(request.id, .approved)
        _ = await waitForObservation { service.activeConversation?.messages.last?.toolCalls?.first?.result == "partial output" }
        let conversation = try #require(service.activeConversation)
        let live = try #require(conversation.messages.last?.toolCalls?.first)
        try #require(live.isExecuting && live.result == "partial output")

        let snapshot = try #require(service.deleteConversationsUndoable(ids: [conversation.id]))
        service.restore(snapshot)
        release.finish()
        try await waitUntilIdle(service)

        let message = try #require(service.activeConversation?.messages.last)
        #expect(message.status == .interrupted)
        let restored = try #require(message.toolCalls?.first)
        #expect(!restored.isExecuting)
        #expect(restored.isInterrupted)
        #expect(restored.id == live.id)
        #expect(restored.name == live.name)
        #expect(restored.arguments == arguments)
        #expect(restored.argumentsSummary == live.argumentsSummary)
        #expect(restored.result == "partial output")
        let saved = try #require(store.records[conversation.id]?.conversation.messages.last?.toolCalls)
        let decoded = try JSONDecoder().decode([ToolCallDisplay].self, from: JSONEncoder().encode(saved))
        let timeline = ToolTimeline(decoded)
        #expect(timeline.groups.isEmpty)
        #expect(timeline.current.isEmpty)
        #expect(timeline.unresolved.isEmpty)
        #expect(timeline.interrupted == [restored])
    }

    @Test("Legacy completed calls remain completed alongside interrupted calls")
    func legacyCall() throws {
        let data = Data(#"{"id":"done","name":"run_command","arguments_summary":"make","result":"ok"}"#.utf8)
        let done = try JSONDecoder().decode(ToolCallDisplay.self, from: data)
        #expect(!done.isInterrupted)
        let live = ToolCallDisplay(id: "started", name: done.name, argumentsSummary: "make", isExecuting: true)
        let message = ChatMessage(role: "assistant", content: "", toolCalls: [done, live], status: .streaming)
        let settled = ChatService.settled(ChatConversation(modelId: "test/model", mode: .agent, messages: [message]))
        let timeline = ToolTimeline(try #require(settled.messages.first?.toolCalls))
        #expect(timeline.groups.map(\.calls) == [[done]])
        #expect(timeline.interrupted.map(\.id) == [live.id])
    }
}
