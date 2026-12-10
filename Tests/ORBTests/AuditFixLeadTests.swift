import Darwin
import Foundation
import SQLite3
import Testing

@testable import ORB
@testable import ORBCore

// Regression tests for the 2026-12-09 backend audit: streaming checkpoints,
// provider-supplied token counts, chat-mode wire history, retry hints and the
// sign-in loopback socket.

/// Streams scripted events, each after its own delay.
private actor LeadFixTimedClient: TimedOpenRouterStreaming {
    struct Step: Sendable {
        var after: Duration = .zero
        var event: OpenRouterStreamEvent
    }
    private var scripts: [[Step]]

    init(_ scripts: [[Step]]) { self.scripts = scripts }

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
        let steps = scripts.isEmpty ? [Step(event: .contentDelta(choiceIndex: 0, text: "ok")), Step(event: .done)] : scripts.removeFirst()
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for step in steps {
                        if step.after != .zero { try await Task.sleep(for: step.after) }
                        try Task.checkCancellation()
                        continuation.yield(.init(event: step.event, arrivedAt: Date()))
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Records which rows each kind of save wrote, and the history it was given.
@MainActor
private final class LeadFixRecordingStore: ConversationStore {
    var records: [UUID: StoredConversation] = [:]
    var checkpoints: [(rows: Set<UUID>, record: StoredConversation)] = []
    var messageSaves: [Set<UUID>] = []
    var metaSaves = 0

    func loadRecords() throws -> [StoredConversation] { Array(records.values) }
    func saveRecord(_ record: StoredConversation) throws { records[record.conversation.id] = record }
    func removeConversation(_ id: UUID) throws { records[id] = nil }
    func removeMessage(_ id: UUID) throws {
        for key in records.keys { records[key]?.conversation.messages.removeAll { $0.id == id } }
    }
    func recoverInterruptedRecords() throws {}
    func saveConversationMeta(_ record: StoredConversation) throws {
        metaSaves += 1
        var stored = record
        stored.conversation.messages = records[record.conversation.id]?.conversation.messages ?? record.conversation.messages
        records[record.conversation.id] = stored
    }
    func saveMessages(_ messageIDs: Set<UUID>, of record: StoredConversation) throws {
        messageSaves.append(messageIDs)
        records[record.conversation.id] = record
    }
    func saveCheckpoint(_ messageIDs: Set<UUID>, of record: StoredConversation) throws {
        checkpoints.append((messageIDs, record))
    }

    /// Content of `messageID` in the newest checkpoint that wrote it.
    func checkpointedContent(of messageID: UUID) -> String? {
        checkpoints.last { $0.rows.contains(messageID) }?.record.conversation.messages.first { $0.id == messageID }?.content
    }
}

private let leadFixWorkspace = FileManager.default.temporaryDirectory.path

@Suite("Audit 2026-12-09: storage")
@MainActor
struct AuditFixStorageTests {
    private func history(_ text: String) -> [AgentAPIMessage] { [.init(role: "user", content: text)] }

    @Test("a provider token count above Int32.max is stored and read back instead of trapping")
    func oversizedTokenCountsRoundTrip() throws {
        let db = DatabaseManager(path: ":memory:")
        let huge = 5_000_000_000
        var conversation = ChatConversation(modelId: "fixture/model", mode: .chat)
        conversation.totalTokens = huge
        try db.saveConversationRecordChecked(conversation, agentHistoryJSON: "[]")
        #expect(try db.loadConversationsChecked(mode: .chat).first?.conversation.totalTokens == huge)

        conversation.totalTokens = .max
        try db.saveConversationChecked(conversation)
        #expect(try db.loadConversationsChecked(mode: .chat).first?.conversation.totalTokens == .max)

        db.saveTestResult(
            TestRunResult(
                scenarioId: "s", scenarioTitle: "S", category: .webDevelopment, modelId: "fixture/model", response: "",
                promptTokens: huge, completionTokens: huge + 1, totalTokens: huge + 2, cost: 0, latencyMs: huge + 3,
                success: true, errorMessage: nil))
        let stored = try #require(db.loadTestResults().first)
        #expect(stored.promptTokens == huge)
        #expect(stored.completionTokens == huge + 1)
        #expect(stored.totalTokens == huge + 2)
        #expect(stored.latencyMs == huge + 3)
    }

    @Test("a streaming checkpoint leaves the stored agent history alone; an ordinary save replaces it")
    func checkpointKeepsStoredHistory() throws {
        let db = DatabaseManager(path: ":memory:")
        let store = DatabaseConversationStore(database: db)
        var conversation = ChatConversation(modelId: "fixture/model", mode: .agent)
        conversation.messages = [ChatMessage(role: "user", content: "hi"), ChatMessage(role: "assistant", content: "")]
        try store.saveRecord(.init(conversation: conversation, agentHistory: history("kept")))

        conversation.messages[1].content = "partial answer"
        conversation.title = "Renamed mid-run"
        try store.saveCheckpoint([conversation.messages[1].id], of: .init(conversation: conversation, agentHistory: []))
        var loaded = try #require(try store.loadRecords().first)
        #expect(loaded.agentHistory.count == 1, "the checkpoint must not rewrite agent_history_json")
        #expect(loaded.conversation.messages.map(\.content) == ["hi", "partial answer"])
        #expect(loaded.conversation.title == "Renamed mid-run")

        try store.saveMessages([conversation.messages[1].id], of: .init(conversation: conversation, agentHistory: []))
        loaded = try #require(try store.loadRecords().first)
        #expect(loaded.agentHistory.isEmpty)
    }

    @Test("a checkpoint for a conversation not stored yet creates its row with an empty history")
    func checkpointCreatesMissingRow() throws {
        let db = DatabaseManager(path: ":memory:")
        let store = DatabaseConversationStore(database: db)
        var conversation = ChatConversation(modelId: "fixture/model", mode: .chat)
        conversation.messages = [ChatMessage(role: "assistant", content: "first words")]
        try store.saveCheckpoint([conversation.messages[0].id], of: .init(conversation: conversation, agentHistory: history("ignored")))
        let loaded = try #require(try store.loadRecords().first)
        #expect(loaded.agentHistory.isEmpty)
        #expect(loaded.conversation.messages.map(\.content) == ["first words"])
    }

    /// Opt-in measurement of the launch load (`ORB_BENCH=1`), on a synthetic
    /// file database: 300 conversations x 40 messages of 2 KB with a transcript.
    @Test("launch load benchmark", .enabled(if: ProcessInfo.processInfo.environment["ORB_BENCH"] != nil))
    func launchLoadBenchmark() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orb-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = DatabaseManager(path: directory.appendingPathComponent("bench.sqlite3").path)
        let store = DatabaseConversationStore(database: db)
        let body = String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 36)
        let clock = ContinuousClock()
        let write = try clock.measure {
            for index in 0..<300 {
                var conversation = ChatConversation(modelId: "fixture/model", mode: index.isMultiple(of: 2) ? .chat : .agent)
                conversation.messages = (0..<40).map { turn in
                    var message = ChatMessage(role: turn.isMultiple(of: 2) ? "user" : "assistant", content: body)
                    if !turn.isMultiple(of: 2) {
                        message.reasoning = "thinking"
                        message.recordTranscript(.reasoning, text: "thinking")
                        message.recordTranscript(.text, text: body)
                    }
                    return message
                }
                try store.saveRecord(.init(conversation: conversation, agentHistory: history(body)))
            }
        }
        var loaded = 0
        let read = try clock.measure { loaded = try store.loadRecords(mode: nil).reduce(0) { $0 + $1.conversation.messages.count } }
        #expect(loaded == 12_000)
        print("ORB_BENCH launch load: wrote 12000 messages in \(write), loaded them in \(read)")
    }

    @Test("the newest-results query has an index to walk")
    func testResultsTimestampIndexExists() throws {
        let db = DatabaseManager(path: ":memory:")
        let stmt = try #require(db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'idx_test_results_timestamp';"))
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
    }
}

@Suite("Audit 2026-12-09: streaming checkpoints")
@MainActor
struct AuditFixCheckpointTests {
    private func toolTurn(_ id: String, after: Duration = .zero) -> [LeadFixTimedClient.Step] {
        [
            .init(after: after, event: .toolCallFragment(choiceIndex: 0, toolIndex: 0, id: id, type: "function", name: "unknown_tool", arguments: "{}")),
            .init(event: .finishReason(choiceIndex: 0, reason: "tool_calls")),
            .init(event: .done),
        ]
    }

    @Test("each tool row is checkpointed once, and the terminal save still covers every row of the run")
    func toolRowsAreCheckpointedOnce() async throws {
        let store = LeadFixRecordingStore()
        let client = LeadFixTimedClient([
            toolTurn("c1"),
            // Past the 750 ms throttle, so the second tool result gets its own checkpoint.
            toolTurn("c2", after: .milliseconds(900)),
            [.init(event: .contentDelta(choiceIndex: 0, text: "done")), .init(event: .done)],
        ])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        await service.sendAgentMessage("go", modelId: "test/model", workspace: leadFixWorkspace, fullComputerAccess: false)
        try await waitUntilIdle(service)

        let messages = try #require(service.activeConversation?.messages)
        let toolIDs = messages.filter { $0.role == "tool" }.map(\.id)
        let assistantID = try #require(messages.last { $0.role == "assistant" }?.id)
        #expect(toolIDs.count == 2)
        for id in toolIDs {
            #expect(store.checkpoints.filter { $0.rows.contains(id) }.count == 1, "a tool row never changes after it is inserted")
        }
        #expect(store.checkpoints.count >= 2)
        #expect(store.checkpoints.allSatisfy { $0.rows.contains(assistantID) })
        #expect(store.messageSaves.last == Set(toolIDs + [assistantID]))
    }

    @Test("a checkpoint skipped by the throttle is written when the interval ends, without waiting for another event")
    func throttledCheckpointIsRetried() async throws {
        let store = LeadFixRecordingStore()
        let client = LeadFixTimedClient([
            [
                .init(event: .contentDelta(choiceIndex: 0, text: "a")),
                .init(after: .milliseconds(120), event: .contentDelta(choiceIndex: 0, text: "b")),
                // The provider goes quiet for longer than several checkpoint intervals.
                .init(after: .seconds(4), event: .done),
            ]
        ])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        _ = service.newConversation(modelId: "test/model", mode: .chat)
        service.sendMessage("hello", modelId: "test/model")
        var assistantID: UUID?
        for _ in 0..<1_500 {
            assistantID = service.activeConversation?.messages.last { $0.role == "assistant" }?.id
            if let assistantID, store.checkpointedContent(of: assistantID) == "ab" { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(service.isStreaming, "the save must land while the run is still waiting on the provider")
        #expect(store.checkpointedContent(of: try #require(assistantID)) == "ab")
        service.stopStreaming()
        try await waitUntilIdle(service)
    }

    @Test("quitting mid-run writes what is on screen, and a debounced prompt edit")
    func terminationFlushesPendingState() async throws {
        let store = LeadFixRecordingStore()
        let client = LeadFixTimedClient([
            [
                .init(event: .contentDelta(choiceIndex: 0, text: "a")),
                .init(after: .milliseconds(60), event: .contentDelta(choiceIndex: 0, text: "b")),
                .init(after: .seconds(4), event: .done),
            ]
        ])
        let service = ChatService(client: client, store: store, apiKeyProvider: { "fixture" })
        let conversation = service.newConversation(modelId: "test/model", mode: .chat)
        service.sendMessage("hello", modelId: "test/model")
        for _ in 0..<1_500 where service.activeConversation?.messages.last?.content != "ab" { try await Task.sleep(for: .milliseconds(2)) }
        let assistantID = try #require(service.activeConversation?.messages.last { $0.role == "assistant" }?.id)
        service.updateSystemPrompt("Be brief.", for: conversation)
        let metaBefore = store.metaSaves

        service.flushForTermination()

        #expect(store.checkpointedContent(of: assistantID) == "ab")
        #expect(store.metaSaves == metaBefore + 1)
        #expect(store.records[conversation.id]?.conversation.systemPrompt == "Be brief.")
        service.stopStreaming()
        try await waitUntilIdle(service)
    }

    @Test("usage totals saturate instead of trapping on an absurd provider count")
    func tokenTotalsSaturate() async throws {
        let store = LeadFixRecordingStore()
        let usage = ChatUsage(promptTokens: 1, completionTokens: 1, totalTokens: .max, cost: nil)
        let reply: [LeadFixTimedClient.Step] = [
            .init(event: .contentDelta(choiceIndex: 0, text: "ok")), .init(event: .usage(usage)), .init(event: .done),
        ]
        // An isolated ledger: the shared one belongs to every other suite.
        let database = DatabaseManager(path: ":memory:")
        let ledger = UsageLedger(database: { database })
        let service = ChatService(
            client: LeadFixTimedClient([reply, reply]), store: store, apiKeyProvider: { "fixture" }, usageLedger: ledger)
        _ = service.newConversation(modelId: "test/model", mode: .chat)
        service.sendMessage("one", modelId: "test/model")
        try await waitUntilIdle(service)
        service.sendMessage("two", modelId: "test/model")
        try await waitUntilIdle(service)
        #expect(service.activeConversation?.totalTokens == .max)
        // Two such rows overflow an integer SUM; the Usage view must still
        // list the model (and every other model) instead of going empty.
        ledger.record(.chat, model: "other/model", cost: 0.5, totalTokens: 7)
        let buckets = ledger.buckets(.model)
        #expect(buckets.first { $0.key == "test/model" }?.tokens == .max)
        #expect(buckets.first { $0.key == "test/model" }?.requests == 2)
        #expect(buckets.first { $0.key == "other/model" }?.tokens == 7)
        #expect(ledger.pendingEvents.isEmpty)
    }
}

@Suite("Audit 2026-12-09: chat sessions carry no agent history")
@MainActor
struct AuditFixChatHistoryTests {
    @Test("editing a Chat session stores no wire history; an Agent session still does")
    func historyIsAgentOnly() async throws {
        let store = LeadFixRecordingStore()
        let service = ChatService(client: LeadFixTimedClient([]), store: store, apiKeyProvider: { "fixture" })
        let chat = service.newConversation(modelId: "test/model", mode: .chat)
        service.sendMessage("first", modelId: "test/model")
        try await waitUntilIdle(service)
        service.sendMessage("second", modelId: "test/model")
        try await waitUntilIdle(service)
        let doomed = try #require(service.activeConversation?.messages.last?.id)
        #expect(service.deleteMessageUndoable(doomed, from: chat.id) != nil)
        #expect(store.records[chat.id]?.agentHistory.isEmpty == true)

        let agent = service.newConversation(modelId: "test/model", mode: .agent)
        await service.sendAgentMessage("first", modelId: "test/model", workspace: leadFixWorkspace, fullComputerAccess: false)
        try await waitUntilIdle(service)
        await service.sendAgentMessage("second", modelId: "test/model", workspace: leadFixWorkspace, fullComputerAccess: false)
        try await waitUntilIdle(service)
        let last = try #require(service.activeConversation?.messages.last?.id)
        #expect(service.deleteMessageUndoable(last, from: agent.id) != nil)
        #expect(store.records[agent.id]?.agentHistory.isEmpty == false)
    }

    @Test("a history left on a Chat row by an older build is dropped at load and cleared by the next save")
    func staleChatHistoryIsCleared() throws {
        let store = LeadFixRecordingStore()
        var chat = ChatConversation(modelId: "test/model", mode: .chat)
        chat.messages = [ChatMessage(role: "user", content: "hi"), ChatMessage(role: "assistant", content: "hello")]
        var agent = ChatConversation(modelId: "test/model", mode: .agent)
        agent.messages = chat.messages
        let stale: [AgentAPIMessage] = [.init(role: "user", content: "hi"), .init(role: "assistant", content: "hello")]
        store.records = [chat.id: .init(conversation: chat, agentHistory: stale), agent.id: .init(conversation: agent, agentHistory: stale)]

        let service = ChatService(client: LeadFixTimedClient([]), store: store, apiKeyProvider: { "fixture" })
        for conversation in [chat, agent] {
            service.updateSystemPrompt("Be brief.", for: conversation)
            service.flushPendingEdits()
        }
        #expect(store.records[chat.id]?.agentHistory.isEmpty == true)
        #expect(store.records[agent.id]?.agentHistory.count == 2)
    }
}

@Suite("Audit 2026-12-09: retry hints and the sign-in socket")
struct AuditFixRetryAndSocketTests {
    @Test("an Agent turn waits at least as long as the server asked, and gives up on a longer wait than it will sit out")
    func agentTurnHonoursRetryAfter() {
        func action(_ retryAfter: TimeInterval?, attempts: Int = 0) -> AgentTurnRecovery.Action {
            AgentTurnRecovery.action(
                for: OpenRouterClientError.http(status: 429, message: "busy", retryAfter: retryAfter),
                transientAttempts: attempts, strippedAlready: false, canStrip: false, hasVisibleOutput: false)
        }
        #expect(action(nil) == .retry(after: .seconds(2)))
        #expect(action(1) == .retry(after: .seconds(2)), "a short hint never shortens the schedule")
        #expect(action(30) == .retry(after: .seconds(30)))
        #expect(action(30, attempts: 5) == .retry(after: .seconds(35)))
        #expect(action(AgentTurnRecovery.maxHonoredRetryAfter + 1) == .fail)
        #expect(action(.infinity) == .retry(after: .seconds(2)), "a non-finite hint is treated as absent")
    }

    @Test("the loopback callback socket cannot raise SIGPIPE when the browser has gone away")
    func callbackSocketSuppressesSIGPIPE() throws {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]) }
        #expect(PKCELoopbackListener.suppressSIGPIPE(on: fds[0]))
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &value, &length) == 0)
        try #require(value != 0, "without the option the send below would end the test process")
        close(fds[1])
        let byte: [UInt8] = [0x2E]
        let sent = byte.withUnsafeBytes { Darwin.send(fds[0], $0.baseAddress, $0.count, 0) }
        let failure = errno
        #expect(sent == -1)
        #expect(failure == EPIPE)
    }
}
