import ORBCore
import ORBDesign
import SwiftUI

// MARK: - Conversation modes
//
// Chat and Agent share one screen (`ConversationScreen`). What differs is
// either data (`ConversationModeSpec`: copy, storage keys, switches) or a
// small mode-specific part supplied by a `ConversationScreenMode`.

/// Copy, storage keys and switches that differ between Chat and Agent.
struct ConversationModeSpec {
    let playgroundMode: PlaygroundMode
    /// Prefix of the app-lifetime `StudioState` keys (`ChatView.messageText`…).
    let storagePrefix: String
    let pinKey: String
    let defaultModelKey: String
    let accent: Color
    /// Opacity of the accent glow behind the screen.
    let backgroundGlow: Double

    // Sidebar
    let sidebarTitle: String
    let sidebarSubtitle: String
    let sidebarIcon: String
    let newSessionLabel: String
    let newSessionIcon: String
    let rowIcon: String
    /// Footer status while this mode streams in a different session.
    let otherSessionStatus: String
    let readyStatus: String

    // Header
    let untitledTitle: String
    let headerSubtitle: String
    let headerSubtitleIcon: String
    let modelPickerHelp: String?
    let pickerDefaultLabel: String

    // Transcript
    let assistantName: String
    /// Agent tool results already render inside their tool-call cards, so the
    /// separate role:"tool" transcript messages are hidden there.
    let hidesToolMessages: Bool
    let showsToolCalls: Bool
    let bottomAnchorID: String
    let followKeyCountsImages: Bool

    // Composer
    let attachHelp: String
    let sendLabel: String
    let stopLabel: String
    let missingKeyError: String
    /// ↑ in an empty composer edits the last message you sent.
    let editsLastMessageOnUpArrow: Bool

    // Conversation menu
    let offersModelShortcut: Bool
    let offersFind: Bool
}

/// A draft may change while files are being read off the main actor. Never
/// hand the prepared contents to a different session, model or edit.
struct PreparedMessageTarget: Equatable {
    let conversationID: UUID?
    let activeModelID: String?
    let modelID: String
    let editID: UUID?

    init(activeConversation: ChatConversation?, modelID: String, editID: UUID?) {
        conversationID = activeConversation?.id
        // New Session may reuse an empty conversation before the picker updates.
        activeModelID = activeConversation?.modelId
        self.modelID = modelID
        self.editID = editID
    }
}

/// What a mode can see and change on the shared screen.
@MainActor
struct ConversationScreenContext {
    let viewModel: BrowserViewModel
    let chatService: ChatService
    let messageText: Binding<String>
    let pendingEdit: Binding<ChatService.ConversationEdit?>
    let isPreparingAttachments: Binding<Bool>
    let showSettings: Binding<Bool>
    let requireCommandToSend: Binding<Bool>
    let composerFocus: FocusState<Bool>.Binding
    let hasAPIKeyProvider: () -> Bool
    let currentModelIdProvider: () -> String
    let activeEditProvider: () -> (edit: ChatService.ConversationEdit, replacedCount: Int)?
    let openModelPicker: () -> Void

    var hasAPIKey: Bool { hasAPIKeyProvider() }
    var currentModelId: String { currentModelIdProvider() }
    var currentModel: ModelInfo? { viewModel.api.models.first { $0.id == currentModelId } }
    var activeEdit: (edit: ChatService.ConversationEdit, replacedCount: Int)? { activeEditProvider() }

    var sendTarget: PreparedMessageTarget {
        PreparedMessageTarget(activeConversation: chatService.activeConversation, modelID: currentModelId, editID: pendingEdit.wrappedValue?.messageID)
    }

    func focusComposer() { composerFocus.wrappedValue = true }

    func insertStarter(_ text: String) {
        let draft = messageText.wrappedValue
        messageText.wrappedValue = draft.isEmpty ? text : text + "\n\n" + draft
        focusComposer()
    }
}

/// The mode-specific half of the conversation screen. Conformers are
/// `DynamicProperty` structs, so their `@AppStorage` / `@StudioState` /
/// `@State` live in the screen's view graph like the screen's own state.
@MainActor
protocol ConversationScreenMode: DynamicProperty {
    associatedtype HeaderAccessories: View
    associatedtype SettingsSections: View
    associatedtype SettingsSheet: View
    associatedtype RunBanner: View
    associatedtype ActivityRow: View
    associatedtype ComposerAccessories: View
    associatedtype ComposerTools: View
    associatedtype Decoration: ViewModifier

    var spec: ConversationModeSpec { get }

    // MARK: Views
    /// Header items between the title and the session actions.
    @ViewBuilder func headerAccessories(_ screen: ConversationScreenContext) -> HeaderAccessories
    /// Inspector content under the "<Mode> Settings" title.
    @ViewBuilder func settingsSections(_ screen: ConversationScreenContext) -> SettingsSections
    /// Sheet the settings inspector can open (All Parameters / MCP Servers).
    var settingsSheetIsPresented: Binding<Bool> { get }
    @ViewBuilder func settingsSheet(_ screen: ConversationScreenContext) -> SettingsSheet
    /// Strip between the error banner and the transcript.
    @ViewBuilder func runBanner(_ screen: ConversationScreenContext) -> RunBanner
    @ViewBuilder func activityRow(isActive: Bool, _ screen: ConversationScreenContext) -> ActivityRow
    func welcome(_ screen: ConversationScreenContext) -> PlaygroundWelcome
    /// Composer rows above the edit banner (attachments, notices).
    @ViewBuilder func composerAccessories(_ screen: ConversationScreenContext) -> ComposerAccessories
    /// Composer toolbar items after the attach button.
    @ViewBuilder func composerTools(_ screen: ConversationScreenContext) -> ComposerTools
    func composerFootnote() -> (text: String, color: Color)
    /// Applied to the main column after the settings inspector.
    func decoration(_ screen: ConversationScreenContext) -> Decoration

    // MARK: Behaviour
    /// The picker's "Tool-capable only" switch; nil hides it (Chat).
    var toolCapableFilter: Binding<Bool>? { get }
    func preferredModelId(viewModel: BrowserViewModel, storedDefault: String) -> String
    func placeholder(currentModelId: String) -> String
    func runningStatus(_ chatService: ChatService) -> String
    /// True when attachments alone make a sendable message.
    var hasSendableAttachments: Bool { get }
    /// Includes attachments that cannot be sent without text (Agent).
    var hasDraftAttachments: Bool { get }
    func contextGauge(_ screen: ConversationScreenContext) -> ContextGauge?
    /// Sends the composer content (slash commands and the key/canSend guard
    /// already handled). `edit` is the edit being sent, if any.
    func send(_ screen: ConversationScreenContext, replacing edit: ChatService.ConversationEdit?)
    func regenerateAction(
        for message: ChatMessage, in conversation: ChatConversation, running: Bool,
        _ screen: ConversationScreenContext
    ) -> (() -> Void)?
    func didBeginEdit(_ edit: ChatService.ConversationEdit)
    func didEndEdit()
    func clearAttachments()
    func modelSelectionDidChange(_ screen: ConversationScreenContext)
    func attachPasted(_ urls: [URL], _ screen: ConversationScreenContext)
    /// Drop onto the composer (streaming and empty drops already refused).
    func attachDropped(_ urls: [URL], _ screen: ConversationScreenContext) -> Bool
    func chooseAttachments(_ screen: ConversationScreenContext)
}

// MARK: - Shared settings pieces

/// The optional per-session system prompt editor in both settings inspectors.
struct ConversationSystemPromptSection: View {
    var chatService: ChatService
    let caption: String
    /// Agent disables the editor until a session exists.
    var disabledWithoutConversation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("SYSTEM PROMPT (OPTIONAL)")
                .orbFont(size: 11, weight: .bold)
                .foregroundStyle(.secondary)
            TextEditor(
                text: Binding(
                    get: { chatService.activeConversation?.systemPrompt ?? "" },
                    set: { value in
                        if let conversation = chatService.activeConversation {
                            chatService.updateSystemPrompt(value, for: conversation)
                        }
                    }
                )
            )
            .orbFont(size: 11)
            .frame(height: 80)
            .disabled(disabledWithoutConversation && chatService.activeConversation == nil)
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The "Require ⌘↩ to send" switch both inspectors carry.
struct RequireCommandToSendToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Require ⌘↩ to send", isOn: $isOn)
            .font(.caption)
            .help("When on, Return inserts a new line and ⌘↩ sends.")
    }
}
