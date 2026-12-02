import Foundation
import ORBCore

// MARK: - ChatService conformance

extension ChatService: ORBControlHost {
    var controlConversations: [ChatConversation] { conversations }
    var controlRunningConversationID: UUID? { runState.isActive ? runState.context?.conversationID : nil }
    var controlDefaults: UserDefaults { .standard }

    func controlRename(_ id: UUID, to title: String) -> Bool { renameConversation(id, to: title) }

    func controlSetSystemPrompt(_ prompt: String, for id: UUID) -> Bool {
        guard let conversation = conversations.first(where: { $0.id == id }) else { return false }
        updateSystemPrompt(prompt, for: conversation)
        flushPendingEdits()
        return true
    }

    func controlDelete(_ id: UUID) -> Bool {
        guard let conversation = conversations.first(where: { $0.id == id }) else { return false }
        deleteConversation(conversation)
        return !conversations.contains { $0.id == id }
    }

    func controlMCPConfigs() -> [MCPServerConfig] { mcpServerProvider() }
    func controlSaveMCPConfigs(_ configs: [MCPServerConfig]) { MCPRegistry.saveConfigs(configs) }
}
