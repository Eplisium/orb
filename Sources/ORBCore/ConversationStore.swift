import Foundation

package struct StoredConversation {
    package var conversation: ChatConversation
    package var agentHistory: [AgentAPIMessage]

    package init(conversation: ChatConversation, agentHistory: [AgentAPIMessage]) {
        self.conversation = conversation
        self.agentHistory = agentHistory
    }
}

@MainActor
package protocol ConversationStore: AnyObject {
    func loadRecords() throws -> [StoredConversation]
    func saveRecord(_ record: StoredConversation) throws
    func removeConversation(_ id: UUID) throws
    func removeMessage(_ id: UUID) throws
    func recoverInterruptedRecords() throws
    /// Writes only the conversation row (title, model, prompt, totals,
    /// agent history) — never the message rows.
    func saveConversationMeta(_ record: StoredConversation) throws
    /// Upserts the conversation row plus just the listed messages at their
    /// current positions. Streaming checkpoints use this so a long chat with
    /// base64 attachments is not deleted and rewritten every 750ms.
    func saveMessages(_ messageIDs: Set<UUID>, of record: StoredConversation) throws
    /// `saveMessages` for a checkpoint taken while a run streams. The agent
    /// history cannot change during a run, so a store may leave the stored
    /// one untouched instead of encoding and rewriting it every time.
    func saveCheckpoint(_ messageIDs: Set<UUID>, of record: StoredConversation) throws
    /// Loads only one mode's conversations (nil = all).
    func loadRecords(mode: PlaygroundMode?) throws -> [StoredConversation]
}

extension ConversationStore {
    // Conservative fallbacks for simple stores (tests): a full rewrite is
    // always correct, just slower.
    func saveConversationMeta(_ record: StoredConversation) throws { try saveRecord(record) }
    func saveMessages(_ messageIDs: Set<UUID>, of record: StoredConversation) throws { try saveRecord(record) }
    func saveCheckpoint(_ messageIDs: Set<UUID>, of record: StoredConversation) throws { try saveMessages(messageIDs, of: record) }
    func loadRecords(mode: PlaygroundMode?) throws -> [StoredConversation] {
        let all = try loadRecords()
        guard let mode else { return all }
        return all.filter { $0.conversation.mode == mode }
    }
}

@MainActor
package final class DatabaseConversationStore: ConversationStore {
    private let database: DatabaseManager

    package init(database: DatabaseManager = .shared) { self.database = database }

    package func loadRecords() throws -> [StoredConversation] { try loadRecords(mode: nil) }

    package func loadRecords(mode: PlaygroundMode?) throws -> [StoredConversation] {
        // Build the entire result locally. Any prepare/step failure throws
        // before ChatService can install an empty or partially loaded record.
        // Two queries in total (not one per conversation), under one lock so
        // a concurrent writer cannot land between them.
        try database.locked {
            let items = try database.loadConversationsChecked(mode: mode)
            let messages = try database.loadMessagesGroupedChecked(mode: mode)
            let decoder = JSONDecoder()
            return items.map { item in
                var conversation = item.conversation
                conversation.messages = messages[conversation.id] ?? []
                let history: [AgentAPIMessage]
                do {
                    history = try decoder.decode([AgentAPIMessage].self, from: Data(item.agentHistoryJSON.utf8))
                } catch {
                    // The session still opens, but its next Agent prompt goes
                    // out without prior wire context: leave a trace.
                    ORBLog.db.error("agent history undecodable error=\(ORBLog.kind(of: error), privacy: .public)")
                    history = []
                }
                return StoredConversation(conversation: conversation, agentHistory: history)
            }
        }
    }

    package func saveRecord(_ record: StoredConversation) throws {
        let data = try JSONEncoder().encode(record.agentHistory)
        guard let json = String(data: data, encoding: .utf8) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        try database.saveConversationRecordChecked(record.conversation, agentHistoryJSON: json)
    }

    package func saveConversationMeta(_ record: StoredConversation) throws {
        try database.saveConversationChecked(record.conversation, agentHistoryJSON: try Self.historyJSON(record.agentHistory))
    }

    package func saveMessages(_ messageIDs: Set<UUID>, of record: StoredConversation) throws {
        try database.saveConversationMessagesChecked(
            record.conversation, agentHistoryJSON: try Self.historyJSON(record.agentHistory), messages: Self.rows(messageIDs, of: record)
        )
    }

    package func saveCheckpoint(_ messageIDs: Set<UUID>, of record: StoredConversation) throws {
        // nil history: the stored `agent_history_json` stays as it is.
        try database.saveConversationMessagesChecked(record.conversation, agentHistoryJSON: nil, messages: Self.rows(messageIDs, of: record))
    }

    private static func rows(_ messageIDs: Set<UUID>, of record: StoredConversation) -> [(message: ChatMessage, sortOrder: Int)] {
        record.conversation.messages.enumerated()
            .filter { messageIDs.contains($0.element.id) }
            .map { (message: $0.element, sortOrder: $0.offset) }
    }

    private static func historyJSON(_ history: [AgentAPIMessage]) throws -> String {
        let data = try JSONEncoder().encode(history)
        guard let json = String(data: data, encoding: .utf8) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        return json
    }

    package func removeConversation(_ id: UUID) throws { try database.deleteConversationChecked(id) }
    package func removeMessage(_ id: UUID) throws { try database.deleteMessageChecked(id) }
    package func recoverInterruptedRecords() throws { try database.markStreamingMessagesInterruptedChecked() }
}
