import AppKit
import Foundation
import SwiftUI
import Testing

@testable import ORB
@testable import ORBCore

// Shared fixtures for the Wave 1 chat-core behaviors: MCP policy wiring,
// incremental persistence, model switching, wire-history hygiene.

actor WaveScriptedClient: TimedOpenRouterStreaming {
    struct Script: Sendable {
        var events: [OpenRouterStreamEvent]
        var delay: Duration = .zero
    }
    private var scripts: [Script]
    private(set) var requests: [OpenRouterRequest] = []

    init(_ scripts: [Script]) { self.scripts = scripts }

    func stream(_ request: OpenRouterRequest) async throws -> AsyncThrowingStream<OpenRouterStreamEvent, Error> {
        let timed = try await timedStream(request)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await item in timed { continuation.yield(item.event) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func timedStream(_ request: OpenRouterRequest) async throws -> AsyncThrowingStream<TimedStreamEvent<OpenRouterStreamEvent>, Error> {
        requests.append(request)
        let script = scripts.isEmpty ? Script(events: [.contentDelta(choiceIndex: 0, text: "ok"), .done]) : scripts.removeFirst()
        return AsyncThrowingStream { continuation in
            let task = Task {
                for event in script.events {
                    if script.delay != .zero { try await Task.sleep(for: script.delay) }
                    try Task.checkCancellation()
                    continuation.yield(.init(event: event, arrivedAt: Date()))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private enum CountingStoreError: LocalizedError {
    case remove(String)

    var errorDescription: String? {
        switch self {
        case .remove(let reason): return reason
        }
    }
}

/// Distinguishes full rewrites from incremental saves.
@MainActor
final class CountingConversationStore: ConversationStore {
    var records: [UUID: StoredConversation] = [:]
    var fullSaves = 0
    var metaSaves = 0
    var messageSaves: [Set<UUID>] = []

    func loadRecords() throws -> [StoredConversation] { Array(records.values) }
    var saveError: String?
    func saveRecord(_ record: StoredConversation) throws {
        if let saveError { throw CountingStoreError.remove(saveError) }
        fullSaves += 1
        records[record.conversation.id] = record
    }
    func saveConversationMeta(_ record: StoredConversation) throws {
        metaSaves += 1
        var existing = records[record.conversation.id] ?? record
        let messages = existing.conversation.messages
        existing = record
        existing.conversation.messages = messages
        records[record.conversation.id] = existing
    }
    func saveMessages(_ messageIDs: Set<UUID>, of record: StoredConversation) throws {
        messageSaves.append(messageIDs)
        var existing = records[record.conversation.id] ?? record
        for message in record.conversation.messages where messageIDs.contains(message.id) {
            if let index = existing.conversation.messages.firstIndex(where: { $0.id == message.id }) {
                existing.conversation.messages[index] = message
            } else {
                existing.conversation.messages.append(message)
            }
        }
        records[record.conversation.id] = existing
    }
    /// Set to make removals fail, for edit-commit failure tests.
    var removeError: String?
    func removeConversation(_ id: UUID) throws {
        if let removeError { throw CountingStoreError.remove(removeError) }
        records[id] = nil
    }
    func removeMessage(_ id: UUID) throws {
        if let removeError { throw CountingStoreError.remove(removeError) }
        for key in records.keys { records[key]?.conversation.messages.removeAll { $0.id == id } }
    }
    func recoverInterruptedRecords() throws {}
}

@MainActor
func waitUntilIdle(_ service: ChatService) async throws {
    for _ in 0..<1_000 where service.isStreaming { try await Task.sleep(for: .milliseconds(2)) }
    #expect(!service.isStreaming)
}

private let workspace = FileManager.default.temporaryDirectory.path

// MARK: - Item 1: MCP tools reach the Agent

@Suite("Wave1: Agent MCP policy")
@MainActor
struct AgentMCPPolicyTests {
    private let servers = [
        MCPServerConfig(name: "File System", command: "true"),
        MCPServerConfig(name: "off", command: "true", isEnabled: false),
    ]

    @Test("agentSession approves enabled servers by collision-free identity, only with computer access")
    func policyFromConfigs() {
        let full = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: servers)
        #expect(full.approvedMCPServers == [MCPToolNaming.serverKey("File System")])
        #expect(full.allowsDefinition(name: MCPToolNaming.qualify(server: "File System", tool: "read")))
        #expect(!full.allowsDefinition(name: "mcp__off__read"))
        let webOnly = ToolPolicy.agentSession(fullComputerAccess: false, mcpServers: servers)
        #expect(webOnly.approvedMCPServers.isEmpty)
        #expect(!webOnly.allowsDefinition(name: MCPToolNaming.qualify(server: "File System", tool: "read")))
    }

    @Test("sendAgentMessage passes a policy populated from MCP settings into the run")
    func serviceWiresPolicy() async throws {
        let client = WaveScriptedClient([])
        let service = ChatService(
            client: client, store: CountingConversationStore(), apiKeyProvider: { "fixture" },
            mcpServerProvider: { servers }
        )
        await service.sendAgentMessage("hi", modelId: "test/model", workspace: workspace, fullComputerAccess: true)
        try await waitUntilIdle(service)
        #expect(service.lastAgentPolicy?.approvedMCPServers == [MCPToolNaming.serverKey("File System")])
        #expect(service.lastAgentPolicy?.capabilities.contains(.mcp) == true)
    }
}

// MARK: - Item 2: incremental streaming persistence

@Suite("Wave1: incremental persistence")
@MainActor
struct IncrementalPersistenceTests {
    @Test("streaming checkpoints upsert only the assistant row, never rewrite the conversation")
    func checkpointsAreIncremental() async throws {
        let store = CountingConversationStore()
        let client = WaveScriptedClient([
            .init(
                events: [
                    .contentDelta(choiceIndex: 0, text: "one "),
                    .contentDelta(choiceIndex: 0, text: "two "),
                    .contentDelta(choiceIndex: 0, text: "three"), .done,
                ], delay: .milliseconds(20))
        ])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        service.sendMessage("hello", modelId: "test/model")
        let assistantID = try #require(service.activeConversation?.messages.last?.id)
        let userID = try #require(service.activeConversation?.messages.first?.id)
        let fullBefore = store.fullSaves
        // Start writes just the two new rows (CORE-4)…
        #expect(store.messageSaves.first == [userID, assistantID])
        for _ in 0..<500 where store.messageSaves.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(store.fullSaves == fullBefore, "no full rewrite while streaming")
        // …and every checkpoint after it only the assistant row.
        #expect(store.messageSaves.dropFirst().allSatisfy { $0 == [assistantID] })
        try await waitUntilIdle(service)
        // The terminal transition is incremental too: no full rewrite at all.
        #expect(store.fullSaves == fullBefore)
        #expect(store.messageSaves.dropFirst().allSatisfy { $0 == [assistantID] })
        #expect(store.records.values.first?.conversation.messages.last?.content == "one two three")
    }

    @Test("Agent checkpoints include the tool rows inserted during the run")
    func agentCheckpointsIncludeToolRows() async throws {
        let store = CountingConversationStore()
        let client = WaveScriptedClient([
            .init(events: [
                .toolCallFragment(choiceIndex: 0, toolIndex: 0, id: "c1", type: "function", name: "unknown_tool", arguments: "{}"),
                .finishReason(choiceIndex: 0, reason: "tool_calls"), .done,
            ]),
            .init(events: [.contentDelta(choiceIndex: 0, text: "done"), .done], delay: .milliseconds(5)),
        ])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        await service.sendAgentMessage("go", modelId: "test/model", workspace: workspace, fullComputerAccess: false)
        try await waitUntilIdle(service)
        let toolID = try #require(service.activeConversation?.messages.first(where: { $0.role == "tool" })?.id)
        #expect(store.messageSaves.contains { $0.contains(toolID) })
    }

    @Test("system prompt edits are debounced to one meta save")
    func systemPromptDebounced() async throws {
        let store = CountingConversationStore()
        let service = ChatService(client: WaveScriptedClient([]), store: store, apiKeyProvider: { "fixture" })
        let conversation = service.newConversation(modelId: "test/model", mode: .chat)
        let fullBefore = store.fullSaves
        var prompt = ""
        for character in "Be concise." {
            prompt.append(character)
            service.updateSystemPrompt(prompt, for: conversation)
        }
        #expect(store.fullSaves == fullBefore)
        #expect(store.metaSaves == 0)
        #expect(service.activeConversation?.systemPrompt == "Be concise.")
        service.flushPendingEdits()
        #expect(store.metaSaves == 1)
        #expect(store.records[conversation.id]?.conversation.systemPrompt == "Be concise.")
        service.flushPendingEdits()
        #expect(store.metaSaves == 1, "flush is idempotent")
    }

    @Test("a debounced prompt save lands after the delay")
    func systemPromptSavesAfterDelay() async throws {
        let store = CountingConversationStore()
        let service = ChatService(client: WaveScriptedClient([]), store: store, apiKeyProvider: { "fixture" })
        let conversation = service.newConversation(modelId: "test/model", mode: .chat)
        service.updateSystemPrompt("x", for: conversation)
        for _ in 0..<1_000 where store.metaSaves == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.metaSaves == 1)
    }

    @Test("SQLite incremental save updates one row and leaves the others intact")
    func databaseIncrementalSave() throws {
        let database = DatabaseManager()
        let store = DatabaseConversationStore(database: database)
        var conversation = ChatConversation(modelId: "test/model", mode: .chat)
        conversation.messages = [
            ChatMessage(role: "user", content: "a"),
            ChatMessage(role: "assistant", content: "b"),
            ChatMessage(role: "user", content: "c"),
        ]
        try store.saveRecord(.init(conversation: conversation, agentHistory: []))
        conversation.messages[1].content = "b-updated"
        conversation.title = "Renamed"
        try store.saveMessages([conversation.messages[1].id], of: .init(conversation: conversation, agentHistory: []))
        let loaded = try #require(try store.loadRecords().first { $0.conversation.id == conversation.id })
        #expect(loaded.conversation.messages.map(\.content) == ["a", "b-updated", "c"])
        #expect(loaded.conversation.title == "Renamed")
        conversation.systemPrompt = "meta only"
        try store.saveConversationMeta(.init(conversation: conversation, agentHistory: []))
        let reloaded = try #require(try store.loadRecords().first { $0.conversation.id == conversation.id })
        #expect(reloaded.conversation.systemPrompt == "meta only")
        #expect(reloaded.conversation.messages.count == 3)
    }
}

// MARK: - Item 3: switching model keeps the conversation

@Suite("Wave1: model switch mid-conversation")
@MainActor
struct ModelSwitchTests {
    @Test("Chat: a second send with a different model continues the same conversation", arguments: [PlaygroundMode.chat, .agent])
    func switchKeepsConversation(mode: PlaygroundMode) async throws {
        let store = CountingConversationStore()
        let client = WaveScriptedClient([])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        func send(_ text: String, _ model: String) async throws {
            if mode == .chat {
                service.sendMessage(text, modelId: model)
            } else {
                await service.sendAgentMessage(text, modelId: model, workspace: workspace, fullComputerAccess: false)
            }
            try await waitUntilIdle(service)
        }
        try await send("one", "test/a")
        let firstID = try #require(service.activeConversation?.id)
        try await send("two", "test/b")
        #expect(service.activeConversation?.id == firstID)
        let modeCount: Int = service.conversations.filter { $0.mode == mode }.count
        #expect(modeCount == 1)
        #expect(service.activeConversation?.messages.count == 4)
        #expect(service.activeConversation?.modelId == "test/b")
        #expect(store.records[firstID]?.conversation.modelId == "test/b")
        let lastRequest = await client.requests.last
        #expect(lastRequest?.model == "test/b")
        #expect(lastRequest?.messages.contains { $0.role == "user" && $0.content == "one" } == true)
    }

    @Test("switchModel persists without touching messages and is refused while running")
    func explicitSwitch() async throws {
        let store = CountingConversationStore()
        let service = ChatService(
            client: WaveScriptedClient([.init(events: [.contentDelta(choiceIndex: 0, text: "x"), .done], delay: .milliseconds(30))]), store: store,
            apiKeyProvider: { "fixture" })
        let conversation = service.newConversation(modelId: "test/a", mode: .chat)
        service.switchModel("test/b", for: conversation.id)
        #expect(service.activeConversation?.modelId == "test/b")
        #expect(store.records[conversation.id]?.conversation.modelId == "test/b")
        service.sendMessage("hi", modelId: "test/b")
        service.switchModel("test/c", for: conversation.id)
        #expect(service.activeConversation?.modelId == "test/b")
        try await waitUntilIdle(service)
    }
}

// MARK: - Item 4: failed/empty assistant turns stay off the wire

@Suite("Wave1: wire history hygiene")
@MainActor
struct WireHistoryTests {
    @Test("failed and empty assistant rows are not replayed to the API")
    func failedTurnsFiltered() async throws {
        let client = WaveScriptedClient([
            .init(events: [.done]), // empty → failed placeholder
            .init(events: [
                .contentDelta(choiceIndex: 0, text: "partial"),
                .apiError(OpenRouterAPIError(code: 500, message: "died", errorType: nil, providerName: nil)),
            ]),
            .init(events: [.contentDelta(choiceIndex: 0, text: "good"), .done]),
            .init(events: [.contentDelta(choiceIndex: 0, text: "final"), .done]),
        ])
        let service = ChatService(client: client, store: CountingConversationStore(), apiKeyProvider: { "fixture" })
        for text in ["q1", "q2", "q3", "q4"] {
            service.sendMessage(text, modelId: "test/model")
            try await waitUntilIdle(service)
        }
        let wire = try #require(await client.requests.last?.messages)
        let assistants = wire.filter { $0.role == "assistant" }
        #expect(assistants.map(\.content) == ["good"])
        let userContents = wire.filter { $0.role == "user" }.map(\.content)
        #expect(userContents == ["q1", "q2", "q3", "q4"])
        // Display rows are untouched.
        #expect(service.activeConversation?.messages.count == 8)
    }

    @Test("wireHistory keeps users and non-empty successful assistants only")
    func pureFilter() {
        let messages = [
            ChatMessage(role: "user", content: "a"),
            ChatMessage(role: "assistant", content: "  ", status: .complete),
            ChatMessage(role: "assistant", content: "x", status: .failed),
            ChatMessage(role: "tool", content: "t"),
            ChatMessage(role: "assistant", content: "ok", status: .truncated),
            ChatMessage(role: "user", content: "b"),
            ChatMessage(role: "assistant", content: "stopped", status: .interrupted),
            // An orphan (its question was deleted) is not replayed (CHAT-10).
            ChatMessage(role: "assistant", content: "orphan", status: .complete),
        ]
        #expect(ChatService.wireHistory(messages).map(\.content) == ["a", "ok", "b", "stopped"])
    }
}

// MARK: - Item 5: approvals carry the full arguments

private actor SummaryBox {
    var summaries: [String] = []
    func add(_ value: String) { summaries.append(value) }
}

@Suite("Wave1: approval arguments")
struct ApprovalArgumentsTests {
    @Test("the approval request receives the complete arguments, not a 300-char prefix")
    func fullArguments() async throws {
        let box = SummaryBox()
        let approvals = ApprovalCoordinator()
        await approvals.setHandler { request in
            await box.add(request.summary)
            return .denied
        }
        let command = "echo " + String(repeating: "z", count: 1_000)
        let arguments = "{\"command\":\"\(command)\"}"
        let client = WaveScriptedClient([
            .init(events: [
                .toolCallFragment(choiceIndex: 0, toolIndex: 0, id: "c", type: "function", name: "run_command", arguments: arguments),
                .finishReason(choiceIndex: 0, reason: "tool_calls"), .done,
            ]),
            .init(events: [.contentDelta(choiceIndex: 0, text: "ok"), .done]),
        ])
        _ = try await NativeAgentRunner.run(
            prompt: "go", modelId: "test/model", apiKey: "fixture", workspace: workspace,
            fullComputerAccess: false, history: [], client: client,
            toolExecutor: { _ in .init(content: "never", isError: true) },
            policy: .projectBuild, approvals: approvals, onEvent: { _ in }
        )
        let summary = try #require(await box.summaries.first)
        #expect(summary.count >= command.count)
        #expect(ApprovalPresentation.make(toolName: "run_command", server: nil, summary: summary).primary == command)
    }
}

// MARK: - Item 6: attachment parts build off-main and fail without side effects

@Suite("Wave1: attachment build")
struct AttachmentBuildTests {
    @Test("buildParts encodes off the main actor and throws for unreadable files")
    func buildParts() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wave1-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let draft = ChatAttachmentDraft(url: url, kind: .file(mimeType: "text/plain"), byteCount: 5)
        let parts = try await ChatAttachmentBuilder.buildParts(for: [draft])
        #expect(parts.count == 1)
        let missing = ChatAttachmentDraft(url: url.appendingPathExtension("gone"), kind: .file(mimeType: "text/plain"), byteCount: 5)
        await #expect(throws: (any Error).self) { try await ChatAttachmentBuilder.buildParts(for: [draft, missing]) }
    }
}

// MARK: - Item 7: render/perf hygiene

@Suite("Wave1: perf")
@MainActor
struct PlaygroundPerfTests {
    private func row(_ message: ChatMessage, streaming: Bool = false, onDelete: (() -> Void)? = {}) -> PlaygroundMessageView {
        PlaygroundMessageView(message: message, isStreaming: streaming, assistantName: "A", accent: .blue, onDelete: onDelete)
    }

    @Test("message rows compare by content, ignoring fresh closure identity")
    func rowEquality() {
        let message = ChatMessage(role: "assistant", content: "hi")
        #expect(row(message) == row(message))
        var changed = message; changed.content = "hi!"
        #expect(row(message) != row(changed))
        #expect(row(message) != row(message, streaming: true))
        #expect(row(message) != row(message, onDelete: nil))
    }

    @Test("sidebar sections recompute only when inputs change")
    func sectionsMemoized() {
        let cache = ConversationSectionsCache()
        var conversation = ChatConversation(modelId: "m", mode: .chat)
        conversation.messages.append(ChatMessage(role: "assistant", content: ""))
        _ = cache.sections([conversation], query: "", pinned: [], pinOrder: [])
        conversation.messages[0].content = "token"
        _ = cache.sections([conversation], query: "", pinned: [], pinOrder: [])
        #expect(cache.computeCount == 1, "streaming text does not affect sections without a query")
        conversation.title = "New"
        let sections = cache.sections([conversation], query: "", pinned: [], pinOrder: [])
        #expect(cache.computeCount == 2)
        #expect(sections.first?.items.first?.title == "New")
        _ = cache.sections([conversation], query: "tok", pinned: [], pinOrder: [])
        conversation.messages[0].content = "tokens"
        _ = cache.sections([conversation], query: "tok", pinned: [], pinOrder: [])
        #expect(cache.computeCount == 4, "with a query, message changes recompute")
        // A new message moves the session's last activity (CHAT-8): recompute.
        conversation.messages.append(ChatMessage(role: "user", content: "more", createdAt: Date().addingTimeInterval(60)))
        _ = cache.sections([conversation], query: "tok", pinned: [], pinOrder: [])
        _ = cache.sections([conversation], query: "", pinned: [], pinOrder: [])
        #expect(cache.computeCount == 6)
    }

    @Test("a service loads only its own mode's conversations")
    func loadByMode() throws {
        let store = CountingConversationStore()
        let chat = ChatConversation(modelId: "m", mode: .chat)
        let agent = ChatConversation(modelId: "m", mode: .agent)
        try store.saveRecord(.init(conversation: chat, agentHistory: []))
        try store.saveRecord(.init(conversation: agent, agentHistory: []))
        let service = ChatService(client: WaveScriptedClient([]), store: store, apiKeyProvider: { nil }, loadMode: .agent)
        #expect(service.conversations.map(\.id) == [agent.id])

        let database = DatabaseManager()
        let dbStore = DatabaseConversationStore(database: database)
        try dbStore.saveRecord(.init(conversation: chat, agentHistory: []))
        try dbStore.saveRecord(.init(conversation: agent, agentHistory: []))
        #expect(try dbStore.loadRecords(mode: .chat).map(\.conversation.id).contains(chat.id))
        #expect(!(try dbStore.loadRecords(mode: .chat).map(\.conversation.id).contains(agent.id)))
    }
}

// MARK: - Items 8/9/14: timestamps, per-message usage, unified export

@Suite("Wave1: message metadata and export")
@MainActor
struct MessageMetadataTests {
    @Test("createdAt survives a rewrite; usage round-trips through SQLite")
    func persistence() throws {
        let database = DatabaseManager()
        let store = DatabaseConversationStore(database: database)
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        var conversation = ChatConversation(modelId: "m", mode: .chat)
        let usage = MessageUsage(promptTokens: 10, completionTokens: 20, totalTokens: 30, cost: 0.002, tokensPerSecond: 40)
        conversation.messages = [
            ChatMessage(role: "user", content: "q", createdAt: created),
            ChatMessage(role: "assistant", content: "a", createdAt: created.addingTimeInterval(5), usage: usage),
        ]
        try store.saveRecord(.init(conversation: conversation, agentHistory: []))
        try store.saveRecord(.init(conversation: conversation, agentHistory: []))
        let loaded = try #require(try store.loadRecords().first { $0.conversation.id == conversation.id })
        #expect(loaded.conversation.messages.map(\.createdAt) == [created, created.addingTimeInterval(5)])
        #expect(loaded.conversation.messages[1].usage == usage)
    }

    @Test("usage from the stream is stored on the assistant message")
    func usageStored() async throws {
        let usage = ChatUsage(promptTokens: 5, completionTokens: 7, totalTokens: 12, cost: 0.01)
        let client = WaveScriptedClient([.init(events: [.contentDelta(choiceIndex: 0, text: "hi"), .usage(usage), .done])])
        let service = ChatService(client: client, store: CountingConversationStore(), apiKeyProvider: { "fixture" })
        service.sendMessage("q", modelId: "test/model")
        try await waitUntilIdle(service)
        let stored = try #require(service.activeConversation?.messages.last?.usage)
        #expect(stored.totalTokens == 12)
        #expect(stored.cost == 0.01)
        #expect(stored.tokensPerSecond != nil)
        #expect(stored.summary.contains("12 tokens"))
    }

    @Test("exports include timestamps, reasoning, tool calls, and usage")
    func exportContents() throws {
        var conversation = ChatConversation(modelId: "m", mode: .agent)
        conversation.title = "T"
        conversation.messages = [
            ChatMessage(role: "user", content: "q"),
            ChatMessage(
                role: "assistant", content: "a",
                toolCalls: [ToolCallDisplay(id: "1", name: "read_file", argumentsSummary: "{}", arguments: "{\"path\":\"x\"}", result: "data")],
                reasoning: "think", reasoningDuration: 1.5,
                usage: MessageUsage(totalTokens: 30, cost: 0.002)),
        ]
        let md = ConversationExporter.markdown(conversation)
        #expect(md.contains("Reasoning (1.5s)"))
        #expect(md.contains("`read_file`"))
        #expect(md.contains("\"path\":\"x\""))
        #expect(md.contains("30 tokens"))
        let json = try JSONSerialization.jsonObject(with: ConversationExporter.json(conversation)) as? [String: Any]
        let messages = try #require(json?["messages"] as? [[String: Any]])
        #expect(messages[0]["createdAt"] is String)
        #expect(messages[1]["reasoning"] as? String == "think")
        #expect((messages[1]["toolCalls"] as? [[String: Any]])?.first?["result"] as? String == "data")
        #expect((messages[1]["usage"] as? [String: Any])?["totalTokens"] as? Int == 30)
    }
}

// MARK: - Item 10: non-destructive edit & resend

@Suite("Wave1: edit and resend")
@MainActor
struct EditResendTests {
    @Test("an edit starts without removing anything and carries the original attachments")
    func beginsWithoutTruncating() async throws {
        let store = CountingConversationStore()
        let service = ChatService(client: WaveScriptedClient([]), store: store, apiKeyProvider: { "fixture" })
        let image = MessageContentPart.image(url: "data:image/png;base64,AA==")
        service.sendMessage("look", modelId: "test/model", parts: [image])
        try await waitUntilIdle(service)
        service.sendMessage("more", modelId: "test/model")
        try await waitUntilIdle(service)
        let conversation = try #require(service.activeConversation)
        #expect(conversation.messages.count == 4)

        let edit = try #require(service.beginEdit(from: conversation.messages[0].id, in: conversation.id))
        #expect(edit.text == "look")
        #expect(edit.parts == [image])
        // Starting the edit changes nothing: every message is still there,
        // in memory and in the store.
        #expect(service.messagesReplaced(by: edit)?.count == 4)
        #expect(service.activeConversation?.messages.count == 4)
        #expect(store.records[conversation.id]?.conversation.messages.count == 4)
    }

    @Test("an edit can be cancelled after any wait and the conversation is untouched")
    func cancelAfterALongWait() async throws {
        let store = CountingConversationStore()
        let service = ChatService(client: WaveScriptedClient([]), store: store, apiKeyProvider: { "fixture" })
        service.sendMessage("first", modelId: "test/model")
        try await waitUntilIdle(service)
        service.sendMessage("second", modelId: "test/model")
        try await waitUntilIdle(service)
        let conversation = try #require(service.activeConversation)
        let before = conversation.messages.map(\.id)
        let edit = try #require(service.beginEdit(from: conversation.messages[0].id, in: conversation.id))

        // Cancelling is just abandoning the edit; anything longer than the
        // old 8-second undo window must still keep the messages.
        try await Task.sleep(for: .milliseconds(50))
        #expect(service.messagesReplaced(by: edit) == before)
        #expect(service.activeConversation?.messages.map(\.id) == before)
        #expect(store.records[conversation.id]?.conversation.messages.map(\.id) == before)
    }

    @Test("sending an edit replaces the edited message and everything after it")
    func sendingReplacesFromTheEdit() async throws {
        let service = ChatService(client: WaveScriptedClient([]), store: CountingConversationStore(), apiKeyProvider: { "fixture" })
        service.sendMessage("first", modelId: "test/model")
        try await waitUntilIdle(service)
        service.sendMessage("second", modelId: "test/model")
        try await waitUntilIdle(service)
        let conversation = try #require(service.activeConversation)
        let edit = try #require(service.beginEdit(from: conversation.messages[0].id, in: conversation.id))

        service.sendMessage("first revised", modelId: "test/model", replacing: edit)
        try await waitUntilIdle(service)
        #expect(service.activeConversation?.messages.map(\.content) == ["first revised", "ok"])
    }

    @Test("an edit whose message is gone no longer applies and the send appends")
    func staleEditAppends() async throws {
        let service = ChatService(client: WaveScriptedClient([]), store: CountingConversationStore(), apiKeyProvider: { "fixture" })
        service.sendMessage("a", modelId: "test/model")
        try await waitUntilIdle(service)
        let conversation = try #require(service.activeConversation)
        let edit = try #require(service.beginEdit(from: conversation.messages[0].id, in: conversation.id))
        // Everything from the edited message on is removed after the edit
        // began: the edit no longer applies.
        #expect(service.truncateConversation(from: conversation.messages[0].id, in: conversation.id) != nil)
        #expect(service.messagesReplaced(by: edit) == nil)
        service.sendMessage("a2", modelId: "test/model", replacing: edit)
        try await waitUntilIdle(service)
        #expect(service.activeConversation?.messages.map(\.content) == ["a2", "ok"])
    }

    @Test("undoing a delete of a running session does not restore a permanently streaming message")
    func undoDeleteSettlesStreaming() async throws {
        let client = WaveScriptedClient([.init(events: [.contentDelta(choiceIndex: 0, text: "ok"), .done], delay: .milliseconds(120))])
        let store = CountingConversationStore()
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        service.sendMessage("long", modelId: "test/model")
        // Mid-stream, before the reply finishes.
        for _ in 0..<100 where service.activeConversation?.messages.last?.status != .streaming {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(service.activeConversation?.messages.last?.status == .streaming)

        let snapshot = service.deleteConversationsUndoable(ids: [service.activeConversation!.id])
        service.restore(try #require(snapshot))
        try await waitUntilIdle(service)

        let restored = try #require(service.activeConversation?.messages.last)
        #expect(restored.status != .streaming, "the reply can never finish again, so it must not read as running")
        #expect(restored.status == .interrupted)
        #expect(restored.finishReason == "cancelled")
        #expect((restored.toolCalls ?? []).contains(where: \.isExecuting) == false, "no tool card is left spinning")
        #expect(store.records[service.activeConversation!.id]?.conversation.messages.last?.status == .interrupted)
    }

    @Test("a failed atomic replacement aborts the send instead of interleaving turns")
    func failedRemovalAbortsTheSend() async throws {
        let store = CountingConversationStore()
        let client = WaveScriptedClient([])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        service.sendMessage("a", modelId: "test/model")
        try await waitUntilIdle(service)
        service.sendMessage("b", modelId: "test/model")
        try await waitUntilIdle(service)
        let conversation = try #require(service.activeConversation)
        let edit = try #require(service.beginEdit(from: conversation.messages[0].id, in: conversation.id))
        store.saveError = "database is locked"

        service.sendMessage("a2", modelId: "test/model", replacing: edit)
        try await waitUntilIdle(service)
        #expect(service.lastError?.contains("Could not edit the conversation") == true, "the send is aborted and the edit survives")
        #expect(service.activeConversation?.messages.map(\.content) == conversation.messages.map(\.content))
    }
}

// MARK: - Item 11: conversation commands

@Suite("Wave1: conversation commands")
struct ConversationCommandsTests {
    @Test("shortcuts do not collide with shell or Model-menu shortcuts")
    func noCollisions() {
        let taken: [KeyboardShortcut] =
            [
                .init("n", modifiers: .command), .init("n", modifiers: [.command, .shift]),
                .init("f", modifiers: .command), .init("k", modifiers: .command), .init("r", modifiers: .command),
                .init("/", modifiers: .command), .init("d", modifiers: .command), .init("c", modifiers: [.command, .shift]),
                .init(.return, modifiers: .command), .init("z", modifiers: .command),
            ] + (1...9).map { .init(KeyEquivalent(Character("\($0)")), modifiers: .command) }
        let ours = [
            ConversationShortcuts.stop, ConversationShortcuts.regenerate, ConversationShortcuts.copyLastReply,
            ConversationShortcuts.export, ConversationShortcuts.searchSessions,
        ]
        func key(_ s: KeyboardShortcut) -> String { "\(s.key.character)-\(s.modifiers.rawValue)" }
        #expect(Set(ours.map(key)).count == ours.count)
        #expect(Set(ours.map(key)).isDisjoint(with: taken.map(key)))
    }

    @Test("last reply skips empty and non-assistant rows")
    func lastReply() {
        var conversation = ChatConversation(modelId: "m", mode: .chat)
        conversation.messages = [
            ChatMessage(role: "assistant", content: "first"),
            ChatMessage(role: "user", content: "q"),
            ChatMessage(role: "assistant", content: "", status: .failed),
        ]
        #expect(ConversationActionLogic.lastReply(in: conversation) == "first")
        #expect(ConversationActionLogic.lastReply(in: nil) == nil)
    }
}

// MARK: - Item 12: paste images

@Suite("Wave1: paste attachments")
@MainActor
struct PasteAttachmentTests {
    @Test("image data on the pasteboard becomes a PNG attachment; text wins over images")
    func pastedImage() throws {
        let pasteboard = NSPasteboard(name: .init("orb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let image = NSImage(size: NSSize(width: 4, height: 4))
        image.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); image.unlockFocus()
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        #expect(PasteboardAttachments.hasAttachments(pasteboard))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orb-paste-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try PasteboardAttachments.urls(from: pasteboard, directory: directory)
        let url = try #require(urls.first)
        #expect(url.pathExtension == "png")
        #expect(ChatAttachmentBuilder.classify(urls: urls).drafts.first?.kind == .image(mimeType: "image/png"))

        pasteboard.clearContents()
        pasteboard.setString("plain text", forType: .string)
        #expect(!PasteboardAttachments.hasAttachments(pasteboard))
    }

    @Test("copied Finder files pass through as URLs")
    func pastedFiles() throws {
        let pasteboard = NSPasteboard(name: .init("orb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("orb-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])
        #expect(PasteboardAttachments.hasAttachments(pasteboard))
        #expect(try PasteboardAttachments.urls(from: pasteboard).map(\.standardizedFileURL) == [file.standardizedFileURL])
    }
}

// MARK: - Item 13: Agent honors GenerationSettings

@Suite("Wave1: agent sampling")
@MainActor
struct AgentSamplingTests {
    @Test("Agent sends no temperature by default and passes chosen settings on every turn")
    func settingsReachRequests() async throws {
        let client = WaveScriptedClient([])
        let service = ChatService(client: client, store: CountingConversationStore(), apiKeyProvider: { "fixture" })
        await service.sendAgentMessage("a", modelId: "test/model", workspace: workspace, fullComputerAccess: false)
        try await waitUntilIdle(service)
        let first = try #require(await client.requests.last)
        #expect(first.settings.temperature == nil)
        #expect(first.settings.reasoning.effort == nil)

        let chosen = AgentSamplingPreferences(temperature: 0.4, reasoningEffort: "high").settings
        await service.sendAgentMessage("b", modelId: "test/model", workspace: workspace, fullComputerAccess: false, settings: chosen)
        try await waitUntilIdle(service)
        let second = try #require(await client.requests.last)
        #expect(second.settings.temperature == 0.4)
        #expect(second.settings.reasoning.effort == .high)
    }

    @Test("preferences map empty effort to model default")
    func preferences() {
        #expect(AgentSamplingPreferences(temperature: nil, reasoningEffort: "").settings.reasoning.effort == nil)
        #expect(AgentSamplingPreferences(temperature: nil, reasoningEffort: "").settings.temperature == nil)
    }
}

// MARK: - Item 15: smaller fixes

@Suite("Wave1: small fixes")
@MainActor
struct SmallFixesTests {
    @Test("completion notice reflects failure, truncation, and silence on cancel")
    func notices() {
        #expect(ChatService.completionNotice(phase: .completed, mode: .chat, conversationTitle: "T")?.title == "Chat finished")
        #expect(ChatService.completionNotice(phase: .failed("boom"), mode: .agent, conversationTitle: "T")?.title.hasSuffix("failed") == true)
        #expect(ChatService.completionNotice(phase: .interrupted("cancelled"), mode: .chat, conversationTitle: "T") == nil)
        #expect(ChatService.completionNotice(phase: .interrupted("length"), mode: .chat, conversationTitle: "T")?.body == "T: length")
    }

    @Test("Agent titles get an ellipsis when truncated, like Chat")
    func agentTitle() async throws {
        let service = ChatService(client: WaveScriptedClient([]), store: CountingConversationStore(), apiKeyProvider: { "fixture" })
        let long = String(repeating: "word ", count: 20)
        await service.sendAgentMessage(long, modelId: "test/model", workspace: workspace, fullComputerAccess: false)
        try await waitUntilIdle(service)
        let title = try #require(service.activeConversation?.title)
        #expect(title.hasSuffix("…"))
        #expect(title.count == 45)
        #expect(ChatService.derivedTitle("short") == "short")
    }
}

// MARK: - OP Mode: ORB self-control

@Suite("Wave1: ORB self-control")
@MainActor
struct ORBControlTests {
    final class Host: ORBControlHost {
        var conversations: [ChatConversation]
        var running: UUID?
        var configs: [MCPServerConfig] = [MCPServerConfig(name: "files", command: "npx")]
        let defaults = UserDefaults(suiteName: "orb-control-\(UUID().uuidString)")!
        init(_ conversations: [ChatConversation]) { self.conversations = conversations }
        var controlConversations: [ChatConversation] { conversations }
        var controlRunningConversationID: UUID? { running }
        var controlDefaults: UserDefaults { defaults }
        func controlRename(_ id: UUID, to title: String) -> Bool {
            guard let i = conversations.firstIndex(where: { $0.id == id }) else { return false }
            conversations[i].title = title; return true
        }
        func controlSetSystemPrompt(_ prompt: String, for id: UUID) -> Bool {
            guard let i = conversations.firstIndex(where: { $0.id == id }) else { return false }
            conversations[i].systemPrompt = prompt; return true
        }
        func controlDelete(_ id: UUID) -> Bool { conversations.removeAll { $0.id == id }; return true }
        func controlMCPConfigs() -> [MCPServerConfig] { configs }
        func controlSaveMCPConfigs(_ c: [MCPServerConfig]) { configs = c }
    }

    private func call(_ name: String, _ args: [String: Any], _ host: Host) -> NativeAgentToolResult {
        let json = String(data: try! JSONSerialization.data(withJSONObject: args), encoding: .utf8)!
        return ORBControlTools.execute(name: name, argumentsJSON: json, host: host)
    }

    @Test("capability exists only with OP Mode, in Web Only and Computer Access alike")
    func gating() {
        let off = ToolPolicy.agentSession(fullComputerAccess: true, mcpServers: [])
        #expect(!off.allowsExecution(name: "orb_overview"))
        #expect(!ToolPolicy.computerControl.allowsExecution(name: "orb_delete_session"))
        for access in [true, false] {
            let on = ToolPolicy.agentSession(fullComputerAccess: access, mcpServers: [], opMode: true)
            #expect(on.allowsExecution(name: "orb_overview"))
        }
        let webOnly = ToolPolicy.agentSession(fullComputerAccess: false, mcpServers: [], opMode: true)
        #expect(!webOnly.allowsExecution(name: "run_command"), "OP Mode must not widen Mac access")
        #expect(ORBControlTools.definitions().map(\.function.name).allSatisfy(ORBControlTools.isORBTool))
    }

    @Test("reads sessions, searches, and reports usage")
    func reads() {
        var a = ChatConversation(modelId: "m1", mode: .chat); a.title = "Alpha"; a.totalTokens = 100; a.totalCost = 0.5
        a.messages = [ChatMessage(role: "user", content: "the needle is here")]
        let b = ChatConversation(modelId: "m2", mode: .agent)
        let host = Host([a, b])
        #expect(call("orb_overview", [:], host).content.contains("2 (1 chat, 1 agent)"))
        let prefix = String(a.id.uuidString.prefix(8))
        #expect(call("orb_list_sessions", ["mode": "chat"], host).content.contains(prefix))
        #expect(call("orb_read_session", ["id": prefix], host).content.contains("needle"))
        #expect(call("orb_search_sessions", ["query": "NEEDLE"], host).content.contains("Alpha"))
        #expect(call("orb_usage", [:], host).content.contains("m1"))
        #expect(call("orb_read_session", ["id": "zz"], host).isError)
    }

    @Test("settings: allowed keys validate; privilege keys are refused")
    func settings() {
        let host = Host([])
        #expect(!call("orb_set_setting", ["key": "playground.agentTemperature", "value": "0.4"], host).isError)
        #expect(host.defaults.double(forKey: "playground.agentTemperature") == 0.4)
        #expect(call("orb_set_setting", ["key": "playground.agentTemperature", "value": "9"], host).isError)
        #expect(call("orb_set_setting", ["key": "playground.agentReasoningEffort", "value": "max"], host).isError)
        #expect(call("orb_set_setting", ["key": OPMode.key, "value": "false"], host).isError)
        #expect(call("orb_set_setting", ["key": "playground.agentFullComputerAccess", "value": "true"], host).isError)
        #expect(!call("orb_get_settings", [:], host).content.contains(OPMode.key))
    }

    @Test("management: rename, prompt, delete; never the running session; MCP toggle")
    func management() {
        let a = ChatConversation(modelId: "m", mode: .chat)
        let b = ChatConversation(modelId: "m", mode: .agent)
        let host = Host([a, b]); host.running = b.id
        let ida = String(a.id.uuidString.prefix(8)), idb = String(b.id.uuidString.prefix(8))
        #expect(!call("orb_rename_session", ["id": ida, "title": "Renamed"], host).isError)
        #expect(host.conversations[0].title == "Renamed")
        #expect(call("orb_delete_session", ["id": idb], host).isError)
        #expect(call("orb_set_session_prompt", ["id": idb, "prompt": "x"], host).isError)
        #expect(host.conversations.count == 2)
        #expect(!call("orb_delete_session", ["id": ida], host).isError)
        #expect(host.conversations.count == 1)
        #expect(!call("orb_set_mcp_server_enabled", ["name": "files", "enabled": "false"], host).isError)
        #expect(host.configs[0].isEnabled == false)
        #expect(call("orb_set_mcp_server_enabled", ["name": "nope", "enabled": "true"], host).isError)
        #expect(!call("orb_list_mcp_servers", [:], host).content.contains("env"))
    }
}

// MARK: - Test Suite: policy-granted tools must run with the real executor

@Suite("Wave1: policy tools reach the real executor")
struct PolicyExecutorTests {
    private func toolTurn(_ id: String, _ name: String, _ args: String) -> WaveScriptedClient.Script {
        .init(events: [
            .toolCallFragment(choiceIndex: 0, toolIndex: 0, id: id, type: "function", name: name, arguments: args),
            .finishReason(choiceIndex: 0, reason: "tool_calls"), .done,
        ])
    }

    @Test("projectBuild writes files with fullComputerAccess false (Test Suite regression)")
    func projectBuildWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orb-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let approvals = ApprovalCoordinator()
        await approvals.setHandler { _ in .approved }
        let client = WaveScriptedClient([
            toolTurn("w", "write_file", #"{"path":"main.tf","content":"hello"}"#),
            toolTurn("l", "list_directory", #"{"path":"."}"#),
            toolTurn("c", "run_command", #"{"command":"echo hi"}"#),
            toolTurn("p", "plan_tasks", #"{"tasks":[{"title":"t","status":"pending"}]}"#),
            .init(events: [.contentDelta(choiceIndex: 0, text: "done"), .finishReason(choiceIndex: 0, reason: "stop"), .done]),
        ])
        let result = try await NativeAgentRunner.run(
            prompt: "build", modelId: "test/model", apiKey: "fixture", workspace: directory.path,
            fullComputerAccess: false, history: [], client: client,
            policy: .projectBuild, approvals: approvals, onEvent: { _ in }
        )
        for message in result.toolMessages {
            #expect(!message.content.contains("Computer Access is off"), "\(message.toolCallId ?? "?"): \(message.content)")
        }
        #expect((try? String(contentsOf: directory.appendingPathComponent("main.tf"), encoding: .utf8)) == "hello")
    }

    @Test("Web Only still refuses local tools")
    func webOnlyStillRefuses() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orb-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = WaveScriptedClient([
            toolTurn("w", "write_file", #"{"path":"x.txt","content":"no"}"#),
            .init(events: [.contentDelta(choiceIndex: 0, text: "done"), .finishReason(choiceIndex: 0, reason: "stop"), .done]),
        ])
        _ = try await NativeAgentRunner.run(
            prompt: "x", modelId: "test/model", apiKey: "fixture", workspace: directory.path,
            fullComputerAccess: false, history: [], client: client, policy: .webOnly, onEvent: { _ in }
        )
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("x.txt").path))
    }
}
