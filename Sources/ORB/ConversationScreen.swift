import AppKit
import ORBCore
import ORBDesign
import SwiftUI

/// The conversation screen Chat and Agent share: session sidebar, header,
/// transcript with auto-follow and find, composer, edit / regenerate, export,
/// drop and paste attachments, slash commands and the activity row. The
/// mode-specific parts come from `Mode` (`ChatConversationMode`,
/// `AgentConversationMode`); `ChatView` and `AgentView` are the entry points.
struct ConversationScreen<Mode: ConversationScreenMode>: View {
    var viewModel: BrowserViewModel
    var chatService: ChatService
    var mode: Mode
    private let hasAPIKeyProvider: () -> Bool

    // Composer drafts and edit state live in the app-lifetime StudioStore:
    // leaving the section rebuilds ContentView, which would otherwise destroy
    // a half-written message, its attachments, and any in-progress edit.
    @StudioState private var messageText: String
    @StudioState private var undoSnapshot: UndoToastItem<[StoredConversation]>?
    /// The edit in progress. Nothing is removed until it is sent, so it has
    /// no timer: it lasts until Send or Cancel Edit.
    @StudioState private var pendingEdit: ChatService.ConversationEdit?
    @State private var isSelectingSessions = false
    /// The search field's text. `sessionSearch.applied` is what filters.
    @State private var sessionQuery = ""
    @State private var sessionSearch = SessionSearchQuery()
    @State private var sectionsCache = ConversationSectionsCache()
    @State private var unread = UnreadTracker()
    @AppStorage("playground.requireCommandToSend") private var requireCommandToSend = false
    /// Undo for the last message delete; shown only while no session undo is.
    @State private var messageUndo: UndoToastItem<ChatService.MessageDeletion>? = nil
    @State private var dropTargeted = false
    @LazyState private var pins: ConversationPinStore
    @State private var selectedSessionIDs = Set<UUID>()
    @State private var selectedModelId = ""
    @AppStorage private var defaultModelId: String
    @State private var showSettings: Bool
    /// Width of the whole screen (the detail column); see ConversationLayout.
    @State private var screenWidth: CGFloat = 0
    @AppStorage private var historyCollapsed: Bool
    @State private var focusConversation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showModelPicker = false
    @State private var modelSearchText = ""
    @State private var isPreparingAttachments = false
    @State private var follow = ConversationAutoFollow()
    @State private var pendingFollowScroll: Task<Void, Never>?
    /// Throttle gate: last time we issued a programmatic scroll.
    @State private var lastScrollRequest: ContinuousClock.Instant?
    @FocusState private var inputFocused: Bool
    @State private var searchFocusRequest = false
    @State private var showFind = false
    @State private var findQuery = ""
    @State private var findIndex = 0
    @FocusState private var findFocused: Bool
    @State private var pasteMonitor = ComposerPasteMonitor()

    /// Vertical padding around the transcript; the bottom sentinel sits this
    /// far above the end of the scroll content.
    static var transcriptPadding: CGFloat { 28 }

    init(
        mode: Mode, viewModel: BrowserViewModel, chatService: ChatService,
        hasAPIKey: @escaping () -> Bool = { KeychainManager.hasAPIKey },
        settingsInitiallyShown: Bool = false
    ) {
        self.mode = mode
        self.viewModel = viewModel
        self.chatService = chatService
        self.hasAPIKeyProvider = hasAPIKey
        _showSettings = State(initialValue: settingsInitiallyShown)
        let spec = mode.spec
        _messageText = StudioState(wrappedValue: "", "\(spec.storagePrefix).messageText")
        _undoSnapshot = StudioState(wrappedValue: nil, "\(spec.storagePrefix).undoSnapshot")
        _pendingEdit = StudioState(wrappedValue: nil, "\(spec.storagePrefix).pendingEdit")
        _pins = LazyState(wrappedValue: ConversationPinStore(key: spec.pinKey))
        _defaultModelId = AppStorage(wrappedValue: "", spec.defaultModelKey)
        _historyCollapsed = AppStorage(wrappedValue: false, "\(spec.storagePrefix).historyCollapsed")
    }

    private var spec: ConversationModeSpec { mode.spec }
    private var accent: Color { spec.accent }
    private var hasAPIKey: Bool { hasAPIKeyProvider() }

    /// The edit in progress, when it belongs to the conversation on screen
    /// and its message still exists.
    private var activeEdit: (edit: ChatService.ConversationEdit, replacedCount: Int)? {
        guard let edit = pendingEdit, edit.conversationID == chatService.activeConversation?.id,
            let replaced = chatService.messagesReplaced(by: edit)
        else { return nil }
        return (edit, replaced.count)
    }

    private var context: ConversationScreenContext {
        ConversationScreenContext(
            viewModel: viewModel,
            chatService: chatService,
            messageText: $messageText,
            pendingEdit: $pendingEdit,
            isPreparingAttachments: $isPreparingAttachments,
            showSettings: $showSettings,
            requireCommandToSend: $requireCommandToSend,
            composerFocus: $inputFocused,
            hasAPIKeyProvider: hasAPIKeyProvider,
            currentModelIdProvider: { currentModelId },
            activeEditProvider: { activeEdit },
            openModelPicker: { openModelPicker() }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            // Steps aside while the inspector is open in a narrow window, so
            // the three parts never outgrow the window (ConversationLayout).
            if historyVisible {
                conversationSidebar
                Rectangle()
                    .fill(.orbSurface(0.07))
                    .frame(width: ConversationLayout.dividerWidth)
            }
            mainArea
        }
        // Latched while the inspector is open: hiding or showing the session
        // sidebar changes this width, so re-deciding from it would feed back
        // into layout (AppKit aborts the window after too many constraint
        // passes). Measured with the inspector closed, or once if it opens
        // before any measurement.
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: { width in
            if ConversationLayout.acceptsWidthMeasurement(current: screenWidth, inspectorPresented: showSettings) {
                screenWidth = width
            }
        }
        .background(playgroundBackground)
        .focusedSceneValue(\.conversationActions, conversationActions)
        .onAppear {
            pasteMonitor.install(
                isActive: { inputFocused && !chatService.isStreaming },
                onAttach: { urls in mode.attachPasted(urls, context) },
                onError: { chatService.lastError = $0 }
            )
        }
        .onDisappear {
            pasteMonitor.remove()
            setFocus(false)
        }
        .task {
            chatService.activateConversation(for: spec.playgroundMode)
            if activeEdit == nil { endEdit() }
            selectedModelId = PlaygroundModelDefaults.initialSelection(
                activeModelId: chatService.activeConversation?.modelId,
                preferredModelId: preferredModelId
            )
            viewModel.loadFavorites()
            inputFocused = true
        }
        .onChange(of: selectedModelId) { _, _ in
            mode.modelSelectionDidChange(context)
        }
        .onChange(of: chatService.activeConversation?.modelId) { _, modelId in
            // New Session can change the model without changing the session ID.
            if let modelId { selectedModelId = modelId }
        }
        .onChange(of: chatService.activeConversation?.id) { _, _ in
            resetFollowState()
            closeFind(refocusComposer: false)
            // An edit belongs to one conversation; leaving it ends the edit
            // (nothing was removed, so nothing needs restoring).
            if activeEdit == nil { endEdit() }
            // Session switches (sidebar select, delete, branch, activate) must
            // bring the composer's model along; otherwise the next send hands
            // the stale model to prepareActiveConversation, which overwrites
            // the newly active conversation's model with it.
            if let modelId = chatService.activeConversation?.modelId { selectedModelId = modelId }
        }
        .onChange(of: findQuery) { _, _ in findIndex = 0 }
        .onChange(of: sessionQuery) { _, text in sessionSearch.update(text) }
        .onChange(of: sessionSearch.applied) { _, _ in
            // Selection only ever covers what the filter shows: a hidden
            // session must not ride along into Select All or bulk delete.
            guard !selectedSessionIDs.isEmpty else { return }
            selectedSessionIDs.formIntersection(visibleSessionIDs)
        }
    }

    // MARK: - Layout

    private var mainArea: some View {
        VStack(spacing: 0) {
            header
            Rectangle()
                .fill(.orbSurface(0.07))
                .frame(height: 1)
            if let error = chatService.lastError,
                chatService.lastErrorConversationID == nil || chatService.lastErrorConversationID == chatService.activeConversation?.id
            {
                PlaygroundErrorBanner(message: error, mode: spec.playgroundMode) { chatService.lastError = nil }
            }
            mode.runBanner(context)
            VStack(spacing: 0) {
                messageArea
                composer
            }
            .frame(maxHeight: .infinity)
        }
        .inspector(isPresented: $showSettings) {
            settingsInspector.inspectorColumnWidth(
                min: ConversationLayout.inspectorMinWidth,
                ideal: ConversationLayout.inspectorIdealWidth,
                max: ConversationLayout.inspectorMaxWidth
            )
        }
        .modifier(mode.decoration(context))
        .overlay(alignment: .bottom) { undoToast }
    }

    @ViewBuilder
    private var undoToast: some View {
        if let toast = undoSnapshot {
            UndoToastView(
                message: UndoToast.message(deleted: toast.payload.count),
                token: toast.id,
                undo: {
                    chatService.restore(toast.payload); undoSnapshot = nil
                },
                dismiss: { undoSnapshot = nil }
            )
            .padding(.bottom, 80)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let toast = messageUndo {
            UndoToastView(
                message: UndoToast.message(deletedMessages: toast.payload.count),
                token: toast.id,
                undo: {
                    chatService.restoreMessages(toast.payload); messageUndo = nil
                },
                dismiss: { messageUndo = nil }
            )
            .padding(.bottom, 80)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var playgroundBackground: some View {
        ZStack {
            ORBTheme.surface
            RadialGradient(
                colors: [accent.opacity(spec.backgroundGlow), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 620
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - Sidebar

    private var modeConversations: [ChatConversation] {
        chatService.conversations.filter { $0.mode == spec.playgroundMode }
    }

    private var conversationSidebar: some View {
        VStack(spacing: 0) {
            ConversationSidebarHeader(
                title: spec.sidebarTitle,
                subtitle: spec.sidebarSubtitle,
                icon: spec.sidebarIcon,
                accent: accent,
                onNew: { newConversation() },
                newLabel: spec.newSessionLabel,
                newIcon: spec.newSessionIcon,
                disabled: chatService.isStreaming || isPreparingAttachments,
                isSelecting: isSelectingSessions,
                canSelect: chatService.conversations.contains { $0.mode == spec.playgroundMode },
                onToggleSelecting: {
                    isSelectingSessions.toggle()
                    selectedSessionIDs.removeAll()
                }
            )

            ConversationSearchField(text: $sessionQuery, focusRequest: $searchFocusRequest)
            sessionList
            Spacer(minLength: 0)
            if isSelectingSessions { selectionBar }
            ConversationSidebarFooter(
                statusColor: statusColor,
                statusText: statusText,
                conversation: chatService.activeConversation,
                formattedCost: chatService.formattedCost,
                tokensPerSecond: chatService.runState.context?.conversationID == chatService.activeConversation?.id ? chatService.tokensPerSecond : 0
            )
        }
        .frame(width: ConversationLayout.sessionSidebarWidth)
        .background(ORBTheme.surfaceSunken)
    }

    private var sessionList: some View {
        ConversationSectionsList(
            conversations: modeConversations,
            sections: visibleSections,
            query: sessionSearch.applied,
            onClearQuery: { sessionQuery = "" },
            pins: pins,
            selectedID: chatService.activeConversation?.id,
            accent: accent,
            icon: spec.rowIcon,
            isRunning: { chatService.isRunning(conversationID: $0) },
            onSelect: selectSession,
            onDelete: { undoSnapshot = chatService.deleteConversationsUndoable(ids: [$0.id]).map { UndoToastItem($0) } },
            onExport: { exportConversation($0) },
            isSelecting: isSelectingSessions,
            checked: selectedSessionIDs,
            onToggleCheck: { id in
                if selectedSessionIDs.contains(id) { selectedSessionIDs.remove(id) } else { selectedSessionIDs.insert(id) }
            }
        )
        .environment(\.conversationDeleteIsUndoable, true)
    }

    private var selectionBar: some View {
        let allIDs = visibleSessionIDs
        return ConversationSelectionBar(
            selectedCount: selectedSessionIDs.count,
            totalCount: allIDs.count,
            accent: accent,
            onSelectAll: { selectedSessionIDs = allIDs },
            onClear: { selectedSessionIDs.removeAll() },
            onDelete: {
                undoSnapshot = chatService.deleteConversationsUndoable(ids: selectedSessionIDs).map { UndoToastItem($0) }
                selectedSessionIDs.removeAll()
                isSelectingSessions = false
            }
        )
    }

    // MARK: - Header

    private var historyVisible: Bool {
        ConversationLayout.showsSessionSidebar(
            screenWidth: screenWidth, inspectorPresented: showSettings,
            collapsed: historyCollapsed, focused: focusConversation)
    }

    private func setFocus(_ enabled: Bool) {
        guard focusConversation != enabled else { return }
        focusConversation = enabled
        NotificationCenter.default.post(name: ORBShell.focusConversation, object: enabled)
    }

    private func revealHistory() {
        setFocus(false)
        historyCollapsed = false
        if !ConversationLayout.showsSessionSidebar(screenWidth: screenWidth, inspectorPresented: showSettings) {
            showSettings = false
        }
    }

    private func selectSession(_ conversation: ChatConversation) {
        chatService.selectConversation(conversation)
        selectedModelId = conversation.modelId
    }

    private var header: some View {
        HStack(spacing: ORBMetrics.spacingXXS) {
            ConversationControl(historyVisible ? "Hide history" : "Show history", icon: "clock.arrow.circlepath", selected: historyVisible) {
                if historyVisible { historyCollapsed = true } else { revealHistory() }
            }
            if !historyVisible {
                ConversationControl(spec.newSessionLabel, icon: "square.and.pencil", action: newConversation)
                    .disabled(chatService.isStreaming || isPreparingAttachments)
            }
            PlaygroundHeaderTitle(
                title: chatService.activeConversation?.title ?? spec.untitledTitle,
                subtitle: spec.headerSubtitle, subtitleIcon: spec.headerSubtitleIcon
            ) { name in
                if let id = chatService.activeConversation?.id { chatService.renameConversation(id, to: name) }
            }
            .padding(.leading, ORBMetrics.spacingXXS)
            Spacer(minLength: ORBMetrics.spacingXXS)
            mode.headerAccessories(context)
            if let conversation = chatService.activeConversation { moreActionsMenu(conversation) }
            settingsButton
            ConversationControl(
                focusConversation ? "Exit focus mode" : "Focus on conversation",
                icon: focusConversation ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                selected: focusConversation
            ) {
                if !focusConversation { showSettings = false }
                setFocus(!focusConversation)
            }
        }
        .padding(.horizontal, ORBMetrics.spacingSM)
        .padding(.vertical, ORBMetrics.spacingXS)
    }

    private func moreActionsMenu(_ conversation: ChatConversation) -> some View {
        Menu {
            Button {
                exportConversation(conversation)
            } label: {
                Label("Export as Markdown", systemImage: "square.and.arrow.up")
            }
            Button {
                exportConversationJSON(conversation)
            } label: {
                Label("Export as JSON", systemImage: "curlybraces")
            }
            Button {
                _ = chatService.duplicateConversation(conversation.id)
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            .disabled(chatService.isStreaming)
            Divider()
            Button(role: .destructive) {
                undoSnapshot = chatService.deleteConversationsUndoable(ids: [conversation.id]).map { UndoToastItem($0) }
            } label: {
                Label("Delete Session", systemImage: "trash")
            }
            .disabled(chatService.isRunning(conversationID: conversation.id))
        } label: {
            Image(systemName: "ellipsis.circle")
                .orbFont(size: 13, weight: .semibold)
                .frame(width: 28, height: 28)
                .background(.orbSurface(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
        .accessibilityLabel("More actions")
    }

    private var settingsButton: some View {
        ConversationControl("Session settings", icon: "slider.horizontal.3", selected: showSettings) {
            showSettings.toggle()
        }
        .sheet(isPresented: mode.settingsSheetIsPresented) { mode.settingsSheet(context) }
    }

    private var modelPickerButton: some View {
        Button {
            modelSearchText = ""
            showModelPicker.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .foregroundStyle(accent)
                Text(currentModelId.isEmpty ? "Choose model" : shortModelName(currentModelId))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .orbFont(size: 11, weight: .bold)
                    .foregroundStyle(.tertiary)
            }
            .orbFont(size: 12, weight: .medium)
            .padding(.horizontal, ORBMetrics.spacingXS)
            .frame(height: 30)
            .background(.orbSurface(0.05), in: RoundedRectangle(cornerRadius: ORBMetrics.radiusMD))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 224, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
        .accessibilityLabel("Choose model")
        .accessibilityValue(currentModelId)
        .help("\(spec.modelPickerHelp ?? "Choose a model")\n\(currentModelId)")
        .disabled(chatService.isStreaming || isPreparingAttachments)
        .popover(isPresented: $showModelPicker, arrowEdge: .top) {
            PlaygroundModelPicker(
                models: viewModel.api.models,
                favoriteIds: viewModel.favoriteIds,
                // Only an explicit pick should write back to the service. A
                // delayed selection observer could undo a newer session change.
                selectedModelId: Binding(
                    get: { selectedModelId },
                    set: { modelId in
                        selectedModelId = modelId
                        if let id = chatService.activeConversation?.id, !modelId.isEmpty {
                            chatService.switchModel(modelId, for: id)
                        }
                    }),
                searchText: $modelSearchText,
                toolCapableOnly: mode.toolCapableFilter,
                defaultModelId: $defaultModelId,
                defaultLabel: spec.pickerDefaultLabel,
                accent: accent,
                toggleFavorite: viewModel.toggleFavorite,
                dismiss: { showModelPicker = false }
            )
        }
    }

    private var settingsInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(accent)
                    Text("\(spec.sidebarTitle) Settings")
                        .font(.headline)
                }
                mode.settingsSections(context)
            }
        }
        .padding(18)
    }

    // MARK: - Transcript

    @ViewBuilder
    private var messageArea: some View {
        if let conversation = chatService.activeConversation,
            !conversation.messages.isEmpty
        {
            transcript(conversation)
        } else {
            mode.welcome(context)
                .recentSessions(recentSessions, select: selectSession)
        }
    }

    private var recentSessions: [ChatConversation] {
        // Respect a hidden history. A starter never carries a draft, files or
        // an edit across sessions, and never submits anything to the model.
        guard historyVisible, messageText.isEmpty, !mode.hasDraftAttachments,
            !isSelectingSessions, !isPreparingAttachments, !chatService.isStreaming
        else { return [] }
        let sessions = chatService.conversations
        return ConversationListModel.recentStarters(sessions, mode: spec.playgroundMode, excluding: chatService.activeConversation?.id)
            .compactMap { id in sessions.first { $0.id == id } }
    }

    private func transcript(_ conversation: ChatConversation) -> some View {
        let conversationIsRunning = chatService.isRunning(conversationID: conversation.id)
        let findMatches = showFind ? ChatFindModel.matches(in: conversation.messages, query: findQuery) : []
        let findTarget = ChatFindModel.target(in: findMatches, index: findIndex)
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    transcriptRows(conversation, running: conversationIsRunning, findTarget: findTarget)
                        .frame(maxWidth: ConversationLayout.readingWidth)
                        .padding(.horizontal, ORBMetrics.spacingLG)
                        .padding(.vertical, Self.transcriptPadding)
                        .frame(maxWidth: .infinity)
                }
                .onScrollGeometryChange(for: ConversationScrollMetrics.self) { geometry in
                    ConversationScrollMetrics(geometry, bottomPadding: Self.transcriptPadding)
                } action: { _, metrics in
                    if follow.observe(metrics) {
                        pendingFollowScroll?.cancel()
                        pendingFollowScroll = nil
                    }
                }

                // Offered whenever the latest message is out of view,
                // not only while a reply streams or arrives.
                if !follow.followsLatest && !showFind {
                    jumpToLatestButton(proxy)
                }
            }
            // Watching only the last message's text missed growth from
            // new messages, streaming tool cards, and activity-row
            // changes — so long tool-heavy runs stopped following.
            .onChange(of: conversation.messages.count) { _, count in
                unread.update(messageCount: count, followsLatest: follow.followsLatest)
            }
            .onChange(of: follow.followsLatest) { _, follows in
                unread.update(messageCount: conversation.messages.count, followsLatest: follows)
            }
            .onChange(of: scrollFollowKey(conversation)) { _, _ in
                guard follow.followsLatest else { return }
                requestFollowScroll(proxy)
            }
            // Open at the latest message. The follow-scroll above
            // only reacts to changes, so without this a reopened
            // conversation showed its first message.
            .task(id: conversation.id) { await openAtLatest(proxy) }
            .onChange(of: findTarget) { _, target in
                guard let target else { return }
                // Reading a match must not be yanked back by follow.
                follow.pause()
                pendingFollowScroll?.cancel()
                pendingFollowScroll = nil
                withAnimation(ORBMotion.oneShot(.easeOut(duration: 0.2), system: reduceMotion)) { proxy.scrollTo(target, anchor: .center) }
            }
            .overlay(alignment: .topTrailing) {
                if showFind { findBar(matchCount: findMatches.count) }
            }
            .onDisappear {
                pendingFollowScroll?.cancel(); pendingFollowScroll = nil
            }
        }
    }

    private func transcriptRows(
        _ conversation: ChatConversation, running conversationIsRunning: Bool,
        findTarget: UUID?
    ) -> some View {
        LazyVStack(spacing: 28) {
            ForEach(visibleMessages(conversation)) { message in
                messageRow(message, in: conversation, running: conversationIsRunning)
                    .overlay {
                        if message.id == findTarget {
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(accent.opacity(0.7), lineWidth: 1.5)
                                .padding(-8)
                                .allowsHitTesting(false)
                        }
                    }
                    .id(message.id)
            }

            // Always in the tree to prevent LazyVStack
            // layout thrashing when streaming starts/stops.
            // maxHeight: nil when running (natural height),
            // 0 when idle (collapsed) — avoids unbounded
            // growth that destabilizes scroll calculations.
            mode.activityRow(isActive: conversationIsRunning, context)
                .opacity(conversationIsRunning ? 1 : 0)
                .frame(maxHeight: conversationIsRunning ? nil : 0)
                .clipped()
                .allowsHitTesting(conversationIsRunning)

            Color.clear
                .frame(height: 1)
                .id(spec.bottomAnchorID)
        }
    }

    private func visibleMessages(_ conversation: ChatConversation) -> [ChatMessage] {
        spec.hidesToolMessages ? conversation.messages.filter { $0.role != "tool" } : conversation.messages
    }

    private func messageRow(_ message: ChatMessage, in conversation: ChatConversation, running conversationIsRunning: Bool) -> some View {
        PlaygroundMessageView(
            message: message,
            isStreaming: chatService.isStreamingMessage(message.id, conversationID: conversation.id),
            assistantName: spec.assistantName,
            accent: accent,
            isReasoning: chatService.isReasoningMessage(message.id, conversationID: conversation.id),
            onDelete: conversationIsRunning
                ? nil
                : { messageUndo = chatService.deleteMessageUndoable(message.id, from: conversation.id).map { UndoToastItem($0) } },
            onDeleteWithReply: conversationIsRunning || message.role != "user"
                ? nil
                : { messageUndo = chatService.deleteMessageUndoable(message.id, from: conversation.id, includingReply: true).map { UndoToastItem($0) } },
            onRegenerate: mode.regenerateAction(for: message, in: conversation, running: conversationIsRunning, context),
            onEdit: conversationIsRunning || message.role != "user"
                ? nil
                : { beginEdit(message.id, in: conversation.id) },
            onBranch: conversationIsRunning
                ? nil
                : { if let branch = chatService.branchConversation(from: message.id, in: conversation.id) { selectedModelId = branch.modelId } },
            showToolCalls: spec.showsToolCalls
        )
        .equatable()
    }

    private func jumpToLatestButton(_ proxy: ScrollViewProxy) -> some View {
        Button {
            follow.jumpToLatest()
            withAnimation(ORBMotion.oneShot(.easeOut(duration: 0.2), system: reduceMotion)) {
                proxy.scrollTo(spec.bottomAnchorID, anchor: .bottom)
            }
        } label: {
            Label(UnreadTracker.jumpLabel(unread: unread.unread), systemImage: "arrow.down")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .padding(14)
    }

    // MARK: - Find in conversation

    private func findBar(matchCount: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Find in conversation", text: $findQuery)
                .textFieldStyle(.plain)
                .frame(width: 170)
                .focused($findFocused)
                .onSubmit { stepFind(1, count: matchCount) }
                .onKeyPress(.escape) {
                    closeFind(refocusComposer: true); return .handled
                }
            Text(ChatFindModel.status(query: findQuery, index: findIndex, count: matchCount))
                .orbFont(size: 11, weight: .medium)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            Button {
                stepFind(-1, count: matchCount)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)
            .help("Previous match")
            .accessibilityLabel("Previous match")
            Button {
                stepFind(1, count: matchCount)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)
            .help("Next match (Return)")
            .accessibilityLabel("Next match")
            Button {
                closeFind(refocusComposer: true)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close (Esc)")
            .accessibilityLabel("Close find")
        }
        .orbFont(size: 12)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(.orbSurface(0.10), lineWidth: 0.5) }
        .padding(12)
    }

    private func openFind() {
        showFind = true
        findFocused = true
    }

    private func stepFind(_ delta: Int, count: Int) {
        findIndex = ChatFindModel.stepped(findIndex, by: delta, count: count)
    }

    private func closeFind(refocusComposer: Bool) {
        guard showFind else { return }
        showFind = false
        findQuery = ""
        findIndex = 0
        if refocusComposer { inputFocused = true }
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(spacing: 8) {
            mode.composerAccessories(context)

            if let active = activeEdit {
                EditBanner(message: ConversationEditCopy.banner(replacing: active.replacedCount), cancel: cancelEdit)
            }

            SlashCommandMenu(entries: SlashCommand.suggestions(for: messageText)) { entry in
                messageText = "/" + entry.name + (entry.name == "clear" ? "" : " ")
            }

            composerField

            HStack(spacing: ORBMetrics.spacingXS) {
                let footnote = mode.composerFootnote()
                Text(footnote.text).foregroundStyle(footnote.color).lineLimit(2)
                Spacer(minLength: 0)
                ConversationMeterView(conversation: chatService.activeConversation)
                Text(ComposerKeyPolicy.hint(requireCommand: requireCommandToSend))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .orbFont(size: 11)
            .padding(.horizontal, ORBMetrics.spacingXXS)
        }
        .frame(maxWidth: ConversationLayout.readingWidth)
        .padding(.horizontal, ORBMetrics.spacingLG)
        .padding(.bottom, ORBMetrics.spacingMD)
        .padding(.top, ORBMetrics.spacingXS)
        .frame(maxWidth: .infinity)
        .layoutPriority(1)
    }

    private var composerField: some View {
        VStack(spacing: 0) {
            TextField(composerPlaceholder, text: $messageText, axis: .vertical)
                .textFieldStyle(.plain)
                .orbFont(size: 15)
                .lineLimit(2...7)
                .accessibilityLabel(spec.playgroundMode == .agent ? "Agent task" : "Chat message")
                .focused($inputFocused)
                .composerCaretAtEnd(whenFocused: inputFocused)
                .padding(.horizontal, ORBMetrics.spacingMD)
                .padding(.top, ORBMetrics.spacingMD)
                .padding(.bottom, ORBMetrics.spacingSM)
                .onKeyPress(.upArrow, phases: .down) { press in editLastOnArrow(press) }
                .composerReturnKey(requireCommand: requireCommandToSend, send: sendMessage)

            composerToolbar
        }
        .background(ORBTheme.surfaceRaised)
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(inputFocused ? accent.opacity(0.65) : ORBTheme.stroke, lineWidth: inputFocused ? 1.5 : 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.07), radius: 12, y: 4)
        .fileDropHighlight(dropTargeted, accent: accent)
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        } isTargeted: {
            dropTargeted = $0
        }
    }

    private var composerToolbar: some View {
        HStack(spacing: ORBMetrics.spacingXS) {
            ConversationControl(spec.attachHelp, icon: "paperclip") {
                mode.chooseAttachments(context)
            }
            .disabled(chatService.isStreaming || isPreparingAttachments)
            modelPickerButton
            mode.composerTools(context)
            Spacer(minLength: 0)
            if let gauge = mode.contextGauge(context) { ContextGaugeView(gauge: gauge) }
            sendButton
        }
        .padding(.horizontal, ORBMetrics.spacingSM)
        .padding(.bottom, ORBMetrics.spacingSM)
    }

    private var sendButton: some View {
        Button(action: sendOrStop) {
            Image(systemName: currentSessionRunning ? "stop.fill" : "arrow.up")
                .orbFont(size: 14, weight: .bold)
                .foregroundStyle(ORBTheme.onAccent)
                .frame(width: 34, height: 34)
                .background(canSend || currentSessionRunning ? accent : Color.gray.opacity(0.45))
                .clipShape(Circle())
                .shadow(color: accent.opacity(canSend ? 0.32 : 0), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(!canSend && !currentSessionRunning)
        .help(currentSessionRunning ? spec.stopLabel : spec.sendLabel)
        .accessibilityLabel(currentSessionRunning ? spec.stopLabel : spec.sendLabel)
    }

    // MARK: - Derived values

    private var preferredModelId: String {
        mode.preferredModelId(viewModel: viewModel, storedDefault: defaultModelId)
    }

    private var currentModelId: String {
        selectedModelId.isEmpty ? preferredModelId : selectedModelId
    }

    /// Sessions the sidebar is currently showing (search-filtered). Select All
    /// and the selection count must match the visible list, never every stored
    /// session of the mode.
    private var visibleSessionIDs: Set<UUID> {
        Set(visibleSections.flatMap(\.items).map(\.id))
    }

    /// The sidebar's sections: memoized, filtered by the applied (debounced)
    /// query. A session that is streaming is searched again when its run
    /// ends, not on every frame.
    private var visibleSections: [ConversationListModel.Section] {
        sectionsCache.sections(
            modeConversations, query: sessionSearch.applied, pinned: pins.ids, pinOrder: pins.order,
            isStreaming: { chatService.isRunning(conversationID: $0) })
    }

    private var currentSessionRunning: Bool {
        guard let id = chatService.activeConversation?.id else { return false }
        return chatService.isRunning(conversationID: id)
    }

    private var canSend: Bool {
        let hasText = !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || mode.hasSendableAttachments) && hasAPIKey
            && !chatService.isStreaming && !isPreparingAttachments
    }

    private var composerPlaceholder: String {
        if !hasAPIKey {
            return "Add your OpenRouter API key in Settings → Accounts & Keys…"
        }
        return mode.placeholder(currentModelId: currentModelId)
    }

    private var statusColor: Color {
        if chatService.isStreaming { return .orange }
        return hasAPIKey ? .green : .orange
    }

    private var statusText: String {
        if chatService.isStreaming {
            guard let id = chatService.activeConversation?.id,
                chatService.isRunning(conversationID: id)
            else {
                return spec.otherSessionStatus
            }
            return mode.runningStatus(chatService)
        }
        return hasAPIKey ? spec.readyStatus : "API key needed"
    }

    private func scrollFollowKey(_ conversation: ChatConversation) -> String {
        ConversationScrollFollowKey.make(
            messages: conversation.messages, activityLabel: chatService.activityLabel,
            countsImages: spec.followKeyCountsImages)
    }

    // MARK: - Actions

    private func openModelPicker() {
        guard !chatService.isStreaming else { return }
        modelSearchText = ""
        showModelPicker = true
    }

    private func newConversation() {
        selectedModelId = preferredModelId
        _ = chatService.newConversation(modelId: selectedModelId, mode: spec.playgroundMode)
        messageText = ""
        mode.clearAttachments()
        inputFocused = true
    }

    private func sendOrStop() {
        if currentSessionRunning { chatService.stopStreaming() } else { sendMessage() }
    }

    private func editLastOnArrow(_ press: KeyPress) -> KeyPress.Result {
        guard spec.editsLastMessageOnUpArrow else { return .ignored }
        let composing = ((NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder as? NSTextView)?.hasMarkedText() == true
        guard
            ChatComposerArrowPolicy.editsLastMessage(
                text: messageText, modifiers: press.modifiers, composing: composing,
                hasDrafts: mode.hasSendableAttachments, isEditing: activeEdit != nil, isRunning: currentSessionRunning
            ), let conversation = chatService.activeConversation,
            let last = ChatComposerArrowPolicy.lastUserMessageID(in: conversation.messages)
        else { return .ignored }
        beginEdit(last, in: conversation.id)
        return .handled
    }

    /// Handles `/model`, `/system`, `/clear`. Returns true when the text was a command.
    private func runSlashCommand(_ text: String) -> Bool {
        guard let command = SlashCommand.parse(text) else { return false }
        messageText = ""
        switch command {
        case .clear:
            newConversation()
        case .model(let query):
            modelSearchText = query ?? ""
            showModelPicker = true
        case .system(let prompt):
            if let prompt, let conversation = chatService.activeConversation {
                chatService.updateSystemPrompt(prompt, for: conversation)
            } else {
                showSettings = true
            }
        }
        return true
    }

    private func sendMessage() {
        if !currentSessionRunning, runSlashCommand(messageText) { return }
        guard canSend else {
            if !hasAPIKey {
                chatService.lastError = spec.missingKeyError
            }
            return
        }
        // Sending the edit is what replaces the old messages; until then the
        // edit stays cancellable, including when the attachments fail to load.
        mode.send(context, replacing: activeEdit?.edit)
    }

    private func beginEdit(_ messageID: UUID, in conversationID: UUID) {
        guard let edit = chatService.beginEdit(from: messageID, in: conversationID) else { return }
        pendingEdit = edit
        messageText = edit.text
        mode.didBeginEdit(edit)
        inputFocused = true
    }

    /// Cancel Edit: the conversation was never changed, so this only puts the
    /// composer back. Text the user rewrote is kept as an ordinary draft.
    private func cancelEdit() {
        if let edit = pendingEdit, messageText == edit.text { messageText = "" }
        endEdit()
    }

    /// Drops the edit (and, in Chat, the attachments it carried).
    private func endEdit() {
        guard pendingEdit != nil else { return }
        pendingEdit = nil
        mode.didEndEdit()
    }

    private func handleDrop(_ urls: [URL]) -> Bool {
        guard !chatService.isStreaming, !urls.isEmpty else { return false }
        return mode.attachDropped(urls, context)
    }

    /// Menu-bar actions for this playground (Conversation menu).
    private var conversationActions: ConversationActions {
        let conversation = chatService.activeConversation
        let regenerate: (() -> Void)? = {
            guard let conversation, let last = conversation.messages.last else { return nil }
            return mode.regenerateAction(for: last, in: conversation, running: currentSessionRunning, context)
        }()
        let chooseModel: (() -> Void)? = spec.offersModelShortcut && !chatService.isStreaming ? { openModelPicker() } : nil
        let find: (() -> Void)? = spec.offersFind && !(conversation?.messages.isEmpty ?? true) ? { openFind() } : nil
        return ConversationActions(
            stop: currentSessionRunning ? { chatService.stopStreaming() } : nil,
            regenerate: regenerate,
            copyLastReply: ConversationActionLogic.lastReply(in: conversation).map { text in
                { ConversationActionLogic.copyToPasteboard(text) }
            },
            export: conversation.map { conv in { exportConversation(conv) } },
            searchSessions: {
                revealHistory()
                searchFocusRequest = true
            },
            chooseModel: chooseModel,
            findInConversation: find
        )
    }

    private func exportConversationJSON(_ conv: ChatConversation) {
        if let error = ConversationExporter.saveWithPanel(conv, as: .json) { chatService.lastError = error }
    }

    private func exportConversation(_ conv: ChatConversation) {
        if let error = ConversationExporter.saveWithPanel(conv, as: .markdown) { chatService.lastError = error }
    }

    // MARK: - Auto-follow effects

    private func resetFollowState() {
        pendingFollowScroll?.cancel()
        pendingFollowScroll = nil
        follow.reset()
        lastScrollRequest = nil
    }

    /// Scrolls a just-opened conversation to its latest message. Lazy rows are
    /// measured only as they are realized, so the first jump can land short
    /// of the true end; the later passes settle it. They stop as soon as the
    /// user scrolls away.
    private func openAtLatest(_ proxy: ScrollViewProxy) async {
        proxy.scrollTo(spec.bottomAnchorID, anchor: .bottom)
        for delay in [Duration.milliseconds(60), .milliseconds(240)] {
            do { try await Task.sleep(for: delay) } catch { return }
            guard follow.followsLatest else { return }
            proxy.scrollTo(spec.bottomAnchorID, anchor: .bottom)
        }
    }

    /// Issues a throttled, animation-free scroll-to-bottom. Animation is
    /// intentionally omitted during streaming: content is already growing
    /// at frame rate, so animating each scroll request stacks overlapping
    /// animations and can crash NSScrollView under load.
    private func requestFollowScroll(_ proxy: ScrollViewProxy) {
        let now = ContinuousClock.now
        switch FollowScrollThrottle.decide(
            now: now, lastScroll: lastScrollRequest,
            hasPendingScroll: pendingFollowScroll != nil)
        {
        case .alreadyQueued:
            return
        case .scrollAfter(let remaining):
            pendingFollowScroll = Task { @MainActor in
                do { try await Task.sleep(for: remaining) } catch { return }
                pendingFollowScroll = nil
                guard follow.followsLatest else { return }
                lastScrollRequest = .now
                proxy.scrollTo(spec.bottomAnchorID, anchor: .bottom)
            }
        case .scrollNow:
            lastScrollRequest = now
            proxy.scrollTo(spec.bottomAnchorID, anchor: .bottom)
        }
    }
}
