import AppKit
import ORBCore

extension ConversationExporter {
    // MARK: Save panel

    /// Asks for a destination and writes the export. Returns an error message
    /// for the caller to surface, or nil on success/cancel.
    @MainActor
    static func saveWithPanel(_ conversation: ChatConversation, as format: Format) -> String? {
        let panel = NSSavePanel()
        panel.title = format == .markdown ? "Export Conversation" : "Export Conversation as JSON"
        panel.nameFieldStringValue = "\(conversation.title).\(format.fileExtension)"
        panel.allowedContentTypes = [format.contentType]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try export(conversation, as: format).write(to: url, options: .atomic)
            return nil
        } catch {
            return "Could not export conversation: \(error.localizedDescription)"
        }
    }
}
