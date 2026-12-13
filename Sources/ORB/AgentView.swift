import AppKit
import ORBCore
import ORBDesign
import SwiftUI
import UniformTypeIdentifiers

/// A polished native agent playground — ORB's own function-calling
/// agent that can browse the web, work with files, run commands, automate Mac
/// apps, and control the computer. The screen itself is the shared
/// `ConversationScreen`; the Agent's own parts are in `AgentConversationMode`.
struct AgentView: View {
    let viewModel: BrowserViewModel
    let chatService: ChatService

    var body: some View {
        ConversationScreen(mode: AgentConversationMode(), viewModel: viewModel, chatService: chatService)
    }
}

/// The Agent's half of the conversation screen: the computer-access toggle,
/// workspace picker, tool-capable model filter, capability pills, approval
/// prompts, run status, text-inlined attachments, and agent sends.
struct AgentConversationMode: ConversationScreenMode {
    static let spec = ConversationModeSpec(
        playgroundMode: .agent,
        storagePrefix: "AgentView",
        pinKey: "orb.pinned.agent",
        defaultModelKey: PlaygroundModelDefaults.agentKey,
        accent: PlaygroundTheme.agentAccent,
        backgroundGlow: 0.10,
        sidebarTitle: "Agent",
        sidebarSubtitle: "Tool-using agent",
        sidebarIcon: "wand.and.stars",
        newSessionLabel: "New Agent Session",
        newSessionIcon: "square.and.pencil",
        rowIcon: "cpu",
        otherSessionStatus: "Agent working in another session",
        readyStatus: "Native agent ready",
        untitledTitle: "New Agent Session",
        headerSubtitle: "Agent",
        headerSubtitleIcon: "wand.and.stars",
        modelPickerHelp: nil,
        pickerDefaultLabel: "Agent",
        assistantName: "OpenRouter Agent",
        hidesToolMessages: true,
        showsToolCalls: true,
        bottomAnchorID: "agent-message-bottom",
        followKeyCountsImages: false,
        attachHelp: "Attach files",
        sendLabel: "Send Agent message",
        stopLabel: "Stop Agent run",
        missingKeyError: "Add your OpenRouter API key in Settings → Accounts & Keys before using the Agent.",
        editsLastMessageOnUpArrow: false,
        offersModelShortcut: false,
        offersFind: false
    )

    @AppStorage(OPMode.key) private var opMode = false
    @AppStorage("playground.agentAccessMode") private var accessModeRaw = AgentAccessMode.webOnly.rawValue
    @AppStorage("playground.agentSelectedWorkspace") private var selectedWorkspace = ""
    /// Sampling for Agent runs. Unset = provider default (nothing sent).
    @AppStorage("playground.agentTemperatureSet") private var agentTemperatureSet = false
    @AppStorage("playground.agentTemperature") private var agentTemperature = 0.7
    @AppStorage("playground.agentReasoningEffort") private var agentReasoningEffort = ""
    @AppStorage("playground.agentWorkspace") private var workspace = FileManager.default.homeDirectoryForCurrentUser.path
    @StudioState("AgentView.attachments") private var attachments: [URL] = []
    @StudioState("AgentView.attachmentWarnings") private var attachmentWarnings: [String] = []
    @StudioState("AgentView.attachmentContextSummary") private var attachmentContextSummary: String? = nil
    @State private var showMCPSettings = false
    @State private var showFullAccessConfirmation = false
    // periphery:ignore - storage for a $binding; Periphery misses projected-value reads
    @State private var toolCapableOnly = true

    init() {}

    var spec: ConversationModeSpec { Self.spec }
    private var accent: Color { Self.spec.accent }
    private var accessMode: AgentAccessMode { AgentAccessSelection.persistedMode(accessModeRaw) }

    // MARK: - Header and settings

    private func displayedAccess(_ screen: ConversationScreenContext) -> AgentAccessSelection.Snapshot? {
        AgentAccessSelection.displayed(
            configured: AgentAccessSelection.snapshot(
                mode: accessMode, workspace: effectiveWorkspace(mode: accessMode), opMode: opMode),
            runningAgent: screen.chatService.isStreaming && screen.chatService.runState.context?.mode == .agent,
            running: screen.chatService.activeAgentAccess
        )
    }

    private func effectiveWorkspace(mode: AgentAccessMode) -> String {
        AgentAccessSelection.effectiveWorkspace(mode: mode, selected: selectedWorkspace, fallback: workspace)
    }

    @ViewBuilder
    func headerAccessories(_ screen: ConversationScreenContext) -> some View {
        let displayed = displayedAccess(screen)
        Menu {
            Button("Web Only — web, memory and planning") { accessModeRaw = AgentAccessMode.webOnly.rawValue }
            Button("Workspace Files — scoped native file tools") {
                if AgentAccessSelection.isValidWorkspace(selectedWorkspace) || chooseWorkspace() {
                    accessModeRaw = AgentAccessMode.workspaceFiles.rawValue
                }
            }
            Button("Full Computer Access — host-wide tools") { showFullAccessConfirmation = true }
        } label: {
            let full = displayed?.mode == .fullComputerAccess
            let bypass = full && displayed?.opMode == true
            Label(AgentAccessCopy.indicator(displayed), systemImage: bypass ? "exclamationmark.shield.fill" : "shield")
                .orbFont(size: 12, weight: .semibold)
                .foregroundStyle(full ? ORBTheme.warning : ORBTheme.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, ORBMetrics.spacingXS)
                .padding(.vertical, ORBMetrics.spacingXXS)
                .background(.orbSurface(0.06), in: RoundedRectangle(cornerRadius: ORBMetrics.radiusSM))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 204, alignment: .trailing)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(2)
        .accessibilityLabel(AgentAccessCopy.displayTitle(displayed))
        .accessibilityValue(AgentAccessCopy.indicator(displayed))
        .help(AgentAccessCopy.displayHelp(displayed))
        .disabled(screen.chatService.isStreaming || screen.isPreparingAttachments.wrappedValue)
        .confirmationDialog("Enable Full Computer Access?", isPresented: $showFullAccessConfirmation) {
            Button("Enable Full Computer Access", role: .destructive) { accessModeRaw = AgentAccessMode.fullComputerAccess.rawValue }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "The agent can access files across this Mac, run commands, use MCP servers and control applications with your user permissions. This is not a sandbox. "
                    + (opMode
                        ? "OP Mode is ON: approval prompts are bypassed and ORB self-control is available."
                        : "Risky actions normally request approval. OP Mode can bypass approvals."))
        }

    }

    @ViewBuilder
    func settingsSections(_ screen: ConversationScreenContext) -> some View {
        let snapshot = displayedAccess(screen)
        VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
            Label(AgentAccessCopy.indicator(snapshot), systemImage: "shield").font(.headline)
            Text(AgentAccessCopy.displayHelp(snapshot)).font(.caption).foregroundStyle(.secondary)
        }
        if let snapshot, snapshot.mode != .webOnly { workspaceSection(screen) }
        RequireCommandToSendToggle(isOn: screen.requireCommandToSend)
        Divider()
        samplingSection
        Divider()
        ConversationSystemPromptSection(
            chatService: screen.chatService,
            caption: "Supplements the built-in agent system prompt.",
            disabledWithoutConversation: true)
        Divider()
        extensionsSection(screen)
    }

    private func workspaceSection(_ screen: ConversationScreenContext) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("WORKSPACE")
                .orbFont(size: 11, weight: .bold)
                .foregroundStyle(.secondary)
            Button {
                _ = chooseWorkspace()
            } label: {
                HStack {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(accent)
                    Text(abbreviatedWorkspace(displayedAccess(screen)?.workspace))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 180, alignment: .leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                }
                .padding(8)
                .background(.orbSurface(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .help(displayedAccess(screen)?.workspace ?? "Running workspace unavailable")
            .disabled(screen.chatService.isStreaming || screen.isPreparingAttachments.wrappedValue)
            Text(AgentAccessCopy.workspaceNote)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var samplingSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("SAMPLING")
                .orbFont(size: 11, weight: .bold)
                .foregroundStyle(.secondary)
            Toggle("Override temperature", isOn: $agentTemperatureSet)
                .font(.caption)
            if agentTemperatureSet {
                HStack {
                    Slider(value: $agentTemperature, in: 0...2, step: 0.05)
                    Text(String(format: "%.2f", agentTemperature)).font(.caption).monospacedDigit()
                }
            } else {
                Text("Model default — no temperature is sent.").font(.caption).foregroundStyle(.secondary)
            }
            Picker("Reasoning effort", selection: $agentReasoningEffort) {
                Text("Model default").tag("")
                ForEach(ReasoningSettings.Effort.allCases) { effort in
                    Text(effort.label).tag(effort.rawValue)
                }
            }
            .font(.caption)
        }
    }

    private func extensionsSection(_ screen: ConversationScreenContext) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("EXTENSIONS")
                .orbFont(size: 11, weight: .bold)
                .foregroundStyle(.secondary)
            Button {
                screen.showSettings.wrappedValue = false
                showMCPSettings = true
            } label: {
                HStack {
                    Image(systemName: "puzzlepiece.extension.fill")
                        .foregroundStyle(accent)
                    Text("MCP Servers")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                }
                .padding(8)
                .background(.orbSurface(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            Text("MCP tools are available only with Full Computer Access.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    var settingsSheetIsPresented: Binding<Bool> { $showMCPSettings }

    func settingsSheet(_ screen: ConversationScreenContext) -> some View {
        MCPSettingsView(accent: accent, isEmbedded: false)
    }

    @ViewBuilder
    func runBanner(_ screen: ConversationScreenContext) -> some View {
        let chatService = screen.chatService
        if let conversation = chatService.activeConversation,
            chatService.isRunning(conversationID: conversation.id),
            let context = chatService.runState.context
        {
            AgentRunStatusStrip(
                messages: conversation.messages,
                startedAt: context.startedAt,
                phaseText: chatService.activityLabel.isEmpty ? chatService.runState.phase.agentStatusText : chatService.activityLabel,
                cancel: { chatService.stopStreaming() }
            )
        }
    }

    func decoration(_ screen: ConversationScreenContext) -> ApprovalSheetModifier {
        ApprovalSheetModifier(presenter: screen.chatService.approvalPresenter)
    }

    // MARK: - Transcript

    func activityRow(isActive: Bool, _ screen: ConversationScreenContext) -> some View {
        HStack(spacing: 10) {
            ActivityPulseOrb(accent: accent, isActive: isActive)
                .scaleEffect(0.5)
                .frame(width: 16, height: 16)
            HStack(spacing: 6) {
                Text(screen.chatService.activityLabel)
                    .contentTransition(.opacity)
                if isActive {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        Text("· \(elapsedText(at: timeline.date, screen.chatService))")
                    }
                }
                if let toolCount = activeToolCount(screen.chatService), toolCount > 0 {
                    Text("·")
                    Text("^[\(toolCount) tool call](inflect: true)")
                }
            }
            .orbFont(size: 11)
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: 780, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: screen.chatService.activityLabel)
    }

    private func elapsedText(at date: Date, _ chatService: ChatService) -> String {
        guard let started = chatService.runState.context?.startedAt else { return "0s" }
        let seconds = max(0, Int(date.timeIntervalSince(started)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
    }

    private func activeToolCount(_ chatService: ChatService) -> Int? {
        guard let conversation = chatService.activeConversation,
            let messageID = chatService.runState.context?.assistantMessageID,
            let message = conversation.messages.first(where: { $0.id == messageID })
        else { return nil }
        return message.toolCalls?.count
    }

    func welcome(_ screen: ConversationScreenContext) -> PlaygroundWelcome {
        let mode = displayedAccess(screen)?.mode
        return PlaygroundWelcome(
            icon: "wand.and.stars.inverse",
            title: "What should we work on?",
            message: AgentAccessCopy.welcomeMessage(mode),
            pills: AgentAccessCopy.welcomePills(mode),
            suggestions: suggestions(mode),
            accent: accent
        ) { suggestion in
            screen.insertStarter(suggestion.prompt)
        }
    }

    private func suggestions(_ mode: AgentAccessMode?) -> [PlaygroundSuggestion] {
        let research = PlaygroundSuggestion(
            title: "Research deeply", subtitle: "Browse, compare, and cite sources", icon: "globe.americas.fill",
            prompt: "Research a topic for me thoroughly, compare credible sources, and give me a cited brief.")
        guard let mode else { return [] }
        guard mode != .webOnly else {
            return [
                research,
                .init(
                    title: "Compare options", subtitle: "Check costs and trade-offs", icon: "list.bullet.rectangle",
                    prompt: "Compare the following options using current sources. Show costs, limitations, and who each suits best: "),
            ]
        }
        var items: [PlaygroundSuggestion] = [
            .init(
                title: "Organize my files", subtitle: "Inspect a folder and propose changes", icon: "folder.badge.gearshape",
                prompt: "Help me organize the files in my current workspace. Inspect first and propose a cleanup plan without changing anything."),
            research,
        ]
        if mode == .fullComputerAccess {
            items.append(
                .init(
                    title: "Build something", subtitle: "Create and verify a working project", icon: "hammer",
                    prompt: "Build a polished project in my current workspace and verify that it works."))
            items.append(
                .init(
                    title: "Use an application", subtitle: "Operate a Mac app in the background", icon: "macwindow",
                    prompt: "Use the appropriate Mac application to help me complete a task. Ask only if a genuinely necessary detail is missing."))
        }
        return items
    }

    // MARK: - Composer

    @ViewBuilder
    func composerAccessories(_ screen: ConversationScreenContext) -> some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(attachments, id: \.self) { file in
                        attachmentChip(file, screen)
                    }
                }
                .padding(.horizontal, 2)
            }
            if let attachmentContextSummary {
                Text(attachmentContextSummary)
                    .orbFont(size: 11, design: .monospaced)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        if !attachmentWarnings.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(attachmentWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                }
            }
            .orbFont(size: 11)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func attachmentChip(_ file: URL, _ screen: ConversationScreenContext) -> some View {
        ComposerFileChip(name: file.lastPathComponent, icon: "doc.text", kind: "Text") {
            attachments.removeAll { $0 == file }
            refreshAttachmentDiagnostics(screen)
        }
    }

    @ViewBuilder
    func composerTools(_ screen: ConversationScreenContext) -> some View {
        if let snapshot = displayedAccess(screen), snapshot.mode != .webOnly {
            Button {
                _ = chooseWorkspace()
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label(abbreviatedWorkspace(snapshot.workspace), systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 120)
                    Image(systemName: "folder").frame(width: 28)
                }
                .frame(minHeight: 28)
                .orbFont(size: 12, weight: .medium)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(screen.chatService.isStreaming || screen.isPreparingAttachments.wrappedValue)
            .accessibilityLabel("Choose workspace")
            .accessibilityValue(abbreviatedWorkspace(snapshot.workspace))
            .help(snapshot.workspace.isEmpty ? "Choose a workspace" : snapshot.workspace)
        }
    }

    func composerFootnote() -> (text: String, color: Color) {
        ("AI can make mistakes. Review important output and actions.", Color.secondary)
    }

    // MARK: - Behaviour

    var toolCapableFilter: Binding<Bool>? { $toolCapableOnly }

    func preferredModelId(viewModel: BrowserViewModel, storedDefault: String) -> String {
        let fallback = PlaygroundModelDefaults.agentFallback(
            models: viewModel.api.models,
            favoriteIds: viewModel.favoriteIds,
            selectedModelId: viewModel.selectedModel?.id,
            recentIds: ModelRecentsStore().recentIds()
        )
        return PlaygroundModelDefaults.resolve(
            storedModelId: storedDefault,
            availableModelIds: viewModel.api.models.filter(\.supportsTools).map(\.id),
            fallbackModelId: fallback
        )
    }

    func placeholder(currentModelId: String) -> String {
        switch accessMode {
        case .webOnly: "Ask the agent to research or plan…"
        case .workspaceFiles: "Describe a task for this workspace…"
        case .fullComputerAccess: "Describe a task for the agent…"
        }
    }

    func runningStatus(_ chatService: ChatService) -> String {
        chatService.runState.phase.agentStatusText
    }

    /// Agent attachments ride along with a prompt; they never send alone.
    var hasSendableAttachments: Bool { false }
    var hasDraftAttachments: Bool { !attachments.isEmpty }

    func contextGauge(_ screen: ConversationScreenContext) -> ContextGauge? {
        let length = screen.currentModel?.contextLength
        let conversation = screen.chatService.activeConversation
        return ContextGauge.make(
            system: conversation?.systemPrompt ?? "",
            messages: (conversation?.messages ?? []).map(\.content),
            draft: screen.messageText.wrappedValue,
            contextLength: length
        )
    }

    func send(_ screen: ConversationScreenContext, replacing edit: ChatService.ConversationEdit?) {
        let chatService = screen.chatService
        let sentText = screen.messageText.wrappedValue
        let basePrompt = sentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentAttachments = attachments
        let target = screen.sendTarget
        let modelId = target.modelID
        let mode = accessMode
        let workspace = effectiveWorkspace(mode: mode)
        guard mode != .workspaceFiles || AgentAccessSelection.isValidWorkspace(workspace) else {
            chatService.lastError = "Choose an existing workspace folder before using Workspace Files. Your message was kept."
            return
        }
        let access = AgentAccessSelection.snapshot(mode: mode, workspace: workspace, opMode: opMode)
        let settings = agentSettings
        let limits = attachmentLimits(screen)

        screen.isPreparingAttachments.wrappedValue = !sentAttachments.isEmpty
        Task { @MainActor in
            defer { screen.isPreparingAttachments.wrappedValue = false }
            var prompt = basePrompt
            // Build a byte-bounded, explicitly untrusted attachment envelope
            // off the main actor. The draft is cleared only after it succeeds.
            if !sentAttachments.isEmpty {
                let result = await Task.detached(priority: .userInitiated) {
                    AgentAttachmentBuilder.build(urls: sentAttachments, perFileByteLimit: limits.perFile, totalByteLimit: limits.total)
                }.value
                attachmentWarnings = result.warnings
                guard !result.includedFiles.isEmpty else {
                    chatService.lastError = (result.warnings.first ?? "None of the selected attachments could be read.") + " Your message was kept."
                    return
                }
                prompt += result.promptSuffix
            }
            guard screen.sendTarget == target, attachments == sentAttachments, !chatService.isStreaming else {
                chatService.lastError = "The session or attachments changed while preparing the message. Nothing was sent."
                return
            }
            guard access.mode != .workspaceFiles || AgentAccessSelection.isValidWorkspace(access.workspace) else {
                chatService.lastError = "The workspace folder is no longer available. Your draft was kept."
                return
            }
            if screen.messageText.wrappedValue == sentText { screen.messageText.wrappedValue = "" }
            attachments.removeAll { sentAttachments.contains($0) }
            if attachments.isEmpty { attachmentContextSummary = nil }
            screen.pendingEdit.wrappedValue = nil
            await chatService.sendAgentMessage(
                prompt,
                modelId: modelId,
                workspace: access.workspace,
                mode: access.mode,
                opMode: access.opMode,
                settings: settings,
                replacing: edit
            )
        }
    }

    /// Agent runs have side effects, so they are never silently replayed.
    func regenerateAction(
        for message: ChatMessage, in conversation: ChatConversation, running: Bool,
        _ screen: ConversationScreenContext
    ) -> (() -> Void)? { nil }

    /// Agent attachments are inlined into the prompt text, so the edited
    /// text already carries them.
    func didBeginEdit(_ edit: ChatService.ConversationEdit) {}

    func didEndEdit() {}

    func clearAttachments() {
        attachments = []
        attachmentWarnings = []
        attachmentContextSummary = nil
    }

    func modelSelectionDidChange(_ screen: ConversationScreenContext) {
        if !attachments.isEmpty { refreshAttachmentDiagnostics(screen) }
    }

    /// Agent attachments are inlined as text, so pasted images are saved and
    /// referenced by path in the prompt (the agent can open them with its
    /// image tool); pasted text files attach normally.
    func attachPasted(_ urls: [URL], _ screen: ConversationScreenContext) {
        let images = urls.filter { (UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image)) == true }
        let others = urls.filter { !images.contains($0) }
        if !images.isEmpty {
            let lines = images.map { "[Pasted image: \($0.path)]" }.joined(separator: "\n")
            let text = screen.messageText.wrappedValue
            screen.messageText.wrappedValue += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + lines
        }
        if !others.isEmpty {
            attachments.append(contentsOf: others)
            refreshAttachmentDiagnostics(screen)
        }
    }

    func attachDropped(_ urls: [URL], _ screen: ConversationScreenContext) -> Bool {
        attachments.append(contentsOf: urls)
        refreshAttachmentDiagnostics(screen)
        return true
    }

    func chooseAttachments(_ screen: ConversationScreenContext) {
        let panel = NSOpenPanel()
        panel.title = "Attach Files for the Agent"
        panel.prompt = "Attach"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            attachments.append(contentsOf: panel.urls)
            refreshAttachmentDiagnostics(screen)
        }
    }

    @discardableResult private func chooseWorkspace() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Choose Agent Workspace"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: workspace)
        guard panel.runModal() == .OK, let url = panel.url,
            AgentAccessSelection.isValidWorkspace(url.path)
        else { return false }
        workspace = url.path
        selectedWorkspace = url.path
        return true
    }

    private func abbreviatedWorkspace(_ path: String?) -> String {
        guard let path else { return "Running workspace unavailable" }
        guard !path.isEmpty else { return "Choose a workspace" }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private var agentSettings: GenerationSettings {
        AgentSamplingPreferences(
            temperature: agentTemperatureSet ? agentTemperature : nil,
            reasoningEffort: agentReasoningEffort
        ).settings
    }

    private func attachmentLimits(_ screen: ConversationScreenContext) -> (perFile: Int, total: Int) {
        let contextLength = screen.currentModel?.contextLength ?? 32_000
        return (16_000, min(80_000, max(12_000, contextLength)))
    }

    private func refreshAttachmentDiagnostics(_ screen: ConversationScreenContext) {
        guard !attachments.isEmpty else {
            attachmentWarnings = []
            attachmentContextSummary = nil
            return
        }
        let contextLength = screen.currentModel?.contextLength ?? 32_000
        let limits = attachmentLimits(screen)
        let result = AgentAttachmentBuilder.build(urls: attachments, perFileByteLimit: limits.perFile, totalByteLimit: limits.total)
        let estimatedTokens = max(1, (result.includedBytes + 3) / 4)
        attachmentWarnings = result.warnings
        if estimatedTokens >= (contextLength * 3) / 4 {
            attachmentWarnings.append("Attachments may consume most of this model's context window.")
        }
        attachmentContextSummary =
            "\(result.includedFiles.count) readable file\(result.includedFiles.count == 1 ? "" : "s") · ~\(estimatedTokens.formatted()) tokens of \(contextLength.formatted())"
    }
}

enum AgentAccessSelection {
    struct Snapshot {
        let mode: AgentAccessMode
        let workspace: String
        let opMode: Bool
    }

    static func persistedMode(_ raw: String?) -> AgentAccessMode {
        raw.flatMap(AgentAccessMode.init(rawValue:)) ?? .webOnly
    }

    static func isValidWorkspace(
        _ path: String,
        directoryExists: (String) -> Bool = { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    ) -> Bool {
        path.hasPrefix("/") && directoryExists(path)
    }

    static func effectiveWorkspace(mode: AgentAccessMode, selected: String, fallback: String) -> String {
        mode == .workspaceFiles ? selected : fallback
    }

    static func displayed(configured: Snapshot, runningAgent: Bool, running: Snapshot?) -> Snapshot? {
        // Never substitute mutable preferences if the run's snapshot is unavailable.
        runningAgent ? running : configured
    }

    static func snapshot(mode: AgentAccessMode, workspace: String, opMode: Bool) -> Snapshot {
        Snapshot(mode: mode, workspace: workspace, opMode: opMode)
    }
}

/// What each access level really allows, so the copy matches `ToolPolicy`.
enum AgentAccessCopy {
    /// Never imply OP grants computer control outside Full Computer Access.
    static func indicator(_ snapshot: AgentAccessSelection.Snapshot?) -> String {
        guard let snapshot else { return "Access unavailable" }
        if snapshot.mode == .fullComputerAccess {
            return snapshot.opMode ? "Full Access · No approvals" : "Full Access · Prompts on"
        }
        return title(snapshot.mode) + (snapshot.opMode ? " · OP inactive" : "")
    }

    static func compactTitle(_ snapshot: AgentAccessSelection.Snapshot?) -> String {
        guard let snapshot else { return "Unknown" }
        let label: String
        switch snapshot.mode {
        case .webOnly: label = "Web"
        case .workspaceFiles: label = "Files"
        case .fullComputerAccess: label = "Full"
        }
        return label + (snapshot.opMode ? " · OP" : "")
    }

    static func displayTitle(_ snapshot: AgentAccessSelection.Snapshot?) -> String {
        guard let snapshot else { return "Running agent access unavailable" }
        guard snapshot.opMode else { return title(snapshot.mode) + ", OP Mode off" }
        return title(snapshot.mode) + (snapshot.mode == .fullComputerAccess ? ", OP Mode on" : ", OP Mode on, inactive in this access mode")
    }

    static func displayHelp(_ snapshot: AgentAccessSelection.Snapshot?) -> String {
        guard let snapshot else { return "Running agent access is unavailable." }
        let op: String
        if snapshot.opMode && snapshot.mode == .fullComputerAccess {
            op = " OP Mode is on: approvals are bypassed and ORB self-control is available."
        } else if snapshot.opMode {
            op = " OP Mode is on for this selection but does not bypass approvals or grant ORB control in this access mode."
        } else {
            op = " OP Mode is off."
        }
        return help(mode: snapshot.mode) + op
    }

    static func welcomeMessage(_ mode: AgentAccessMode?) -> String {
        switch mode {
        case .webOnly: "Browse the web, keep memories, and plan tasks."
        case .workspaceFiles: "Browse the web and work with native file tools within the chosen workspace (best-effort checks; not a sandbox)."
        case .fullComputerAccess: "Browse the web, work with files, run commands, and control Mac applications with your user permissions."
        case nil: "The running agent's access is unavailable."
        }
    }

    static func welcomePills(_ mode: AgentAccessMode?) -> [PlaygroundPill] {
        guard let mode else { return [] }
        var pills: [PlaygroundPill] = [
            .init(title: "Web", icon: "globe"),
            .init(title: "Memory", icon: "brain"),
            .init(title: "Planning", icon: "checklist"),
        ]
        if mode != .webOnly { pills.append(.init(title: "Files", icon: "doc.text")) }
        if mode == .fullComputerAccess {
            pills.append(.init(title: "Terminal", icon: "terminal"))
            pills.append(.init(title: "Computer", icon: "desktopcomputer"))
        }
        return pills
    }

    static func title(_ mode: AgentAccessMode) -> String {
        switch mode {
        case .webOnly: "Web Only"
        case .workspaceFiles: "Workspace Files"
        case .fullComputerAccess: "Full Computer Access"
        }
    }

    static func help(mode: AgentAccessMode) -> String {
        switch mode {
        case .webOnly: help(fullComputerAccess: false)
        case .workspaceFiles:
            "Workspace Files: native file tools use best-effort path checks within the chosen folder. No terminal, MCP or computer control. This is not a sandbox. Attachments are shared separately with the model."
        case .fullComputerAccess: help(fullComputerAccess: true)
        }
    }

    static func help(fullComputerAccess: Bool) -> String {
        fullComputerAccess
            ? "Full Computer Access: host-wide files, commands, Mac control and MCP run with your user permissions. Risky actions normally ask for approval; OP Mode bypasses approval. Not a sandbox. Attachments are shared separately with the model."
            : "Web Only: search the web (uses credits), read pages, keep memories and plan tasks. No native file, terminal or MCP tools. Attachments are shared separately with the model."
    }

    /// Shown under the workspace picker. The workspace is one setting shared
    /// by every Agent session, so changing it affects all of them.
    static let workspaceNote =
        "The selected folder applies to every Agent session. Workspace Files uses best-effort native file path checks, not a sandbox. Full Computer Access can reach other folders; commands and MCP run with your user permissions."
}
