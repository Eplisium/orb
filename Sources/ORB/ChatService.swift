import AppKit
import Foundation
import ORBCore
import Observation

/// App-facing conversation coordinator. Every asynchronous mutation is scoped
/// to the run, conversation, and assistant-message IDs captured at start.
@MainActor
@Observable
final class ChatService {
    var conversations: [ChatConversation] = []
    var activeConversation: ChatConversation?
    private(set) var runState = PlaygroundRunState()
    /// Authority captured for the active agent run, independent of live settings.
    private(set) var activeAgentAccess: AgentAccessSelection.Snapshot?
    var streamingContent = ""
    var lastError: String? {
        didSet { lastErrorConversationID = nil }
    }
    private(set) var lastErrorConversationID: UUID?
    var lastUsage: ChatUsage?
    var activityLabel = ""
    var tokensPerSecond: Double = 0

    @ObservationIgnored private(set) var contentPublishCount = 0
    private var reasoningActiveRunID: UUID?
    var isStreaming: Bool { runState.isActive }

    // MARK: - Streaming cadence
    //
    // Tuned for perceived snappiness across both fast and slow models: the
    // frame interval sits at roughly two 60Hz frames, the character threshold
    // makes a burst from a fast model flush early rather than waiting out the
    // timer, and the checkpoint interval keeps SQLite writes well below one
    // per second.
    //
    // Why not faster: 16ms publishes re-rendered the whole Markdown tree at
    // display rate AND fired a follow-scroll each frame; on longer answers
    // the layout work exceeded the frame budget and text visibly stuttered.
    // Why not slower: beyond ~50ms the first paint feels laggy on quick
    // answers. 33ms with a 512-character backstop keeps fast model bursts
    // under a display-frame cadence without delaying the first token.
    // The burst tests assert <60 publishes for 1,000 medium-sized deltas.

    /// Minimum wall-clock gap between UI publishes during streaming.
    nonisolated static let streamFrameInterval: Duration = .milliseconds(33)
    /// Safety valve for unusually large network chunks. This must stay well
    /// above a normal token; a 120-character valve painted 126 times for just
    /// 1,000 medium-sized deltas, bypassing the 33ms cadence.
    nonisolated static let streamFlushCharacters = 512
    /// Minimum gap between SQLite checkpoints while a run is in flight.
    static let streamCheckpointInterval: Duration = .milliseconds(750)

    func isRunning(conversationID: UUID) -> Bool {
        runState.isActive && runState.context?.conversationID == conversationID
    }

    func isStreamingMessage(_ messageID: UUID, conversationID: UUID) -> Bool {
        isRunning(conversationID: conversationID) && runState.context?.assistantMessageID == messageID
    }

    func isReasoningMessage(_ messageID: UUID, conversationID: UUID) -> Bool {
        isStreamingMessage(messageID, conversationID: conversationID)
            && reasoningActiveRunID == runState.context?.runID
    }

    private let client: any OpenRouterClientProtocol
    private let store: any ConversationStore
    private let apiKeyProvider: () -> String?
    private let agentMaximumTurns: Int
    /// Test seam: replaces the native tool executor for Agent runs. Nil (the
    /// default) runs the real tools.
    @ObservationIgnored var agentToolExecutor: NativeAgentRunner.ToolExecutor?
    /// Nil uses the app ledger; tests can inject an in-memory event sink.
    private let usageLedger: UsageLedger?
    /// Source of MCP server configs for the Agent tool policy. Injected so
    /// tests never read the user's real MCP settings.
    let mcpServerProvider: () -> [MCPServerConfig]
    /// The policy handed to the most recent Agent run (diagnostics/tests).
    private(set) var lastAgentPolicy: ToolPolicy?
    /// Risky agent tools (terminal, computer control, MCP) wait here for the user.
    let approvalPresenter = ApprovalPresenter()
    private let approvals = ApprovalCoordinator()
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var agentHistories: [UUID: [AgentAPIMessage]] = [:]
    @ObservationIgnored private var agentPendingContent = ""
    @ObservationIgnored private var agentNeedsTurnSeparator = false
    @ObservationIgnored private var agentReasoningContent = ""
    @ObservationIgnored private var agentReasoningDetails: [ReasoningDetail] = []
    private(set) var agentCumulativeUsage: ChatUsage?
    @ObservationIgnored private var agentContentCoalescer: StreamPublishCoalescer<String>?
    @ObservationIgnored private var agentReasoningCoalescer: StreamPublishCoalescer<String>?
    @ObservationIgnored private var agentDetailCoalescer: StreamPublishCoalescer<Int>?
    @ObservationIgnored private var agentToolPreviews: [AssembledAgentToolCall] = []
    @ObservationIgnored private var agentToolPreviewCoalescer: StreamPublishCoalescer<[AssembledAgentToolCall]>?
    @ObservationIgnored private var regenerationBackups: [UUID: ChatMessage] = [:]
    @ObservationIgnored private var lastCheckpoint: ContinuousClock.Instant?
    /// One deferred checkpoint for a save the 750 ms throttle skipped, so the
    /// newest tool result or text is not left in memory until some later
    /// event happens to arrive.
    @ObservationIgnored private var trailingCheckpoint: Task<Void, Never>?
    /// Messages created during the current run besides its assistant row
    /// (Agent tool results). The terminal save upserts exactly these plus the
    /// assistant, never the whole conversation.
    @ObservationIgnored private var runInsertedMessageIDs: Set<UUID> = []
    /// The subset of `runInsertedMessageIDs` no checkpoint has stored yet. A
    /// tool row never changes once inserted (content and position), so each
    /// checkpoint writes only the new ones instead of all of them again.
    @ObservationIgnored private var runUnsavedMessageIDs: Set<UUID> = []
    /// Flushes pending saves when the app quits (released with the service).
    @ObservationIgnored private var terminationObserver: NotificationObserverToken?
    /// Debounced system-prompt save (the editor writes on every keystroke).
    @ObservationIgnored private var pendingPromptSave: (conversationID: UUID, task: Task<Void, Never>)?
    static let systemPromptSaveDelay: Duration = .milliseconds(600)
    private let loadMode: PlaygroundMode?

    /// `loadMode` limits which persisted sessions (and their messages) load;
    /// the root view owns one service per playground.
    convenience init(loadMode: PlaygroundMode? = nil) {
        self.init(
            client: OpenRouterClient(), store: DatabaseConversationStore(),
            apiKeyProvider: { KeychainManager.getAPIKey() },
            mcpServerProvider: { MCPRegistry.loadConfigs() },
            loadMode: loadMode
        )
    }

    init(
        client: any OpenRouterClientProtocol,
        store: any ConversationStore,
        apiKeyProvider: @escaping () -> String?,
        agentMaximumTurns: Int = 100,
        mcpServerProvider: @escaping () -> [MCPServerConfig] = { [] },
        loadMode: PlaygroundMode? = nil,
        usageLedger: UsageLedger? = nil
    ) {
        self.loadMode = loadMode
        self.client = client
        self.store = store
        self.apiKeyProvider = apiKeyProvider
        self.agentMaximumTurns = agentMaximumTurns
        self.usageLedger = usageLedger
        self.mcpServerProvider = mcpServerProvider
        installApprovalHandler()
        loadPersistedConversations()
        terminationObserver = NotificationObserverToken(
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushForTermination() }
            })
    }

    /// Cmd-Q while a run streams or a prompt edit is still debounced: write
    /// what is on screen now. Launch recovery marks the row interrupted, and
    /// without this it would carry content up to a checkpoint interval old.
    func flushForTermination() {
        flushPendingEdits()
        guard let context = runState.context, isRunning(conversationID: context.conversationID) else { return }
        flushAgentStreams()
        checkpoint(context, force: true)
    }

    private func loadPersistedConversations() {
        do {
            try store.recoverInterruptedRecords()
            // Most recently active first, so "first conversation of this mode"
            // (activation, the session after a delete) is the one last used.
            let records = try store.loadRecords(mode: loadMode).sorted { $0.conversation.lastActivity > $1.conversation.lastActivity }
            conversations = records.map(\.conversation)
            // Only Agent sessions replay a wire history. A Chat row may still
            // carry one written by an older build; it is dropped here and
            // cleared on that conversation's next save.
            agentHistories = Dictionary(
                uniqueKeysWithValues: records.lazy.filter { $0.conversation.mode == .agent }.map { ($0.conversation.id, $0.agentHistory) })
        } catch {
            lastError = "Could not load conversations: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func newConversation(modelId: String, mode: PlaygroundMode = .agent, systemPrompt: String = "") -> ChatConversation {
        if let activeID = activeConversation?.id,
            let index = conversations.firstIndex(where: { $0.id == activeID }),
            conversations[index].mode == mode,
            conversations[index].messages.isEmpty
        {
            conversations[index].modelId = modelId
            conversations[index].systemPrompt = systemPrompt
            synchronizeActive(activeID)
            persist(activeID)
            return conversations[index]
        }
        let conversation = ChatConversation(modelId: modelId, mode: mode, systemPrompt: systemPrompt)
        conversations.insert(conversation, at: 0)
        activeConversation = conversation
        persist(conversation.id)
        return conversation
    }

    /// Ensures a send has a conversation of the right mode. Changing the
    /// model mid-chat switches the active conversation's model in place
    /// (and persists it) instead of silently starting a new session.
    private func prepareActiveConversation(modelId: String, mode: PlaygroundMode) {
        guard let active = activeConversation, active.mode == mode,
            let index = conversations.firstIndex(where: { $0.id == active.id })
        else {
            _ = newConversation(modelId: modelId, mode: mode)
            return
        }
        guard conversations[index].modelId != modelId else { return }
        conversations[index].modelId = modelId
        synchronizeActive(active.id)
        persistMeta(active.id)
    }

    /// Switches the model of an existing conversation (picker change).
    func switchModel(_ modelId: String, for conversationID: UUID) {
        guard !isRunning(conversationID: conversationID),
            let index = conversations.firstIndex(where: { $0.id == conversationID }),
            conversations[index].modelId != modelId
        else { return }
        conversations[index].modelId = modelId
        synchronizeActive(conversationID)
        persistMeta(conversationID)
    }

    func selectConversation(_ conversation: ChatConversation) {
        flushPendingEdits()
        activeConversation = conversations.first(where: { $0.id == conversation.id }) ?? conversation
    }

    func activateConversation(for mode: PlaygroundMode) {
        guard activeConversation?.mode != mode else { return }
        activeConversation = conversations.first(where: { $0.mode == mode })
    }

    func deleteConversation(_ conversation: ChatConversation) {
        do {
            try store.removeConversation(conversation.id)
        } catch {
            lastError = "Could not delete conversation: \(error.localizedDescription)"
            return
        }
        if isRunning(conversationID: conversation.id) { stopStreaming() }
        conversations.removeAll { $0.id == conversation.id }
        agentHistories[conversation.id] = nil
        if activeConversation?.id == conversation.id {
            activeConversation = conversations.first(where: { $0.mode == conversation.mode })
        }
    }

    /// Deletes several conversations at once. Stops any running one first.
    /// Returns the number actually removed; failures are reported via `lastError`.
    @discardableResult
    func deleteConversations(ids: Set<UUID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let targets = conversations.filter { ids.contains($0.id) }
        if targets.contains(where: { isRunning(conversationID: $0.id) }) { stopStreaming() }
        var removed = Set<UUID>()
        var failure: String?
        for conversation in targets {
            do {
                try store.removeConversation(conversation.id)
                removed.insert(conversation.id)
            } catch {
                failure = "Could not delete some conversations: \(error.localizedDescription)"
            }
        }
        let activeMode = activeConversation?.mode
        conversations.removeAll { removed.contains($0.id) }
        for id in removed { agentHistories[id] = nil }
        if let active = activeConversation, removed.contains(active.id) {
            activeConversation = conversations.first(where: { $0.mode == activeMode })
        }
        if let failure { lastError = failure }
        return removed.count
    }

    func deleteMessage(_ messageID: UUID, from conversation: ChatConversation) {
        _ = deleteMessageUndoable(messageID, from: conversation.id)
    }

    /// What a message delete removed, so the UI can offer Undo.
    struct MessageDeletion: Equatable {
        struct Row: Equatable {
            let message: ChatMessage
            /// Position in the conversation before the delete.
            let index: Int
        }
        let conversationID: UUID
        /// Ascending by `index`.
        let rows: [Row]
        var count: Int { rows.count }
    }

    /// The messages a delete of `messageID` removes. A user message "with
    /// reply" also takes every assistant/tool row up to the next user
    /// message, so no answer is left without its question.
    static func messagesDeleted(by messageID: UUID, in messages: [ChatMessage], includingReply: Bool) -> [Int] {
        guard let start = messages.firstIndex(where: { $0.id == messageID }) else { return [] }
        guard includingReply, messages[start].role == "user" else { return [start] }
        var end = start + 1
        while end < messages.count, messages[end].role != "user" { end += 1 }
        return Array(start..<end)
    }

    /// Storage-first delete: rows are removed from the store before memory
    /// changes, then the conversation is rewritten once so sort order stays
    /// dense for later incremental saves. Nil, with memory unchanged, when it
    /// was refused or a removal failed.
    @discardableResult
    func deleteMessageUndoable(_ messageID: UUID, from conversationID: UUID, includingReply: Bool = false) -> MessageDeletion? {
        guard !isRunning(conversationID: conversationID) else {
            lastError = "Messages cannot be deleted while this conversation is running. Stop it first."
            return nil
        }
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        let doomed = Self.messagesDeleted(by: messageID, in: conversations[index].messages, includingReply: includingReply)
        guard !doomed.isEmpty else { return nil }
        let rows = doomed.map { MessageDeletion.Row(message: conversations[index].messages[$0], index: $0) }
        var replacement = conversations[index]
        let removedIDs = Set(rows.map(\.message.id))
        replacement.messages.removeAll { removedIDs.contains($0.id) }
        let history = agentHistory(for: replacement)
        var removed: [UUID] = []
        do {
            for row in rows {
                try store.removeMessage(row.message.id)
                removed.append(row.message.id)
            }
        } catch {
            // Put back anything a multi-row delete already removed.
            if !removed.isEmpty {
                try? store.saveRecord(.init(conversation: conversations[index], agentHistory: agentHistories[conversationID] ?? []))
            }
            lastError = "Could not delete message: \(error.localizedDescription)"
            return nil
        }
        conversations[index] = replacement
        agentHistories[conversationID] = history
        synchronizeActive(conversationID)
        do { try store.saveRecord(.init(conversation: replacement, agentHistory: history)) } catch {
            lastError = "Could not delete message: \(error.localizedDescription)"
        }
        return MessageDeletion(conversationID: conversationID, rows: rows)
    }

    /// Undo for `deleteMessageUndoable`: puts the rows back where they were
    /// (idempotent; rows already present are skipped) and saves.
    @discardableResult
    func restoreMessages(_ deletion: MessageDeletion) -> Bool {
        guard !isRunning(conversationID: deletion.conversationID),
            let index = conversations.firstIndex(where: { $0.id == deletion.conversationID })
        else { return false }
        var replacement = conversations[index]
        let present = Set(replacement.messages.map(\.id))
        for row in deletion.rows where !present.contains(row.message.id) {
            replacement.messages.insert(row.message, at: min(row.index, replacement.messages.count))
        }
        guard replacement.messages != conversations[index].messages else { return true }
        let history = agentHistory(for: replacement)
        do {
            try store.saveRecord(.init(conversation: replacement, agentHistory: history))
        } catch {
            lastError = "Could not restore the message: \(error.localizedDescription)"
            return false
        }
        conversations[index] = replacement
        agentHistories[deletion.conversationID] = history
        synchronizeActive(deletion.conversationID)
        return true
    }

    // MARK: - Session management (Phase 5)
    //
    // Everything here is storage-first: the store is written (or the removal
    // succeeds) before the in-memory list changes, so a failure never leaves
    // the UI showing something the database does not have.

    @discardableResult
    func renameConversation(_ id: UUID, to name: String) -> Bool {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        guard !trimmed.isEmpty, let index = conversations.firstIndex(where: { $0.id == id }) else { return false }
        conversations[index].title = trimmed
        synchronizeActive(id)
        persistMeta(id)
        return true
    }

    /// Full copy with fresh message IDs, selected on success.
    func duplicateConversation(_ id: UUID) -> ChatConversation? {
        guard let source = conversations.first(where: { $0.id == id }) else { return nil }
        return insertCopy(of: source, messages: source.messages, titleSuffix: "(copy)")
    }

    /// Copy of the conversation up to and including `messageID`.
    func branchConversation(from messageID: UUID, in conversationID: UUID) -> ChatConversation? {
        guard let source = conversations.first(where: { $0.id == conversationID }),
            let cut = source.messages.firstIndex(where: { $0.id == messageID })
        else { return nil }
        return insertCopy(of: source, messages: Array(source.messages[...cut]), titleSuffix: "(branch)")
    }

    private func insertCopy(of source: ChatConversation, messages: [ChatMessage], titleSuffix: String) -> ChatConversation? {
        var copy = ChatConversation(
            title: "\(source.title) \(titleSuffix)",
            modelId: source.modelId,
            mode: source.mode,
            messages: messages.map { message in
                var m = message
                m.id = UUID()
                // Interrupted/streaming rows are copied as-is but never as live.
                if m.status == .streaming { m.status = .interrupted }
                return m
            },
            systemPrompt: source.systemPrompt
        )
        // Only the spend that produced the copied messages: a branch of the
        // first two turns must not inherit the whole source's meter.
        let totals = Self.copiedUsageTotals(copy.messages)
        copy.totalCost = totals.cost
        copy.totalTokens = totals.tokens
        conversations.insert(copy, at: 0)
        rebuildAgentHistory(for: copy.id)
        do {
            try saveRecord(copy.id)
        } catch {
            conversations.removeAll { $0.id == copy.id }
            agentHistories[copy.id] = nil
            lastError = "Could not save the new session: \(error.localizedDescription)"
            return nil
        }
        activeConversation = copy
        return copy
    }

    /// Known cost and tokens recorded on `messages` themselves.
    static func copiedUsageTotals(_ messages: [ChatMessage]) -> (cost: Double, tokens: Int) {
        messages.reduce(into: (cost: 0.0, tokens: 0)) { totals, message in
            guard let usage = message.usage else { return }
            totals.cost += usage.knownCostSubtotal
            totals.tokens += usage.totalTokens ?? 0
        }
    }

    /// Edit-and-resend: drops a user message and everything after it and
    /// returns its text for the composer. Nil (and nothing changed) on failure.
    func truncateConversation(from messageID: UUID, in conversationID: UUID) -> String? {
        guard !isRunning(conversationID: conversationID),
            let index = conversations.firstIndex(where: { $0.id == conversationID }),
            let cut = conversations[index].messages.firstIndex(where: { $0.id == messageID }),
            conversations[index].messages[cut].role == "user"
        else { return nil }
        let text = conversations[index].messages[cut].content
        var replacement = conversations[index]
        replacement.messages.removeSubrange(cut...)
        let history = agentHistory(for: replacement)
        do {
            // saveRecord replaces the full record in one transaction. Never
            // delete individual rows first: a later failure must preserve all
            // messages and history, both on disk and in the published state.
            try store.saveRecord(.init(conversation: replacement, agentHistory: history))
        } catch {
            lastError = "Could not edit the conversation: \(error.localizedDescription)"
            return nil
        }
        conversations[index] = replacement
        agentHistories[conversationID] = history
        synchronizeActive(conversationID)
        return text
    }

    /// An edit in progress: which user message is being rewritten, its text
    /// for the composer, and its attachments so the resend keeps them.
    ///
    /// Starting an edit changes nothing. The message and everything after it
    /// are only replaced when the edited text is actually sent, so an edit can
    /// be cancelled at any time (or abandoned by quitting) without losing the
    /// rest of the conversation.
    struct ConversationEdit: Equatable {
        let conversationID: UUID
        let messageID: UUID
        let text: String
        let parts: [MessageContentPart]?
    }

    /// Starts editing a user message. Nothing is removed until the edit is
    /// sent (`sendMessage(…, replacing:)` / `sendAgentMessage(…, replacing:)`).
    func beginEdit(from messageID: UUID, in conversationID: UUID) -> ConversationEdit? {
        guard !isRunning(conversationID: conversationID),
            let conversation = conversations.first(where: { $0.id == conversationID }),
            let message = conversation.messages.first(where: { $0.id == messageID }),
            message.role == "user"
        else { return nil }
        return ConversationEdit(conversationID: conversationID, messageID: messageID, text: message.content, parts: message.parts)
    }

    /// IDs of the messages sending `edit` would replace: the edited message
    /// and everything after it. Nil once the edit no longer applies (the
    /// message or its conversation was deleted).
    func messagesReplaced(by edit: ConversationEdit) -> [UUID]? {
        guard let conversation = conversations.first(where: { $0.id == edit.conversationID }),
            let cut = conversation.messages.firstIndex(where: { $0.id == edit.messageID })
        else { return nil }
        return conversation.messages[cut...].map(\.id)
    }

    /// Applies an edit at send time. False only when the removal failed (the
    /// error is in `lastError` and nothing changed); an edit whose message is
    /// already gone is a no-op, so the send simply appends.
    private func commitEdit(_ edit: ConversationEdit?, in conversationID: UUID) -> Bool {
        guard let edit, edit.conversationID == conversationID, messagesReplaced(by: edit) != nil else { return true }
        return truncateConversation(from: edit.messageID, in: conversationID) != nil
    }

    /// Bulk delete that hands back what it removed so the UI can offer Undo.
    /// Only conversations whose removal succeeded are in the snapshot.
    func deleteConversationsUndoable(ids: Set<UUID>) -> [StoredConversation]? {
        let targets = conversations.filter { ids.contains($0.id) }
        // A running session is stopped by the delete, but its task records the
        // interruption only after the conversation is gone. Snapshot the row
        // as interrupted so Undo never brings back a permanently "Streaming"
        // message.
        let snapshot = targets.map {
            StoredConversation(conversation: Self.settled($0), agentHistory: agentHistories[$0.id] ?? [])
        }
        let removed = deleteConversations(ids: ids)
        guard removed > 0 else { return nil }
        let survivors = Set(conversations.map(\.id))
        let result = snapshot.filter { !survivors.contains($0.conversation.id) }
        return result.isEmpty ? nil : result
    }

    /// The conversation as it reads once nothing is running: live rows become
    /// interrupted (cancelled) and no tool card is left executing.
    static func settled(_ conversation: ChatConversation) -> ChatConversation {
        var copy = conversation
        for index in copy.messages.indices {
            if copy.messages[index].status == .streaming {
                copy.messages[index].status = .interrupted
                copy.messages[index].finishReason = "cancelled"
            }
            guard let calls = copy.messages[index].toolCalls, calls.contains(where: \.isExecuting) else { continue }
            copy.messages[index].toolCalls = calls.map { call in
                guard call.isExecuting else { return call }
                var call = call
                call.isExecuting = false
                call.isInterrupted = true
                return call
            }
        }
        return copy
    }

    /// Puts deleted conversations back (idempotent) and re-saves them.
    func restore(_ records: [StoredConversation]) {
        let existing = Set(conversations.map(\.id))
        for record in records where !existing.contains(record.conversation.id) {
            conversations.append(record.conversation)
            agentHistories[record.conversation.id] = record.agentHistory
            do { try store.saveRecord(record) } catch { lastError = "Could not restore a session: \(error.localizedDescription)" }
        }
        conversations.sort { $0.lastActivity > $1.lastActivity }
        // Undo restores into the set the delete left: re-activate a restored
        // session so it is the one on screen again.
        if activeConversation == nil || !conversations.contains(where: { $0.id == activeConversation?.id }) {
            activeConversation = records.lazy.map(\.conversation.mode).first
                .flatMap { mode in conversations.first(where: { $0.mode == mode }) }
        }
    }

    /// Bound to a TextEditor, so this fires per keystroke. Memory updates
    /// immediately; the conversation row is written once typing pauses (or
    /// when `flushPendingEdits` runs on navigation/send).
    func updateSystemPrompt(_ prompt: String, for conversation: ChatConversation) {
        guard let index = conversations.firstIndex(where: { $0.id == conversation.id }) else { return }
        guard conversations[index].systemPrompt != prompt else { return }
        conversations[index].systemPrompt = prompt
        synchronizeActive(conversation.id)
        if let pending = pendingPromptSave, pending.conversationID != conversation.id { flushPendingEdits() }
        pendingPromptSave?.task.cancel()
        let id = conversation.id
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.systemPromptSaveDelay)
            guard !Task.isCancelled else { return }
            self?.flushPendingEdits()
        }
        pendingPromptSave = (id, task)
    }

    /// Writes any debounced edit now. Safe to call repeatedly.
    func flushPendingEdits() {
        guard let pending = pendingPromptSave else { return }
        pendingPromptSave = nil
        pending.task.cancel()
        persistMeta(pending.conversationID)
    }

    func sendMessage(
        _ text: String,
        modelId: String,
        settings: GenerationSettings = .default,
        parts: [MessageContentPart]? = nil,
        replacing edit: ConversationEdit? = nil
    ) {
        _ = startDirectMessage(text, modelId: modelId, settings: settings, appendUser: true, parts: parts, replacing: edit)
    }

    private func startDirectMessage(
        _ text: String,
        modelId: String,
        settings: GenerationSettings,
        appendUser: Bool,
        replacingAssistant: ChatMessage? = nil,
        parts: [MessageContentPart]? = nil,
        replacing edit: ConversationEdit? = nil
    ) -> PlaygroundRunContext? {
        guard !isStreaming else { lastError = "A generation is already running."; return nil }
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty else {
            lastError = "No API key configured. Add one in Settings → Accounts & Keys."
            return nil
        }
        ModelRecentsStore().record(modelId)
        flushPendingEdits()
        prepareActiveConversation(modelId: modelId, mode: .chat)
        guard let conversationID = activeConversation?.id,
            let conversationIndex = conversations.firstIndex(where: { $0.id == conversationID }),
            commitEdit(edit, in: conversationID)
        else { return nil }

        var startRows: Set<UUID> = []
        if appendUser {
            let userMessage: ChatMessage
            if let parts, !parts.isEmpty {
                userMessage = ChatMessage(role: "user", content: text, parts: parts)
            } else {
                userMessage = ChatMessage(role: "user", content: text)
            }
            startRows.insert(userMessage.id)
            conversations[conversationIndex].messages.append(userMessage)
            if conversations[conversationIndex].messages.count == 1 {
                conversations[conversationIndex].title = Self.derivedTitle(text)
            }
        }
        let assistant: ChatMessage
        if let replacingAssistant,
            let assistantIndex = conversations[conversationIndex].messages.firstIndex(where: { $0.id == replacingAssistant.id })
        {
            assistant = ChatMessage(id: replacingAssistant.id, role: "assistant", content: "", status: .streaming)
            conversations[conversationIndex].messages[assistantIndex] = assistant
        } else {
            assistant = ChatMessage(role: "assistant", content: "", status: .streaming)
            conversations[conversationIndex].messages.append(assistant)
            startRows.insert(assistant.id)
        }
        synchronizeActive(conversationID)
        // Incremental: the new rows only (CORE-4). A regeneration leaves the
        // replaced reply's row untouched on disk until new output arrives, so
        // a crash mid-regeneration still has the original answer (CHAT-1).
        persistRows(conversationID, startRows)

        var messages: [AgentAPIMessage] = []
        let conversation = conversations[conversationIndex]
        if !conversation.systemPrompt.isEmpty { messages.append(.init(role: "system", content: conversation.systemPrompt)) }
        messages += Self.wireHistory(Array(conversation.messages.dropLast())).map { wireMessage(for: $0) }

        let context = PlaygroundRunContext(
            runID: UUID(), conversationID: conversationID, assistantMessageID: assistant.id,
            mode: .chat, startedAt: Date()
        )
        if let replacingAssistant { regenerationBackups[context.runID] = replacingAssistant }
        runState = .init(context: context, phase: .connecting)
        // swift-format-ignore
        ORBLog.stream.info("run start mode=chat model=\(modelId, privacy: .public) run=\(context.runID, privacy: .public) regenerate=\(replacingAssistant != nil, privacy: .public)")
        activityLabel = "Connecting…"
        streamingContent = ""
        lastError = nil
        lastUsage = nil
        tokensPerSecond = 0
        contentPublishCount = 0
        resetCheckpointState()
        let request = OpenRouterRequest(
            apiKey: apiKey, model: modelId, messages: messages,
            settings: settings
        )

        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.consumeDirect(request: request, context: context)
        }
        return context
    }

    private func consumeDirect(request: OpenRouterRequest, context: PlaygroundRunContext) async {
        var fullContent = ""
        var reasoningContent = ""
        // Structured reasoning blocks (F07): kept separately from the visible
        // `reasoning` summary so opaque payloads persist for wire fidelity.
        var reasoningDetailBlocks: [ReasoningDetail] = []
        var streamedImages: [ChatImageAttachment] = []
        var latestUsage: ChatUsage?
        var finishReason: String?
        let contentCoalescer = StreamPublishCoalescer<String>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] content in
            self?.publish(content: content, context: context)
        }
        let reasoningCoalescer = StreamPublishCoalescer<String>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] reasoning in
            self?.publishReasoning(reasoning, context: context)
        }
        // Coalesces a block count, not the array: a coalescer holding the
        // previous array made every `+=` below copy all blocks so far.
        let detailCoalescer = StreamPublishCoalescer<Int>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] _ in
            self?.publishReasoningDetails(reasoningDetailBlocks, context: context)
        }
        do {
            let stream = try await StreamArrivalRelay.stream(client, request)
            try Task.checkCancellation()
            guard owns(context.runID) else { return }
            runState.phase = .streaming
            activityLabel = "Streaming…"
            var lastArrival = Date()
            var loggedFirstToken = false
            for try await timed in stream {
                try Task.checkCancellation()
                guard owns(context.runID) else { return }
                let event = timed.event
                lastArrival = timed.arrivedAt
                if !loggedFirstToken, event.isFirstTokenCandidate {
                    loggedFirstToken = true
                    let latency = Int(timed.arrivedAt.timeIntervalSince(context.startedAt) * 1_000)
                    ORBLog.stream.info("run first token mode=chat run=\(context.runID, privacy: .public) after \(latency, privacy: .public) ms")
                }
                switch event {
                case .contentDelta(let choice, let text) where choice == 0:
                    if !text.isEmpty { freezeReasoningDuration(context, at: timed.arrivedAt) }
                    reasoningCoalescer.flush()
                    fullContent += text
                    contentCoalescer.submit(fullContent, addedCharacters: text.count)
                case .reasoningDelta(let choice, let text) where choice == 0:
                    if !text.isEmpty { markReasoningStarted(context, at: timed.arrivedAt) }
                    contentCoalescer.flush()
                    reasoningContent += text
                    reasoningCoalescer.submit(reasoningContent, addedCharacters: text.count)
                case .reasoningDetails(let choice, let details) where choice == 0:
                    reasoningDetailBlocks += details
                    detailCoalescer.submit(reasoningDetailBlocks.count, addedCharacters: details.count)
                case .imageDelta(let choice, let imageURL) where choice == 0:
                    // Dedupe: some providers re-emit the same image URL.
                    if !streamedImages.contains(where: { $0.dataURL == imageURL }) {
                        streamedImages.append(ChatImageAttachment(dataURL: imageURL))
                        _ = mutateMessage(context, mutation: { $0.images = streamedImages })
                        synchronizeActive(context.conversationID)
                        checkpoint(context)
                    }
                case .usage(let usage): latestUsage = usage
                case .finishReason(let choice, let reason) where choice == 0: finishReason = reason
                case .apiError(let error):
                    contentCoalescer.flush()
                    reasoningCoalescer.flush()
                    detailCoalescer.flush()
                    // A failed regeneration keeps the original reply, even
                    // after partial new text (CHAT-1).
                    if restoreRegeneration(context, message: error.message, usage: latestUsage, discardedText: fullContent) { return }
                    fail(context: context, message: error.message, status: .failed, finishReason: finishReason, usage: latestUsage)
                    return
                default: break
                }
            }
            // A cancelled consumer ends the stream normally (next() returns
            // nil), so without this check Stop between tokens fell through to
            // the finishing logic below and recorded a completed (or failed)
            // run instead of an interruption.
            try Task.checkCancellation()
            freezeReasoningDuration(context, at: lastArrival)
            contentCoalescer.flush()
            reasoningCoalescer.flush()
            detailCoalescer.flush()
            guard owns(context.runID) else { return }
            // Image-only turns (image-output models) are complete even with
            // no text — the images are the answer.
            if fullContent.isEmpty, !streamedImages.isEmpty {
                finish(context: context, status: .complete, finishReason: finishReason, usage: latestUsage)
            } else if fullContent.isEmpty {
                if restoreRegeneration(context, message: "The model returned no supported output.", usage: latestUsage) { return }
                fail(context: context, message: "The model returned no supported output.", status: .failed, finishReason: finishReason, usage: latestUsage)
            } else {
                let status: ChatMessageStatus = finishReason == "length" ? .truncated : .complete
                finish(context: context, status: status, finishReason: finishReason, usage: latestUsage)
            }
        } catch is CancellationError {
            guard owns(context.runID) else { return }
            contentCoalescer.flush()
            reasoningCoalescer.flush()
            detailCoalescer.flush()
            // Stopping a regeneration is a decision against the new reply:
            // put the original back. No failure phase, so no failure notice.
            if restoreRegeneration(
                context, message: "Regeneration stopped. Your previous reply was kept.",
                usage: latestUsage, phase: .interrupted("cancelled")
            ) {
                return
            }
            finish(context: context, status: .interrupted, finishReason: "cancelled", usage: latestUsage)
        } catch {
            guard owns(context.runID) else { return }
            contentCoalescer.flush()
            reasoningCoalescer.flush()
            detailCoalescer.flush()
            if restoreRegeneration(context, message: error.localizedDescription, usage: latestUsage, discardedText: fullContent) { return }
            fail(context: context, message: error.localizedDescription, status: .interrupted, finishReason: finishReason, usage: latestUsage)
        }
    }

    /// Publishes streamed content. Publishes are already coalesced to frame
    /// cadence upstream (`streamFrameInterval` + `streamFlushCharacters`), so
    /// this stays a direct write: any extra gating here would hold visible
    /// text back and read as "not streaming".
    ///
    /// Checkpointing (SQLite writes) is NOT done here — it stays on its own
    /// 750ms timer via `checkpoint(context)`, because a disk write per frame
    /// janked layout on longer answers.
    private func publish(content: String, context: PlaygroundRunContext) {
        guard owns(context.runID),
            mutateMessage(
                context,
                mutation: { message in
                    // A later delta can extend the last grapheme (accent, ZWJ, CRLF).
                    // Scalar offsets preserve the exact suffix without normalization.
                    let delta = String(content.unicodeScalars.dropFirst(message.content.unicodeScalars.count))
                    message.recordTranscript(.text, text: delta)
                    message.content = content
                })
        else { return }
        streamingContent = content
        contentPublishCount += 1
        synchronizeActive(context.conversationID)
        checkpoint(context)
    }

    /// Track only active reasoning segments, not time spent showing an answer
    /// or using tools between Agent turns. Each boundary publishes once, while
    /// the many deltas inside a segment remain coalesced by the frame timer.
    ///
    /// Boundaries are stamped with the event's network arrival time, not the
    /// moment the main actor got around to processing it: a busy main actor
    /// drains queued events back to back and would otherwise collapse a long
    /// thinking phase into milliseconds.
    private func markReasoningStarted(_ context: PlaygroundRunContext, at instant: Date = Date()) {
        guard owns(context.runID), reasoningActiveRunID != context.runID else { return }
        reasoningActiveRunID = context.runID
        _ = mutateMessage(context) { message in
            message.reasoningStartedAt = instant
        }
    }

    private func freezeReasoningDuration(_ context: PlaygroundRunContext, at instant: Date = Date()) {
        guard owns(context.runID), reasoningActiveRunID == context.runID else { return }
        reasoningActiveRunID = nil
        _ = mutateMessage(context) { message in
            guard let start = message.reasoningStartedAt else { return }
            message.reasoningDuration =
                (message.reasoningDuration ?? 0)
                + max(0, instant.timeIntervalSince(start))
        }
    }

    /// Publishes streamed chain-of-thought. Kept separate from `publish` so
    /// reasoning never triggers a SQLite checkpoint — it can be very large and
    /// is not worth persisting on every frame.
    private func publishReasoning(_ reasoning: String, context: PlaygroundRunContext) {
        guard owns(context.runID) else { return }
        _ = mutateMessage(
            context,
            mutation: { message in
                let delta = String(reasoning.unicodeScalars.dropFirst((message.reasoning ?? "").unicodeScalars.count))
                message.recordTranscript(.reasoning, text: delta)
                message.reasoning = reasoning
            })
        synchronizeActive(context.conversationID)
    }

    /// Opaque reasoning blocks are wire state, not visible text. Coalesce their
    /// model writes alongside display reasoning so dense detail streams cannot
    /// invalidate the full conversation once per token.
    private func publishReasoningDetails(_ details: [ReasoningDetail], context: PlaygroundRunContext) {
        guard owns(context.runID) else { return }
        _ = mutateMessage(context, mutation: { $0.reasoningDetails = details })
    }

    private func finish(
        context: PlaygroundRunContext,
        status: ChatMessageStatus,
        finishReason: String?,
        usage: ChatUsage?
    ) {
        guard owns(context.runID) else { return }
        freezeReasoningDuration(context)
        _ = mutateMessage(
            context,
            mutation: {
                $0.status = status
                $0.finishReason = finishReason
            })
        apply(usage: usage, to: context)
        runState.phase = status == .complete ? .completed : .interrupted(finishReason)
        terminalCleanup(context)
    }

    private func fail(
        context: PlaygroundRunContext,
        message: String,
        status: ChatMessageStatus,
        finishReason: String?,
        usage: ChatUsage?
    ) {
        guard owns(context.runID) else { return }
        freezeReasoningDuration(context)
        _ = mutateMessage(
            context,
            mutation: {
                $0.status = status
                $0.finishReason = finishReason
                $0.errorMessage = message
            })
        lastError = message
        lastErrorConversationID = context.conversationID
        apply(usage: usage, to: context)
        runState.phase = status == .failed ? .failed(message) : .interrupted(message)
        terminalCleanup(context)
    }

    /// Restores the replaced assistant message of a regeneration that did not
    /// complete — failed, cancelled, or empty — whether or not new text had
    /// already streamed. The attempt still consumed tokens, so its usage
    /// reaches the conversation totals and the ledger, but not the restored
    /// reply's own usage footer (that describes the original answer).
    ///
    /// Wave 2 (CHAT-6, alternatives): a successful regeneration will push the
    /// backup into the reply's alternatives instead of discarding it in
    /// `terminalCleanup`; this restore path stays as is.
    @discardableResult
    private func restoreRegeneration(
        _ context: PlaygroundRunContext,
        message: String,
        usage: ChatUsage?,
        discardedText: String = "",
        phase: PlaygroundRunPhase? = nil
    ) -> Bool {
        guard let backup = regenerationBackups.removeValue(forKey: context.runID),
            mutateMessage(context, mutation: { $0 = backup })
        else { return false }
        reasoningActiveRunID = nil
        let notice = discardedText.isEmpty || phase != nil ? message : "\(message) Your previous reply was kept."
        lastError = notice
        lastErrorConversationID = context.conversationID
        apply(usage: usage, to: context, attachToMessage: false)
        runState.phase = phase ?? .failed(notice)
        terminalCleanup(context)
        return true
    }

    /// True while a regeneration has produced nothing visible yet: the
    /// original reply's stored row must not be overwritten by an empty one.
    private func regenerationAwaitingOutput(_ context: PlaygroundRunContext) -> Bool {
        guard regenerationBackups[context.runID] != nil,
            let message = conversations.first(where: { $0.id == context.conversationID })?
                .messages.first(where: { $0.id == context.assistantMessageID })
        else { return false }
        return message.content.isEmpty && (message.images ?? []).isEmpty
    }

    private func apply(usage: ChatUsage?, to context: PlaygroundRunContext, attachToMessage: Bool = true) {
        let index = conversations.firstIndex(where: { $0.id == context.conversationID })
        // Stable run IDs keep model accounting idempotent. Mixed Agent usage
        // gets separate priced/unpriced rows, retaining its known lower bound
        // and request counts without re-recording independently billed helpers.
        (usageLedger ?? .shared).record(
            context.mode == .agent ? .agent : .chat,
            model: index.map { conversations[$0].modelId } ?? "",
            usage: usage,
            eventID: context.runID.uuidString)
        guard let usage, let index else { return }
        lastUsage = usage
        conversations[index].totalCost += usage.knownCostSubtotal
        // Provider-supplied: an absurd count must saturate, not trap.
        let (tokens, overflowed) = conversations[index].totalTokens.addingReportingOverflow(usage.totalTokens ?? 0)
        conversations[index].totalTokens = overflowed ? .max : tokens
        let elapsed = max(Date().timeIntervalSince(context.startedAt), 0.001)
        if let completion = usage.completionTokens {
            tokensPerSecond = Double(completion) / elapsed
        }
        if attachToMessage,
            let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == context.assistantMessageID })
        {
            conversations[index].messages[messageIndex].usage = MessageUsage(usage, elapsed: elapsed)
        }
        synchronizeActive(context.conversationID)
    }

    /// Crash-safety snapshot while a run streams: upserts the conversation row
    /// and only the rows this run touches (assistant + inserted tool results).
    /// Start and terminal cleanup use the same incremental path; full
    /// rewrites are reserved for operations that remove rows.
    private func checkpoint(_ context: PlaygroundRunContext, force: Bool = false) {
        guard owns(context.runID) else { return }
        let now = ContinuousClock.now
        if !force, let lastCheckpoint {
            let elapsed = lastCheckpoint.duration(to: now)
            if elapsed < Self.streamCheckpointInterval {
                scheduleTrailingCheckpoint(context, after: Self.streamCheckpointInterval - elapsed)
                return
            }
        }
        trailingCheckpoint?.cancel()
        trailingCheckpoint = nil
        guard let conversation = conversations.first(where: { $0.id == context.conversationID }) else { return }
        let rows = checkpointRows(context)
        guard !rows.isEmpty else { return }
        do {
            try store.saveCheckpoint(
                rows, of: .init(conversation: conversation, agentHistory: agentHistories[context.conversationID] ?? [])
            )
            runUnsavedMessageIDs.subtract(rows)
        } catch {
            ORBLog.db.error("checkpoint save failed error=\(ORBLog.kind(of: error), privacy: .public)")
            lastError = "Could not save conversation: \(error.localizedDescription)"
        }
        lastCheckpoint = now
    }

    private func scheduleTrailingCheckpoint(_ context: PlaygroundRunContext, after delay: Duration) {
        guard trailingCheckpoint == nil else { return }
        trailingCheckpoint = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.trailingCheckpoint = nil
            self.checkpoint(context, force: true)
        }
    }

    private func resetCheckpointState() {
        trailingCheckpoint?.cancel()
        trailingCheckpoint = nil
        lastCheckpoint = nil
        runInsertedMessageIDs = []
        runUnsavedMessageIDs = []
    }

    /// Rows a checkpoint writes: the assistant reply plus tool rows not yet
    /// stored. An empty regeneration placeholder is left out so the stored
    /// original survives until new output exists.
    private func checkpointRows(_ context: PlaygroundRunContext) -> Set<UUID> {
        var rows = runUnsavedMessageIDs
        if !regenerationAwaitingOutput(context) { rows.insert(context.assistantMessageID) }
        return rows
    }

    private func terminalCleanup(_ context: PlaygroundRunContext) {
        logRunEnd(context)
        denyPendingApprovals()
        reasoningActiveRunID = nil
        agentContentCoalescer?.cancel()
        agentReasoningCoalescer?.cancel()
        agentDetailCoalescer?.cancel()
        agentToolPreviewCoalescer?.cancel()
        agentContentCoalescer = nil
        agentReasoningCoalescer = nil
        agentDetailCoalescer = nil
        agentToolPreviewCoalescer = nil
        agentToolPreviews.removeAll()
        synchronizeActive(context.conversationID)
        // After a restore the assistant row holds the original again, so it
        // is written back (it was never overwritten unless output arrived).
        regenerationBackups[context.runID] = nil
        trailingCheckpoint?.cancel()
        trailingCheckpoint = nil
        persistRows(context.conversationID, runInsertedMessageIDs.union([context.assistantMessageID]))
        runUnsavedMessageIDs = []
        streamingContent = ""
        activityLabel = ""
        streamTask = nil
        if let notice = Self.completionNotice(
            phase: runState.phase, mode: context.mode,
            conversationTitle: conversations.first(where: { $0.id == context.conversationID })?.title
        ) {
            StudioNotifier.shared.finished(section: context.mode.rawValue, title: notice.title, body: notice.body)
        }
    }

    /// One line per finished run: mode, outcome, finish reason, duration.
    /// Never the error text (it can echo provider or tool output).
    private func logRunEnd(_ context: PlaygroundRunContext) {
        let outcome: String
        switch runState.phase {
        case .completed: outcome = "completed"
        case .failed: outcome = "failed"
        case .interrupted: outcome = "interrupted"
        case .idle, .connecting, .streaming, .executingTool, .awaitingApproval, .stopping: outcome = "ended"
        }
        let finishReason = conversations.first(where: { $0.id == context.conversationID })?
            .messages.first(where: { $0.id == context.assistantMessageID })?.finishReason
        let elapsed = Int(Date().timeIntervalSince(context.startedAt) * 1_000)
        // swift-format-ignore
        ORBLog.stream.info("run end mode=\(context.mode.rawValue, privacy: .public) run=\(context.runID, privacy: .public) outcome=\(outcome, privacy: .public) finish=\(finishReason ?? "none", privacy: .public) after \(elapsed, privacy: .public) ms")
    }

    /// First-message title, capped at 44 characters with an ellipsis.
    static func derivedTitle(_ text: String) -> String {
        let flat = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return flat.count > 44 ? String(flat.prefix(44)) + "…" : flat
    }

    /// What the background notification says for a terminal phase. A user
    /// cancel posts nothing; failures and truncation say so instead of
    /// claiming the run "finished".
    static func completionNotice(
        phase: PlaygroundRunPhase, mode: PlaygroundMode, conversationTitle: String?
    ) -> (title: String, body: String)? {
        let name = conversationTitle ?? "Your run"
        switch phase {
        case .completed:
            return ("\(mode.rawValue) finished", conversationTitle ?? "Your run is complete.")
        case .failed(let message):
            return ("\(mode.rawValue) failed", "\(name): \(message)")
        case .interrupted(let reason):
            if reason == "cancelled" { return nil }
            return ("\(mode.rawValue) stopped early", reason.map { "\(name): \($0)" } ?? name)
        case .idle, .connecting, .streaming, .executingTool, .awaitingApproval, .stopping:
            return nil
        }
    }

    private func installApprovalHandler() {
        let presenter = approvalPresenter
        let approvals = approvals
        let handler: @Sendable (ApprovalCoordinator.Request) async -> ApprovalCoordinator.Decision = { [weak self] request in
            await self?.approvalPromptOpened(request)
            let decision = await presenter.present(request)
            await self?.approvalPromptClosed(request, decision: decision)
            return decision
        }
        Task { await approvals.setHandler(handler) }
    }

    /// The run is blocked on the user, not executing anything: say so in the
    /// status strip and the activity row (AGENT-3).
    private func approvalPromptOpened(_ request: ApprovalCoordinator.Request) {
        guard runState.isActive, runState.phase != .stopping, runState.context?.mode == .agent else { return }
        runState.phase = .awaitingApproval(request.toolName)
        activityLabel = PlaygroundRunPhase.awaitingApprovalLabel(tool: request.toolName)
    }

    private func approvalPromptClosed(_ request: ApprovalCoordinator.Request, decision: ApprovalCoordinator.Decision) {
        guard case .awaitingApproval = runState.phase else { return }
        // Further prompts may already be queued for the same turn.
        guard approvalPresenter.queue.current == nil else { return }
        runState.phase = .executingTool(request.toolName)
        switch decision {
        case .approved, .approvedForSession: activityLabel = "Running \(request.toolName)…"
        default: activityLabel = "Tool declined · continuing…"
        }
    }

    /// A cancelled or finished run never leaves a prompt behind, and a cancelled prompt is a denial.
    private func denyPendingApprovals() {
        approvalPresenter.denyAll()
        let approvals = approvals
        Task {
            await approvals.cancelPending()
            // "Approve for this run" never outlives the run.
            await approvals.revokeSessionApprovals()
        }
    }

    func stopStreaming() {
        guard let context = runState.context, runState.isActive else { return }
        runState.phase = .stopping
        activityLabel = "Stopping…"
        denyPendingApprovals()
        streamTask?.cancel()
        // The task owns the final interrupted transition and persistence.
        if streamTask == nil { finish(context: context, status: .interrupted, finishReason: "cancelled", usage: nil) }
    }

    func regenerateLastResponse(modelId: String, settings: GenerationSettings = .default) async {
        guard !isStreaming else { return }
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty else {
            lastError = "No API key configured. Add one in Settings → Accounts & Keys."
            return
        }
        guard let conversationID = activeConversation?.id,
            let index = conversations.firstIndex(where: { $0.id == conversationID }),
            let assistantIndex = conversations[index].messages.lastIndex(where: { $0.role == "assistant" }),
            let userIndex = conversations[index].messages[..<assistantIndex].lastIndex(where: { $0.role == "user" })
        else { return }
        let previousAssistant = conversations[index].messages[assistantIndex]
        let prompt = conversations[index].messages[userIndex].content
        conversations[index].modelId = modelId
        synchronizeActive(conversationID)
        _ = startDirectMessage(
            prompt,
            modelId: modelId,
            settings: settings,
            appendUser: false,
            replacingAssistant: previousAssistant
        )
    }

    // MARK: - Agent (streamed by NativeAgentRunner)

    func sendAgentMessage(
        _ text: String,
        modelId: String,
        workspace: String,
        fullComputerAccess: Bool,
        settings: GenerationSettings = .agentDefault,
        replacing edit: ConversationEdit? = nil
    ) async {
        await sendAgentMessage(
            text, modelId: modelId, workspace: workspace,
            mode: fullComputerAccess ? .fullComputerAccess : .webOnly,
            opMode: OPMode.isEnabled(), settings: settings, replacing: edit)
    }

    func sendAgentMessage(
        _ text: String,
        modelId: String,
        workspace: String,
        mode: AgentAccessMode,
        opMode: Bool,
        settings: GenerationSettings = .agentDefault,
        replacing edit: ConversationEdit? = nil
    ) async {
        guard !isStreaming else { lastError = "A generation is already running."; return }
        guard mode != .workspaceFiles || AgentAccessSelection.isValidWorkspace(workspace) else {
            lastError = "Choose an existing workspace folder before using Workspace Files."
            return
        }
        guard let apiKey = apiKeyProvider(), !apiKey.isEmpty else {
            lastError = "Add your OpenRouter API key in Settings → Accounts & Keys before using Agent mode."
            return
        }
        ModelRecentsStore().record(modelId)
        flushPendingEdits()
        prepareActiveConversation(modelId: modelId, mode: .agent)
        guard let conversationID = activeConversation?.id,
            let index = conversations.firstIndex(where: { $0.id == conversationID }),
            commitEdit(edit, in: conversationID)
        else { return }
        let userMessage = ChatMessage(role: "user", content: text)
        conversations[index].messages.append(userMessage)
        if conversations[index].messages.count == 1 { conversations[index].title = Self.derivedTitle(text) }
        let assistant = ChatMessage(role: "assistant", content: "", status: .streaming)
        conversations[index].messages.append(assistant)
        synchronizeActive(conversationID)
        persistRows(conversationID, [userMessage.id, assistant.id])
        let context = PlaygroundRunContext(runID: UUID(), conversationID: conversationID, assistantMessageID: assistant.id, mode: .agent, startedAt: Date())
        runState = .init(context: context, phase: .connecting)
        ORBLog.stream.info("run start mode=agent model=\(modelId, privacy: .public) run=\(context.runID, privacy: .public)")
        activityLabel = "Thinking…"
        lastError = nil
        streamingContent = ""
        tokensPerSecond = 0
        contentPublishCount = 0
        agentPendingContent = ""
        agentNeedsTurnSeparator = false
        agentReasoningContent = ""
        agentReasoningDetails = []
        agentCumulativeUsage = nil
        agentToolPreviews = []
        resetCheckpointState()
        agentContentCoalescer = StreamPublishCoalescer<String>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] content in
            self?.publishAgentContent(content, context: context)
        }
        agentReasoningCoalescer = StreamPublishCoalescer<String>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] reasoning in
            self?.publishReasoning(reasoning, context: context)
        }
        // A block count, not the array (see the chat path's detail coalescer).
        agentDetailCoalescer = StreamPublishCoalescer<Int>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] _ in
            guard let self else { return }
            self.publishReasoningDetails(self.agentReasoningDetails, context: context)
        }
        agentToolPreviewCoalescer = StreamPublishCoalescer<[AssembledAgentToolCall]>(
            interval: Self.streamFrameInterval,
            characterBackstop: Self.streamFlushCharacters
        ) { [weak self] calls in
            self?.publishAgentToolPreviews(calls, context: context)
        }
        let history = agentHistories[conversationID] ?? []
        let customPrompt = conversations[index].systemPrompt
        let effectiveOPMode = opMode && mode == .fullComputerAccess
        activeAgentAccess = AgentAccessSelection.snapshot(mode: mode, workspace: workspace, opMode: opMode)
        let mcpServers = mode == .fullComputerAccess ? mcpServerProvider() : []
        let policy = ToolPolicy.agentSession(mode: mode, mcpServers: mcpServers, opMode: effectiveOPMode)
        lastAgentPolicy = policy
        let orbControl: (@Sendable (String, String) async -> NativeAgentToolResult)? =
            effectiveOPMode
            ? makeORBControlExecutor() : nil
        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await NativeAgentRunner.run(
                    prompt: text, modelId: modelId, apiKey: apiKey, workspace: workspace,
                    fullComputerAccess: mode == .fullComputerAccess, history: history,
                    systemPromptOverride: customPrompt.isEmpty ? nil : customPrompt,
                    client: self.client,
                    maximumTurns: self.agentMaximumTurns,
                    toolExecutor: self.agentToolExecutor,
                    policy: policy,
                    approvals: effectiveOPMode ? nil : self.approvals,
                    missingApproval: effectiveOPMode ? .autoApprove : .deny,
                    settings: settings,
                    orbControl: orbControl,
                    onEvent: { event in
                        let arrival = NativeAgentRunner.eventArrival ?? Date()
                        await self.receiveAgent(event, context: context, at: arrival)
                    }
                )
                guard self.owns(context.runID) else { return }
                self.flushAgentStreams()
                // Note a force-summarized run so the user knows the answer was
                // capped rather than naturally concluded.
                // Preserve text the user already saw during earlier tool turns;
                // replacing it with only the final turn makes prose disappear.
                let visibleResponse =
                    self.agentPendingContent.hasSuffix(result.response)
                    ? self.agentPendingContent
                    : (self.agentPendingContent.isEmpty ? result.response : self.agentPendingContent + "\n\n" + result.response)
                let body =
                    result.hitToolBudget
                    ? visibleResponse + "\n\n---\n_Note: this run reached its tool-call budget, so the summary above may be incomplete._"
                    : visibleResponse
                _ = self.mutateMessage(
                    context,
                    mutation: { message in
                        message.recordTranscript(.text, text: String(body.unicodeScalars.dropFirst(message.content.unicodeScalars.count)))
                        message.content = body
                    })
                self.synchronizeActive(context.conversationID)
                self.agentHistories[conversationID] = result.history
                self.finish(
                    context: context,
                    status: result.finishReason == "length" ? .truncated : .complete,
                    finishReason: result.finishReason ?? "stop",
                    usage: result.usage
                )
            } catch is CancellationError {
                guard self.owns(context.runID) else { return }
                self.flushAgentStreams()
                self.rebuildAgentHistory(for: context.conversationID)
                self.finish(context: context, status: .interrupted, finishReason: "cancelled", usage: self.agentCumulativeUsage)
            } catch {
                guard self.owns(context.runID) else { return }
                self.flushAgentStreams()
                self.rebuildAgentHistory(for: context.conversationID)
                self.fail(context: context, message: error.localizedDescription, status: .failed, finishReason: nil, usage: self.agentCumulativeUsage)
            }
        }
    }

    private func receiveAgent(_ event: NativeAgentEvent, context: PlaygroundRunContext, at arrival: Date = Date()) {
        guard owns(context.runID) else { return }
        // Cancellation suppresses UI deltas, not billing already received by
        // an attempted model request. Cleanup persists this final snapshot.
        if case .usage(_, let cumulative) = event {
            agentCumulativeUsage = cumulative
            return
        }
        guard !Task.isCancelled else { return }
        switch event {
        case .modelTurnStarted:
            flushAgentStreams()
            freezeReasoningDuration(context, at: arrival)
            agentToolPreviewCoalescer?.flush()
            agentToolPreviews.removeAll(keepingCapacity: true)
            agentNeedsTurnSeparator = !agentPendingContent.isEmpty
            if runState.phase != .connecting { runState.phase = .connecting }
            activityLabel = "Thinking…"
        case .textDelta(let text):
            agentReasoningCoalescer?.flush()
            agentToolPreviewCoalescer?.flush()
            if !text.isEmpty { freezeReasoningDuration(context, at: arrival) }
            var addedCharacters = text.count
            if agentNeedsTurnSeparator && !text.isEmpty {
                agentPendingContent += "\n\n"
                agentNeedsTurnSeparator = false
                addedCharacters += 2
            }
            agentPendingContent += text
            agentContentCoalescer?.submit(agentPendingContent, addedCharacters: addedCharacters)
            if !text.isEmpty, activityLabel != "Writing response…" { activityLabel = "Writing response…" }
            if runState.phase != .streaming { runState.phase = .streaming }
        case .reasoningDelta(let text):
            agentContentCoalescer?.flush()
            agentToolPreviewCoalescer?.flush()
            if !text.isEmpty { markReasoningStarted(context, at: arrival) }
            agentReasoningContent += text
            agentReasoningCoalescer?.submit(agentReasoningContent, addedCharacters: text.count)
            if !text.isEmpty, activityLabel != "Thinking…" { activityLabel = "Thinking…" }
            if runState.phase != .streaming { runState.phase = .streaming }
        case .reasoningDetails(let details):
            agentReasoningDetails += details
            agentDetailCoalescer?.submit(agentReasoningDetails.count, addedCharacters: details.count)
        case .toolCallUpdated(let call):
            agentContentCoalescer?.flush()
            agentReasoningCoalescer?.flush()
            freezeReasoningDuration(context, at: arrival)
            let addedCharacters: Int
            if let index = agentToolPreviews.firstIndex(where: { $0.id == call.id }) {
                let previous = agentToolPreviews[index]
                // A coalescer hint only: `utf8.count` is O(1), `count` walks
                // every grapheme of the growing arguments on each fragment.
                addedCharacters =
                    max(0, call.arguments.utf8.count - previous.arguments.utf8.count)
                    + max(0, call.name.utf8.count - previous.name.utf8.count)
                agentToolPreviews[index] = call
            } else {
                addedCharacters = call.arguments.utf8.count + call.name.utf8.count
                agentToolPreviews.append(call)
            }
            agentToolPreviewCoalescer?.submit(agentToolPreviews, addedCharacters: addedCharacters)
        case .toolExecutionStarted(let call):
            agentToolPreviewCoalescer?.flush()
            _ = mutateMessage(
                context,
                mutation: { message in
                    guard var calls = message.toolCalls,
                        let index = calls.firstIndex(where: { $0.id == call.id })
                    else { return }
                    calls[index].isExecuting = true
                    message.toolCalls = calls
                })
            synchronizeActive(context.conversationID)
            runState.phase = .executingTool(call.name)
            activityLabel = "Running \(call.name)…"
        case .toolResult(let call, let result):
            agentToolPreviewCoalescer?.flush()
            // A call refused without a prompt (e.g. denied for the session)
            // must not leave the strip saying it waits for approval.
            if runState.phase.isAwaitingApproval { runState.phase = .executingTool(call.name) }
            _ = mutateMessage(
                context,
                mutation: { message in
                    guard var calls = message.toolCalls,
                        let index = calls.firstIndex(where: { $0.id == call.id })
                    else { return }
                    calls[index].result = result.content
                    calls[index].isError = result.isError
                    calls[index].isExecuting = false
                    message.toolCalls = calls
                })
            insertMessage(
                ChatMessage(role: "tool", content: result.content, toolCallId: call.id, toolName: call.name), before: context.assistantMessageID,
                conversationID: context.conversationID)
            // Persist on the same time budget as streamed content instead of
            // forcing a SQLite write per tool result — a tool-heavy run would
            // otherwise hit the disk once per call. The final state is always
            // flushed by terminalCleanup at completion.
            checkpoint(context)
            activityLabel = "Tool complete · continuing…"
        case .turnFinished:
            flushAgentStreams()
            freezeReasoningDuration(context, at: arrival)
            agentToolPreviewCoalescer?.flush()
        case .finalizing:
            flushAgentStreams()
            freezeReasoningDuration(context, at: arrival)
            // This tool-free summary starts a new model turn without
            // .modelTurnStarted; keep earlier visible prose as its own block.
            agentNeedsTurnSeparator = !agentPendingContent.isEmpty
            if runState.phase != .streaming { runState.phase = .streaming }
            activityLabel = "Wrapping up — summarizing results…"
        case .retrying(let label):
            flushAgentStreams()
            dropAbandonedToolCards(context)
            activityLabel = label
            if runState.phase != .connecting { runState.phase = .connecting }
        case .awaitingApproval(let call):
            // The card must exist before the sheet asks about it.
            agentContentCoalescer?.flush()
            agentReasoningCoalescer?.flush()
            agentToolPreviewCoalescer?.flush()
            freezeReasoningDuration(context, at: arrival)
            guard runState.phase != .stopping else { return }
            runState.phase = .awaitingApproval(call.name)
            activityLabel = PlaygroundRunPhase.awaitingApprovalLabel(tool: call.name)
        case .toolOutput(let call, let tail):
            // Live tail of a running command. The runner throttles these to a
            // few per second; `.toolResult` replaces it with the full result.
            var changed = false
            _ = mutateMessage(
                context,
                mutation: { message in
                    guard var calls = message.toolCalls,
                        let index = calls.firstIndex(where: { $0.id == call.id }),
                        calls[index].isExecuting, calls[index].result != tail
                    else { return }
                    calls[index].result = tail
                    message.toolCalls = calls
                    changed = true
                })
            if changed { synchronizeActive(context.conversationID) }
        default: break
        }
    }

    /// A retried turn re-emits its tool calls under new call ids, so the aborted
    /// attempt's cards would linger in the saved message with no result. Drops
    /// only cards whose execution never started — completed calls keep their
    /// results and their wire tool pairs — along with their transcript segments.
    private func dropAbandonedToolCards(_ context: PlaygroundRunContext) {
        // Stale partial previews must not be re-published with the next submit.
        agentToolPreviews.removeAll(keepingCapacity: true)
        var removedIDs = Set<String>()
        _ = mutateMessage(context) { message in
            guard let cards = message.toolCalls else { return }
            let abandoned = cards.filter { $0.result == nil && !$0.isExecuting }
            guard !abandoned.isEmpty else { return }
            removedIDs = Set(abandoned.map(\.id))
            message.toolCalls = cards.filter { !removedIDs.contains($0.id) }
            message.transcript?.removeAll { segment in
                segment.kind == .tool && segment.toolCallID.map { removedIDs.contains($0) } == true
            }
        }
        guard !removedIDs.isEmpty else { return }
        synchronizeActive(context.conversationID)
        checkpoint(context, force: true)
    }

    private func publishAgentToolPreviews(_ previews: [AssembledAgentToolCall], context: PlaygroundRunContext) {
        guard owns(context.runID), !previews.isEmpty else { return }
        _ = mutateMessage(context) { message in
            var cards = message.toolCalls ?? []
            for call in previews {
                message.recordTranscriptTool(call.id)
                if let index = cards.firstIndex(where: { $0.id == call.id }) {
                    // Updating arguments must not erase execution/result state.
                    cards[index].name = call.name
                    cards[index].arguments = call.arguments
                    cards[index].argumentsSummary = String(call.arguments.prefix(200))
                } else {
                    cards.append(
                        .init(
                            id: call.id, name: call.name,
                            argumentsSummary: String(call.arguments.prefix(200)),
                            arguments: call.arguments
                        ))
                }
            }
            message.toolCalls = cards
        }
        synchronizeActive(context.conversationID)
        if let last = previews.last { activityLabel = "Calling \(last.name)…" }
    }

    private func publishAgentContent(_ content: String, context: PlaygroundRunContext) {
        guard owns(context.runID) else { return }
        _ = mutateMessage(
            context,
            mutation: { message in
                // A later delta can extend the last grapheme (accent, ZWJ, CRLF).
                // Scalar offsets preserve the exact suffix without normalization.
                let delta = String(content.unicodeScalars.dropFirst(message.content.unicodeScalars.count))
                message.recordTranscript(.text, text: delta)
                message.content = content
            })
        streamingContent = content
        contentPublishCount += 1
        synchronizeActive(context.conversationID)
        checkpoint(context)
    }

    private func flushAgentStreams() {
        agentContentCoalescer?.flush()
        agentReasoningCoalescer?.flush()
        agentDetailCoalescer?.flush()
        agentToolPreviewCoalescer?.flush()
    }

    private func makeORBControlExecutor() -> @Sendable (String, String) async -> NativeAgentToolResult {
        { [weak self] name, arguments in
            await MainActor.run { [weak self] () -> NativeAgentToolResult in
                guard let self else { return NativeAgentToolResult(content: "ORB is shutting down.", isError: true) }
                return ORBControlTools.execute(name: name, argumentsJSON: arguments, host: self)
            }
        }
    }

    /// Chat replay history. Failed or empty assistant turns are display-only:
    /// strict providers reject an empty assistant message, and a failed
    /// partial answer is not something the model actually said. Image-only
    /// replies are skipped too: they would replay as an empty string.
    ///
    /// An assistant turn is replayed only as the answer to the user turn just
    /// before it. Deleting a user message can leave its reply orphaned; two
    /// assistant turns in a row (or a leading one) are not something the
    /// conversation actually contained, so the orphan is not sent.
    static func wireHistory(_ messages: [ChatMessage]) -> [ChatMessage] {
        var result: [ChatMessage] = []
        for message in messages {
            switch message.role {
            case "assistant":
                guard Self.isReplayableAssistant(message), result.last?.role == "user" else { continue }
                result.append(message)
            case "user":
                result.append(message)
            default:
                continue
            }
        }
        return result
    }

    static func isReplayableAssistant(_ message: ChatMessage) -> Bool {
        guard message.role == "assistant" else { return false }
        if message.status == .failed || message.status == .streaming { return false }
        return !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func owns(_ runID: UUID) -> Bool { runState.context?.runID == runID }

    private func mutateMessage(_ context: PlaygroundRunContext, mutation: (inout ChatMessage) -> Void) -> Bool {
        guard let conversationIndex = conversations.firstIndex(where: { $0.id == context.conversationID }),
            let messageIndex = conversations[conversationIndex].messages.firstIndex(where: { $0.id == context.assistantMessageID })
        else { return false }
        mutation(&conversations[conversationIndex].messages[messageIndex])
        return true
    }

    private func insertMessage(_ message: ChatMessage, before messageID: UUID, conversationID: UUID) {
        guard let conversationIndex = conversations.firstIndex(where: { $0.id == conversationID }),
            let messageIndex = conversations[conversationIndex].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        conversations[conversationIndex].messages.insert(message, at: messageIndex)
        runInsertedMessageIDs.insert(message.id)
        runUnsavedMessageIDs.insert(message.id)
        synchronizeActive(conversationID)
    }

    private func synchronizeActive(_ conversationID: UUID) {
        guard activeConversation?.id == conversationID,
            let conversation = conversations.first(where: { $0.id == conversationID })
        else { return }
        activeConversation = conversation
    }

    private func rebuildAgentHistory(for conversationID: UUID) {
        guard let conversation = conversations.first(where: { $0.id == conversationID }) else { return }
        agentHistories[conversationID] = agentHistory(for: conversation)
    }

    private func agentHistory(for conversation: ChatConversation) -> [AgentAPIMessage] {
        // Only the Agent send path replays this. Building it for a Chat
        // session stored every attachment a second time (base64) in the
        // conversation row, and every later save re-encoded it.
        guard conversation.mode == .agent else { return [] }
        let toolResults = conversation.messages.reduce(into: [String: ChatMessage]()) { results, message in
            guard message.role == "tool", let id = message.toolCallId, results[id] == nil else { return }
            results[id] = message
        }
        var history: [AgentAPIMessage] = []
        // One assistant run answers one user message; a reply whose question
        // was deleted (or a leading reply) is an orphan and is not replayed.
        var awaitingAnswer = false
        for message in conversation.messages {
            if message.role == "user" {
                history.append(wireMessage(for: message))
                awaitingAnswer = true
                continue
            }
            guard message.role == "assistant", awaitingAnswer else { continue }
            awaitingAnswer = false
            let pairedCalls = (message.toolCalls ?? []).filter { toolResults[$0.id] != nil }
            if !pairedCalls.isEmpty {
                let apiCalls = pairedCalls.map { call in
                    AgentToolCall(
                        id: call.id,
                        type: "function",
                        function: .init(name: call.name, arguments: call.arguments ?? call.argumentsSummary)
                    )
                }
                // Reasoning blocks are stored per *message* (merged across every
                // model turn of the run), so replaying them here would splice
                // unrelated, partly unsigned blocks into one turn and the
                // provider answers HTTP 400. They are a continuity hint only.
                history.append(
                    .init(
                        role: "assistant",
                        content: nil,
                        toolCalls: apiCalls
                    ))
                for call in pairedCalls {
                    guard let result = toolResults[call.id] else { continue }
                    history.append(.init(role: "tool", content: result.content, toolCallId: call.id, name: call.name))
                }
            }
            if !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, message.status != .failed {
                history.append(
                    .init(
                        role: "assistant",
                        content: message.content
                    ))
            }
        }
        return history
    }

    private func persist(_ conversationID: UUID) {
        if pendingPromptSave?.conversationID == conversationID {
            pendingPromptSave?.task.cancel()
            pendingPromptSave = nil
        }
        do { try saveRecord(conversationID) } catch { lastError = "Could not save conversation: \(error.localizedDescription)" }
    }

    /// Conversation row plus just `rows` (CORE-4). No rows → the conversation
    /// row alone. Never deletes or rewrites other messages.
    private func persistRows(_ conversationID: UUID, _ rows: Set<UUID>) {
        if pendingPromptSave?.conversationID == conversationID {
            pendingPromptSave?.task.cancel()
            pendingPromptSave = nil
        }
        guard !rows.isEmpty else { persistMeta(conversationID); return }
        guard let conversation = conversations.first(where: { $0.id == conversationID }) else { return }
        do {
            try store.saveMessages(rows, of: .init(conversation: conversation, agentHistory: agentHistories[conversationID] ?? []))
        } catch {
            lastError = "Could not save conversation: \(error.localizedDescription)"
        }
    }

    /// Conversation row only (title/model/prompt/totals) — no message rows.
    private func persistMeta(_ conversationID: UUID) {
        guard let conversation = conversations.first(where: { $0.id == conversationID }) else { return }
        do { try store.saveConversationMeta(.init(conversation: conversation, agentHistory: agentHistories[conversationID] ?? [])) } catch {
            lastError = "Could not save conversation: \(error.localizedDescription)"
        }
    }

    private func saveRecord(_ conversationID: UUID) throws {
        guard let conversation = conversations.first(where: { $0.id == conversationID }) else { return }
        try store.saveRecord(.init(conversation: conversation, agentHistory: agentHistories[conversationID] ?? []))
    }

    func formattedCost(_ cost: Double) -> String {
        cost < 0.01 ? String(format: "$%.4f", cost) : String(format: "$%.2f", cost)
    }

    // MARK: - Multimodal wire mapping

    /// Maps a UI `ChatMessage` to its wire form. Messages carrying attachment
    /// parts encode as a content-part array (text first, then attachments);
    /// plain messages stay strings so provider cache keys don't churn.
    private func wireMessage(for message: ChatMessage) -> AgentAPIMessage {
        if let parts = message.parts, !parts.isEmpty {
            var all: [MessageContentPart] = []
            if !message.content.isEmpty { all.append(.textPart(message.content)) }
            all += parts
            return .init(role: message.role, parts: all)
        }
        // Reasoning details ride along so chat continuation keeps the same
        // wire state the agent loop does (F07).
        return .init(role: message.role, content: message.content, reasoningDetails: message.reasoningDetails)
    }
}

/// Removes its `NotificationCenter` observer when released.
private final class NotificationObserverToken: @unchecked Sendable {
    private let token: any NSObjectProtocol
    init(_ token: any NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}
