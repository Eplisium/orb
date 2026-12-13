import AppKit
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

/// A polished OpenRouter chat playground — direct model conversations with
/// streaming, temperature/max-token controls, and live cost tracking.
/// The screen itself is the shared `ConversationScreen`; Chat's own parts
/// are in `ChatConversationMode`.
struct ChatView: View {
    let viewModel: BrowserViewModel
    let chatService: ChatService

    var body: some View {
        ConversationScreen(mode: ChatConversationMode(), viewModel: viewModel, chatService: chatService)
    }
}

/// Keep the existing quick preference keys authoritative for sampling. The
/// sheet edits this same projection, including whole-value writes on reset.
@MainActor
struct ChatSamplingSettings {
    @Binding var advanced: GenerationSettings
    @Binding var temperature: Double
    @Binding var modelDefault: Bool
    @Binding var maxTokens: Double

    var quickTemperature: Binding<Double> {
        Binding(
            get: { temperature },
            set: {
                temperature = $0; modelDefault = false
            })
    }

    var request: Binding<GenerationSettings> {
        Binding(
            get: {
                var settings = advanced
                settings.temperature = QuickSampling(temperature: modelDefault ? nil : temperature).requestTemperature
                settings.maxTokens = maxTokens > 0 ? Int(exactly: maxTokens.rounded(.towardZero)) : nil
                return settings
            },
            set: { settings in
                // Turning temperature off preserves the last slider position.
                if let value = settings.temperature, value != temperature { temperature = value }
                let useDefault = settings.temperature == nil
                if modelDefault != useDefault { modelDefault = useDefault }
                let cap = Double(settings.maxTokens ?? 0)
                if maxTokens != cap { maxTokens = cap }
                advanced = settings
            })
    }
}

/// Chat's half of the conversation screen: temperature / max-token and
/// advanced settings, the all-models picker, chat starters, file attachments
/// sent as content parts, continue-after-truncation, and direct sends.
struct ChatConversationMode: ConversationScreenMode {
    static let spec = ConversationModeSpec(
        playgroundMode: .chat,
        storagePrefix: "ChatView",
        pinKey: "orb.pinned.chat",
        defaultModelKey: PlaygroundModelDefaults.chatKey,
        accent: PlaygroundTheme.chatAccent,
        backgroundGlow: 0.08,
        sidebarTitle: "Chat",
        sidebarSubtitle: "Direct model chat",
        sidebarIcon: "bubble.left.fill",
        newSessionLabel: "New Chat",
        newSessionIcon: "square.and.pencil",
        rowIcon: "bubble.left",
        otherSessionStatus: "Generating in another session…",
        readyStatus: "OpenRouter ready",
        untitledTitle: "New Chat",
        headerSubtitle: "Chat",
        headerSubtitleIcon: "bubble.left",
        modelPickerHelp: "Choose a model (⌘L)",
        pickerDefaultLabel: "Chat",
        assistantName: "Assistant",
        hidesToolMessages: false,
        showsToolCalls: false,
        bottomAnchorID: "chat-message-bottom",
        followKeyCountsImages: true,
        attachHelp: "Attach images, PDFs, text or code files, audio, or video",
        sendLabel: "Send Chat message",
        stopLabel: "Stop Chat response",
        missingKeyError: "Add your OpenRouter API key in Settings → Accounts & Keys before using Chat.",
        editsLastMessageOnUpArrow: true,
        offersModelShortcut: true,
        offersFind: true
    )

    /// Attachments of the message being edited; resent unless removed.
    @StudioState("ChatView.carriedParts") private var carriedParts: [MessageContentPart]? = nil
    @StudioState("ChatView.attachmentDrafts") private var attachmentDrafts: [ChatAttachmentDraft] = []
    @StudioState("ChatView.attachmentWarnings") private var attachmentWarnings: [String] = []
    // Sampling and advanced settings persist like the Agent's sliders, so a
    // section switch or a relaunch keeps them.
    @AppStorage("playground.chatTemperatureIsModelDefault") private var temperatureIsModelDefault = false
    @AppStorage("playground.chatTemperature") private var temperature = 0.7
    @AppStorage("playground.chatMaxTokens") private var maxTokens: Double = 0
    @AppStorage("playground.chatSettings") private var storedSettings = StoredGenerationSettings(.default)
    @State private var showAdvancedSettings = false
    /// Memoised context gauge: the body re-renders every streamed frame.
    @State private var gaugeMemo = ContextGaugeMemo()

    init() {}

    var spec: ConversationModeSpec { Self.spec }
    private var accent: Color { Self.spec.accent }
    private var sampling: ChatSamplingSettings {
        ChatSamplingSettings(
            advanced: $storedSettings.value, temperature: $temperature,
            modelDefault: $temperatureIsModelDefault, maxTokens: $maxTokens)
    }
    private var requestBinding: Binding<GenerationSettings> { sampling.request }
    private var requestSettings: GenerationSettings { requestBinding.wrappedValue }

    // MARK: - Header and settings

    @ViewBuilder
    func headerAccessories(_ screen: ConversationScreenContext) -> some View {
        // Regenerate button
        if let conv = screen.chatService.activeConversation,
            !screen.chatService.isStreaming,
            conv.messages.last?.role == "assistant"
        {
            Button {
                Task {
                    await screen.chatService.regenerateLastResponse(
                        modelId: screen.currentModelId,
                        settings: requestSettings
                    )
                }
            } label: {
                HeaderPill(title: "Regenerate", systemImage: "arrow.clockwise", tint: accent)
            }
            .buttonStyle(.plain)
            .help("Regenerate the last response")
            .disabled(screen.chatService.isStreaming)
        }
    }

    @ViewBuilder
    func settingsSections(_ screen: ConversationScreenContext) -> some View {
        samplingSection
        RequireCommandToSendToggle(isOn: screen.requireCommandToSend)
        Divider()
        allParametersSection(screen)
        Divider()
        ConversationSystemPromptSection(
            chatService: screen.chatService,
            caption: "Prepended as a system message to every request.")
    }

    private var samplingSection: some View {
        let controls = sampling
        let settings = requestSettings
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Temperature")
                Spacer()
                Text(QuickSampling(temperature: settings.temperature).display)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            PresetPicker(temperature: controls.quickTemperature, accent: accent)
            Slider(value: controls.quickTemperature, in: 0...2, step: 0.05)
                .disabled(controls.modelDefault)
            Toggle("Use model default (send no temperature)", isOn: controls.$modelDefault)
                .font(.caption)
            HStack {
                Text("Max tokens")
                Spacer()
                Text(settings.maxTokens.map { String($0) } ?? "Auto")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: controls.$maxTokens, in: 0...max(16_384, controls.maxTokens), step: 256)
        }
        .font(.subheadline)
    }

    private func allParametersSection(_ screen: ConversationScreenContext) -> some View {
        let active = requestSettings.activeSummary
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                screen.showSettings.wrappedValue = false
                showAdvancedSettings = true
            } label: {
                HStack {
                    Label("All Parameters", systemImage: "slider.horizontal.below.rectangle")
                    Spacer()
                    if !active.isEmpty {
                        Text("\(active.count)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.2), in: Capsule())
                    }
                    Image(systemName: "chevron.right").font(.caption2)
                }
            }
            .buttonStyle(.plain)
            if !active.isEmpty {
                Text(active.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("Sampling, reasoning, routing, fallbacks, and web search.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }

    var settingsSheetIsPresented: Binding<Bool> { $showAdvancedSettings }

    func settingsSheet(_ screen: ConversationScreenContext) -> some View {
        AdvancedSettingsView(accent: accent, settings: requestBinding)
    }

    func runBanner(_ screen: ConversationScreenContext) -> some View { EmptyView() }

    func decoration(_ screen: ConversationScreenContext) -> EmptyModifier { EmptyModifier() }

    // MARK: - Transcript

    func activityRow(isActive: Bool, _ screen: ConversationScreenContext) -> some View {
        HStack(spacing: 10) {
            ActivityPulseOrb(accent: accent, isActive: isActive)
                .scaleEffect(0.5)
                .frame(width: 16, height: 16)
            Text(screen.chatService.activityLabel)
                .orbFont(size: 11, weight: .medium)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: 780, alignment: .leading)
    }

    func welcome(_ screen: ConversationScreenContext) -> PlaygroundWelcome {
        PlaygroundWelcome(
            icon: "bubble.left.and.bubble.right.fill",
            title: "What’s on your mind?",
            message: screen.currentModelId.isEmpty ? "Choose a model to start." : "Chat with \(shortModelName(screen.currentModelId))",
            pills: [],
            suggestions: ChatWelcomeStarter.allCases.map(\.suggestion),
            accent: accent
        ) { suggestion in
            startWelcome(ChatWelcomeStarter(title: suggestion.title), screen)
        }
    }

    private func startWelcome(_ starter: ChatWelcomeStarter?, _ screen: ConversationScreenContext) {
        guard let starter else { return }
        switch starter.action {
        case .openModelPicker:
            screen.openModelPicker()
        case .prompt(let prompt, let attach):
            screen.insertStarter(prompt)
            if attach { chooseAttachments(screen) }
        }
    }

    // MARK: - Composer

    @ViewBuilder
    func composerAccessories(_ screen: ConversationScreenContext) -> some View {
        if !attachmentDrafts.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(attachmentDrafts) { draft in
                        ComposerFileChip(name: draft.filename, icon: draft.iconName, kind: draft.typeLabel) {
                            attachmentDrafts.removeAll { $0.id == draft.id }
                            refreshAttachmentWarnings()
                        }
                    }
                }
                .padding(.horizontal, 2)
            }
        }

        if let carried = carriedParts, !carried.isEmpty {
            HStack(spacing: 6) {
                Label("\(carried.count) attachment\(carried.count == 1 ? "" : "s") from the original message", systemImage: "paperclip")
                    .orbFont(size: 11)
                    .foregroundStyle(.secondary)
                Button {
                    carriedParts = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Remove original attachments")
                Spacer()
            }
        }

        if showsContinueBanner(screen) {
            ContinueReplyBanner(
                maxTokens: requestSettings.maxTokens, accent: accent,
                onContinue: { continueTruncatedReply(screen) })
        }

        composerWarningList(composerWarnings(screen))
    }

    @ViewBuilder
    private func composerWarningList(_ warnings: [String]) -> some View {
        if !warnings.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                }
            }
            .orbFont(size: 11)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func composerTools(_ screen: ConversationScreenContext) -> some View { EmptyView() }

    func composerFootnote() -> (text: String, color: Color) {
        ("AI can make mistakes. Review important output.", Color.secondary)
    }

    // MARK: - Behaviour

    var toolCapableFilter: Binding<Bool>? { nil }

    func preferredModelId(viewModel: BrowserViewModel, storedDefault: String) -> String {
        let fallback = PlaygroundModelDefaults.chatFallback(
            models: viewModel.api.models,
            favoriteIds: viewModel.favoriteIds,
            selectedModelId: viewModel.selectedModel?.id,
            recentIds: ModelRecentsStore().recentIds()
        )
        return PlaygroundModelDefaults.resolve(
            storedModelId: storedDefault,
            availableModelIds: viewModel.api.models.map(\.id),
            fallbackModelId: fallback
        )
    }

    func placeholder(currentModelId: String) -> String {
        "Message \(shortModelName(currentModelId))…"
    }

    func runningStatus(_ chatService: ChatService) -> String { "Generating…" }

    /// Chat sends attachments alone; they are also what ↑-to-edit checks.
    var hasSendableAttachments: Bool { !attachmentDrafts.isEmpty }
    var hasDraftAttachments: Bool { hasSendableAttachments || !(carriedParts?.isEmpty ?? true) }

    func contextGauge(_ screen: ConversationScreenContext) -> ContextGauge? {
        let length = screen.currentModel?.contextLength
        let conversation = screen.chatService.activeConversation
        let messages = conversation?.messages ?? []
        let draft = screen.messageText.wrappedValue
        let draftAllowance =
            attachmentDrafts.reduce(0) { $0 + $1.estimatedTokens }
            + (carriedParts ?? []).reduce(0) { $0 + ContextGauge.allowance(for: $1) }
        let key = ContextGaugeMemo.Key(
            conversationID: conversation?.id, messages: messages,
            system: conversation?.systemPrompt ?? "", draft: draft,
            draftAllowance: draftAllowance, contextLength: length)
        return gaugeMemo.gauge(for: key) {
            ContextGauge.make(
                system: conversation?.systemPrompt ?? "", history: messages, draft: draft,
                draftAllowance: draftAllowance, contextLength: length)
        }
    }

    /// Attach-time notes plus capability notes for the model selected now.
    private func composerWarnings(_ screen: ConversationScreenContext) -> [String] {
        ComposerWarnings.make(
            classify: attachmentWarnings, model: screen.currentModel, drafts: attachmentDrafts,
            settings: requestSettings)
    }

    private func showsContinueBanner(_ screen: ConversationScreenContext) -> Bool {
        guard let conversation = screen.chatService.activeConversation, screen.activeEdit == nil else { return false }
        return ChatContinuation.canContinue(conversation.messages, running: screen.chatService.isStreaming)
    }

    /// Continue for a reply cut off at the output limit: a follow-up turn
    /// asking the model to pick up where it stopped.
    private func continueTruncatedReply(_ screen: ConversationScreenContext) {
        guard screen.hasAPIKey, !screen.chatService.isStreaming else { return }
        screen.chatService.sendMessage(
            ChatContinuation.prompt, modelId: screen.currentModelId, settings: requestSettings,
            parts: nil, replacing: nil)
    }

    func send(_ screen: ConversationScreenContext, replacing edit: ChatService.ConversationEdit?) {
        let chatService = screen.chatService
        let sentText = screen.messageText.wrappedValue
        let prompt = sentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let drafts = attachmentDrafts
        let target = screen.sendTarget
        let modelId = target.modelID
        let settings = requestSettings
        let carried = carriedParts ?? []
        guard drafts.isEmpty else {
            // Build parts first (off-main); the draft is cleared only once the
            // attachments were read, so a failed read never loses the text.
            screen.isPreparingAttachments.wrappedValue = true
            Task { @MainActor in
                defer { screen.isPreparingAttachments.wrappedValue = false }
                do {
                    let wireParts = try await ChatAttachmentBuilder.buildParts(for: drafts)
                    // A drop, a removed file, or switching history while the
                    // files load must never send stale data into another chat.
                    guard screen.sendTarget == target, !chatService.isStreaming,
                        attachmentDrafts == drafts, (carriedParts ?? []) == carried
                    else {
                        chatService.lastError = "The session or attachments changed. Nothing was sent."
                        return
                    }
                    carriedParts = nil
                    clearComposer(screen, ifUnchanged: sentText, drafts: drafts)
                    screen.pendingEdit.wrappedValue = nil
                    chatService.sendMessage(prompt, modelId: modelId, settings: settings, parts: carried + wireParts, replacing: edit)
                } catch {
                    chatService.lastError = "Could not read attachments: \(error.localizedDescription). Your message was kept."
                }
            }
            return
        }
        carriedParts = nil
        clearComposer(screen, ifUnchanged: sentText, drafts: drafts)
        screen.pendingEdit.wrappedValue = nil
        chatService.sendMessage(prompt, modelId: modelId, settings: settings, parts: carried.isEmpty ? nil : carried, replacing: edit)
    }

    /// Clears what was sent, keeping anything typed while attachments loaded.
    private func clearComposer(_ screen: ConversationScreenContext, ifUnchanged sentText: String, drafts: [ChatAttachmentDraft]) {
        if screen.messageText.wrappedValue == sentText { screen.messageText.wrappedValue = "" }
        let sentIDs = Set(drafts.map(\.id))
        attachmentDrafts.removeAll { sentIDs.contains($0.id) }
        if attachmentDrafts.isEmpty { attachmentWarnings = [] }
    }

    func regenerateAction(
        for message: ChatMessage, in conversation: ChatConversation, running: Bool,
        _ screen: ConversationScreenContext
    ) -> (() -> Void)? {
        guard !running, message.role == "assistant", conversation.messages.last?.id == message.id else { return nil }
        return {
            Task { await screen.chatService.regenerateLastResponse(modelId: screen.currentModelId, settings: requestSettings) }
        }
    }

    func didBeginEdit(_ edit: ChatService.ConversationEdit) {
        carriedParts = edit.parts
    }

    /// Ending an edit drops the attachments it carried from the original message.
    func didEndEdit() {
        carriedParts = nil
    }

    func clearAttachments() {
        attachmentDrafts = []
        attachmentWarnings = []
    }

    func modelSelectionDidChange(_ screen: ConversationScreenContext) {}

    /// ⌘V paste.
    func attachPasted(_ urls: [URL], _ screen: ConversationScreenContext) {
        _ = attachFiles(urls)
    }

    func attachDropped(_ urls: [URL], _ screen: ConversationScreenContext) -> Bool {
        attachFiles(urls)
    }

    /// Shared by drop and ⌘V paste.
    private func attachFiles(_ urls: [URL]) -> Bool {
        let result = ChatAttachmentBuilder.classify(urls: urls)
        attachmentDrafts.append(contentsOf: result.drafts)
        refreshAttachmentWarnings(extra: result.warnings)
        return !result.drafts.isEmpty
    }

    func chooseAttachments(_ screen: ConversationScreenContext) {
        let panel = NSOpenPanel()
        panel.title = "Attach Files for Chat"
        panel.prompt = "Attach"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ChatAttachmentPanelTypes.allowed
        if panel.runModal() == .OK {
            let result = ChatAttachmentBuilder.classify(urls: panel.urls)
            attachmentDrafts.append(contentsOf: result.drafts)
            refreshAttachmentWarnings(extra: result.warnings)
        }
    }

    /// Keeps only attach-time notes; capability notes are recomputed from
    /// the current model in `composerWarnings`.
    private func refreshAttachmentWarnings(extra: [String] = []) {
        attachmentWarnings = extra
    }
}

// MARK: - Chat helpers (pure, unit-tested in W1ChatUI* suites)

/// Memoises the context gauge. `ChatView.body` re-renders on every streamed
/// frame (~33 ms); the key is O(1) to build, so an unchanged conversation
/// never re-estimates.
@MainActor
final class ContextGaugeMemo {
    struct Key: Hashable {
        var conversationID: UUID?
        var messageCount: Int
        var lastMessageID: UUID?
        var lastContentBytes: Int
        var lastPromptTokens: Int?
        var lastPartCount: Int
        var systemBytes: Int
        var draft: String
        var draftAllowance: Int
        var contextLength: Int?
    }

    private var key: Key?
    private var value: ContextGauge?
    private(set) var computeCount = 0

    func gauge(for key: Key, compute: () -> ContextGauge?) -> ContextGauge? {
        if key == self.key { return value }
        computeCount += 1
        value = compute()
        self.key = key
        return value
    }
}

extension ContextGaugeMemo.Key {
    init(
        conversationID: UUID?, messages: [ChatMessage], system: String, draft: String,
        draftAllowance: Int, contextLength: Int?
    ) {
        let last = messages.last
        self.init(
            conversationID: conversationID, messageCount: messages.count, lastMessageID: last?.id,
            lastContentBytes: last?.content.utf8.count ?? 0, lastPromptTokens: last?.usage?.promptTokens,
            lastPartCount: last?.parts?.count ?? 0, systemBytes: system.utf8.count, draft: draft,
            draftAllowance: draftAllowance, contextLength: contextLength)
    }
}

/// Find in conversation: which messages match, and the "2 of 5" label.
enum ChatFindModel {
    static func matches(in messages: [ChatMessage], query: String) -> [UUID] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return messages.filter { message in
            (message.role == "user" || message.role == "assistant")
                && message.content.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }.map(\.id)
    }

    static func target(in matches: [UUID], index: Int) -> UUID? {
        matches.isEmpty ? nil : matches[min(max(index, 0), matches.count - 1)]
    }

    /// Next/previous match, wrapping at either end.
    static func stepped(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + delta) % count + count) % count
    }

    static func status(query: String, index: Int, count: Int) -> String {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        if count == 0 { return "No matches" }
        return "\(min(max(index, 0), count - 1) + 1) of \(count)"
    }
}

/// ↑ in an empty composer starts editing your last message, as in Slack,
/// ChatGPT and Claude. Only a plain arrow with nothing typed, no IME
/// composition, no pending attachments and no edit already open qualifies,
/// so it never steals the caret from text you are writing.
enum ChatComposerArrowPolicy {
    static func editsLastMessage(
        text: String, modifiers: EventModifiers, composing: Bool,
        hasDrafts: Bool, isEditing: Bool, isRunning: Bool
    ) -> Bool {
        let chord: EventModifiers = [.command, .option, .control, .shift]
        return text.isEmpty && modifiers.intersection(chord).isEmpty && !composing
            && !hasDrafts && !isEditing && !isRunning
    }

    static func lastUserMessageID(in messages: [ChatMessage]) -> UUID? {
        messages.last { $0.role == "user" }?.id
    }
}

/// Continue for a reply that stopped at the model's output limit
/// (`finish_reason: "length"` → `.truncated`).
enum ChatContinuation {
    static let prompt = "Continue exactly where your last reply stopped. Don't repeat what you already wrote."

    static func canContinue(_ messages: [ChatMessage], running: Bool) -> Bool {
        guard !running, let last = messages.last, last.role == "assistant" else { return false }
        return last.status == .truncated || last.finishReason == "length"
    }
}

struct ContinueReplyBanner: View {
    let maxTokens: Int?
    let accent: Color
    let onContinue: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.append")
                .foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("The reply stopped at the output limit.")
                    .orbFont(size: 11, weight: .medium)
                if let maxTokens {
                    Text("Max tokens is \(maxTokens.formatted()) in Chat Settings.")
                        .orbFont(size: 11)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button("Continue", action: onContinue)
                .controlSize(.small)
                .help("Ask the model to pick up where it stopped")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
    }
}

/// Starters on the empty Chat screen. Each one does something: opens the
/// model picker, or fills the composer with a complete prompt (and, for a
/// file summary, opens the attachment picker).
enum ChatWelcomeStarter: CaseIterable {
    case chooseModel, summarizeFile, reviewCode, explain

    enum Action: Equatable {
        case openModelPicker
        case prompt(String, attach: Bool)
    }

    init?(title: String) {
        guard let match = Self.allCases.first(where: { $0.suggestion.title == title }) else { return nil }
        self = match
    }

    var suggestion: PlaygroundSuggestion {
        switch self {
        case .chooseModel:
            return .init(title: "Pick a model", subtitle: "Search the whole catalog · ⌘L", icon: "cpu", prompt: "")
        case .summarizeFile:
            return .init(
                title: "Summarize a file", subtitle: "Attach a PDF, text, or code file",
                icon: "doc.text.magnifyingglass", prompt: Self.summarizePrompt)
        case .reviewCode:
            return .init(
                title: "Review code", subtitle: "Paste a snippet for bugs and fixes",
                icon: "chevron.left.forwardslash.chevron.right", prompt: Self.reviewPrompt)
        case .explain:
            return .init(
                title: "Explain a concept", subtitle: "Plain language, one concrete example",
                icon: "lightbulb", prompt: Self.explainPrompt)
        }
    }

    var action: Action {
        switch self {
        case .chooseModel: return .openModelPicker
        case .summarizeFile: return .prompt(Self.summarizePrompt, attach: true)
        case .reviewCode: return .prompt(Self.reviewPrompt, attach: false)
        case .explain: return .prompt(Self.explainPrompt, attach: false)
        }
    }

    static let summarizePrompt = "Summarize the attached file in five bullet points, then list any open questions it raises."
    static let reviewPrompt = "Review this code for bugs, edge cases, and readability, and suggest concrete fixes:\n\n"
    static let explainPrompt = "Explain this in plain language, with one concrete example: "
}
