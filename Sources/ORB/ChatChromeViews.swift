import AppKit
import ORBCore
import ORBDesign
import SwiftUI

// MARK: - Chat and Agent chrome components (Phase 5)

/// Consistent keyboard-focusable hit target for conversation controls.
struct ConversationControl: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void

    init(_ title: String, icon: String, selected: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.selected = selected
        self.action = action
    }

    var body: some View {
        ORBIconButton(systemImage: icon, label: title, help: title, action: action)
            .background(selected ? ORBTheme.selection : Color.clear, in: RoundedRectangle(cornerRadius: ORBMetrics.radiusSM))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ConversationSearchField: View {
    @Binding var text: String
    @Binding var focusRequest: Bool
    @FocusState private var focused: Bool

    /// Search Sessions can reveal a hidden sidebar. Consume the command in
    /// the parent so mounting the field again won't repeat it.
    func consumeFocusRequest() -> Bool {
        guard focusRequest else { return false }
        focusRequest = false
        return true
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search sessions", text: $text)
                .textFieldStyle(.plain)
                .font(ORBFont.footnote)
                .focused($focused)
                .onChange(of: focusRequest, initial: true) {
                    if consumeFocusRequest() { focused = true }
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(.orbSurface(0.06), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

/// Date-grouped, pin-aware session list shared by Chat and Agent.
struct ConversationSectionsList: View {
    let conversations: [ChatConversation]
    /// Memoized by the screen (`ConversationSectionsCache`), which also
    /// derives the selection bar's visible set from them.
    let sections: [ConversationListModel.Section]
    /// The applied search text (debounced; the field keeps its own).
    let query: String
    let onClearQuery: () -> Void
    var pins: ConversationPinStore
    let selectedID: UUID?
    let accent: Color
    let icon: String
    let isRunning: (UUID) -> Bool
    let onSelect: (ChatConversation) -> Void
    let onDelete: (ChatConversation) -> Void
    let onExport: (ChatConversation) -> Void
    var isSelecting = false
    var checked: Set<UUID> = []
    let onToggleCheck: (UUID) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: ORBMetrics.spacingXXS, pinnedViews: [.sectionHeaders]) {
                if conversations.isEmpty {
                    EmptyConversationList(accent: accent)
                } else if sections.isEmpty {
                    VStack(spacing: 6) {
                        Text("No sessions match “\(query)”").font(ORBFont.footnote).foregroundStyle(.secondary)
                        Button("Clear search", action: onClearQuery).buttonStyle(.link).font(ORBFont.footnote)
                    }
                    .padding(.top, 24)
                } else {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.items) { conversation in
                                ConversationRow(
                                    conversation: conversation,
                                    isSelected: selectedID == conversation.id,
                                    isRunning: isRunning(conversation.id),
                                    accent: accent,
                                    icon: section.title == "Pinned" ? "pin.fill" : icon,
                                    onSelect: { onSelect(conversation) },
                                    onDelete: { onDelete(conversation) },
                                    onExport: { onExport(conversation) },
                                    isSelecting: isSelecting,
                                    isChecked: checked.contains(conversation.id),
                                    onToggleCheck: { onToggleCheck(conversation.id) },
                                    isPinned: pins.isPinned(conversation.id),
                                    onTogglePin: { pins.toggle(conversation.id) }
                                )
                                .draggable(conversation.id.uuidString)
                                .dropDestination(for: String.self) { items, _ in
                                    guard section.title == "Pinned", pins.isPinned(conversation.id),
                                        let raw = items.first, let id = UUID(uuidString: raw), pins.isPinned(id)
                                    else { return false }
                                    pins.move(id, before: conversation.id)
                                    return true
                                }
                            }
                        } header: {
                            HStack {
                                Text(section.title)
                                    .orbFont(size: 11, weight: .bold)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(section.items.count)")
                                    .orbFont(size: 11, weight: .semibold, design: .monospaced)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 4).padding(.vertical, 5)
                            .background(.ultraThinMaterial.opacity(0.92))
                            .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
        }
    }
}

/// Estimated context use. Words and a symbol accompany the colour.
struct ContextGaugeView: View {
    let gauge: ContextGauge

    private var tint: Color {
        switch gauge.level {
        case .normal: return .secondary
        case .warning: return ORBTheme.warning
        case .critical: return .red
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                Image(systemName: gauge.symbol)
                ProgressView(value: gauge.fraction).frame(width: 46).tint(tint)
                Text(gauge.level == .normal ? gauge.summary : "\(gauge.statusWord) · \(gauge.summary)")
                    .monospacedDigit()
            }
            .fixedSize()
            Label(gauge.percentText, systemImage: gauge.symbol).monospacedDigit().fixedSize()
            Image(systemName: gauge.symbol)
        }
        .orbFont(size: 11, weight: .medium)
        .foregroundStyle(tint)
        .help(gauge.accessibilityLabel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.accessibilityLabel)
    }
}

struct SlashCommandMenu: View {
    let entries: [SlashCommand.Entry]
    let pick: (SlashCommand.Entry) -> Void

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { entry in
                    Button {
                        pick(entry)
                    } label: {
                        HStack {
                            Text("/" + entry.name).orbFont(size: 12, weight: .semibold, design: .monospaced)
                            Text(entry.summary).font(ORBFont.caption).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                }
            }
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.1)) }
        }
    }
}

/// Precise / Balanced / Creative plus "Model default" which omits temperature.
struct PresetPicker: View {
    @Binding var temperature: Double
    let accent: Color

    var body: some View {
        HStack(spacing: 6) {
            ForEach(GenerationPreset.allCases) { preset in
                let on = GenerationPreset.matching(temperature: temperature) == preset
                Button {
                    temperature = preset.temperature
                } label: {
                    Text(preset.title)
                        .font(ORBFont.caption.weight(.medium))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(on ? accent.opacity(0.2) : Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
                .help("\(preset.title): temperature \(String(format: "%.1f", preset.temperature))")
            }
        }
    }
}

/// Pinned strip for an Agent run: turns, tools, failures, elapsed, cancel.
struct AgentRunStatusStrip: View {
    let messages: [ChatMessage]
    let startedAt: Date?
    let phaseText: String
    let cancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let s = RunStatusSummary.make(messages: messages, startedAt: startedAt, now: context.date)
            HStack(spacing: ORBMetrics.spacingXS) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(phaseText).font(ORBFont.footnote.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(phaseText)
                    Text(s.text).font(ORBFont.footnote).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                if s.failedToolCalls > 0 {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ORBTheme.warning)
                        .accessibilityLabel("\(s.failedToolCalls) tool calls failed")
                }
                Spacer(minLength: 0)
                Button("Cancel run", action: cancel).controlSize(.small)
                    .help("Cancel run (⌘.)")
            }
            .padding(.horizontal, ORBMetrics.spacingMD).padding(.vertical, ORBMetrics.spacingXS)
            .background(ORBTheme.accentSubtle)
        }
    }
}

struct ConversationMeterView: View {
    let conversation: ChatConversation?

    var body: some View {
        if let conversation {
            let full = ConversationMeter.text(tokens: conversation.totalTokens, cost: conversation.totalCost)
            // Never wrap: show the full meter when it fits, else one figure, else nothing (tooltip keeps it).
            ViewThatFits(in: .horizontal) {
                meterText(full)
                if let compact = ConversationMeter.compactText(
                    tokens: conversation.totalTokens,
                    cost: conversation.totalCost)
                {
                    meterText(compact)
                }
                Color.clear.frame(width: 0, height: 0)
            }
            .help("Tokens and cost for this session: \(full)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(full)
        }
    }

    private func meterText(_ text: String) -> some View {
        Text(text)
            .orbFont(size: 11, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }
}

/// Capsule header control that never wraps: full label when the header has room, icon-only otherwise.
/// Replaces ad-hoc pills that rendered one letter per line ("C/o/m/p/u/t/e/r") in a 960pt window.
struct HeaderPill: View {
    let title: String
    let systemImage: String
    let tint: Color
    var foreground: Color? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            pill { Label(title, systemImage: systemImage) }
            pill { Image(systemName: systemImage) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }

    private func pill<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .labelStyle(PillLabelStyle())
            .orbFont(size: 11, weight: .semibold)
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(foreground ?? tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(tint.opacity(0.11), in: Capsule())
    }

    private struct PillLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 5) {
                configuration.icon; configuration.title
            }
        }
    }
}

/// Give the title the flexible space; keep the mode description in help
/// instead of a second line of permanent chrome.
struct PlaygroundHeaderTitle: View {
    let title: String
    let subtitle: String
    let subtitleIcon: String
    let rename: (String) -> Void

    var body: some View {
        HStack(spacing: ORBMetrics.spacingXS) {
            Image(systemName: subtitleIcon).foregroundStyle(.secondary).help(subtitle).accessibilityHidden(true)
            EditableTitle(title: title, commit: rename)
        }
        .frame(minWidth: 42, maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)
    }
}

/// Title that turns into a text field on double-click; Return commits, Escape cancels.
struct EditableTitle: View {
    let title: String
    let commit: (String) -> Void
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if editing {
                TextField("Title", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { finish(save: true) }
                    .onExitCommand { finish(save: false) }
                    .onChange(of: focused) { _, now in if !now && editing { finish(save: true) } }
            } else {
                Text(title)
                    .lineLimit(1)
                    .onTapGesture(count: 2) { begin() }
                    .help("\(title) · Double-click to rename")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Double tap to rename")
                    .accessibilityAction(named: "Rename") { begin() }
            }
        }
        .orbFont(size: 15, weight: .semibold)
    }

    private func begin() { draft = title; editing = true; focused = true }

    private func finish(save: Bool) {
        guard editing else { return }
        editing = false
        if save { commit(draft) }
    }
}

/// Bottom-of-window toast with an Undo button; dismisses itself.
struct UndoToastView: View {
    let message: String
    var symbol: String = "trash"
    /// Identity of this showing; keys the auto-dismiss timer. Falls back to
    /// the message for callers without per-toast identity — pass a fresh id
    /// (e.g. `UndoToastItem.id`) so a replacement toast restarts its own
    /// countdown even when the message text is identical.
    var token: UUID? = nil
    /// Library removals expire durably, not eight seconds after a view mounts.
    /// Nil preserves the original presentation-relative API for Chat/Agent.
    var expiresAt: Date? = nil
    var isBusy = false
    let undo: () -> Void
    let dismiss: () -> Void

    private struct DismissIdentity: Hashable {
        let token: String
        let expiresAt: Date?
        let isBusy: Bool
    }

    func remainingDuration(at now: Date) -> TimeInterval {
        expiresAt.map { max(0, $0.timeIntervalSince(now)) } ?? UndoToast.visibleDuration
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(message).font(ORBFont.footnote.weight(.medium))
            // No ⌘Z keyboard shortcut: while the toast is up it would hijack
            // Undo inside the composer's text field.
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                Button(isBusy ? "Restoring…" : "Undo") {
                    guard !isBusy, remainingDuration(at: Date()) > 0 else { return }
                    undo()
                }
                .buttonStyle(.link)
                .disabled(isBusy || remainingDuration(at: context.date) <= 0)
            }
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain).accessibilityLabel("Dismiss")
            .disabled(isBusy)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().stroke(Color.primary.opacity(0.12)) }
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        .padding(.bottom, 16)
        .task(id: DismissIdentity(token: token?.uuidString ?? message, expiresAt: expiresAt, isBusy: isBusy)) {
            // Returning on cancellation matters: a superseded toast's timer
            // must not dismiss the toast that replaced it and wipe its undo.
            // A restore owns its token until its callback; never finalize under
            // it. When it finishes, a new task uses the ORIGINAL durable expiry.
            guard !isBusy else { return }
            do { try await Task.sleep(for: .seconds(remainingDuration(at: Date()))) } catch { return }
            guard !Task.isCancelled else { return }
            dismiss()
        }
        .accessibilityElement(children: .combine)
    }
}

/// Shown above the composer while a message is being edited. It stays until
/// the edit is sent or cancelled — nothing is removed before the send, so
/// there is no timer.
struct EditBanner: View {
    let message: String
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil").accessibilityHidden(true)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Cancel Edit", action: cancel)
                .buttonStyle(.link)
                .help("Stop editing and keep the conversation as it is")
        }
        .font(ORBFont.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.orbSurface(0.05), in: RoundedRectangle(cornerRadius: 9))
    }
}

extension View {
    /// Return-key handling for the multi-line composers.
    ///
    /// A vertical `TextField` submits on every Return, Shift-Return included,
    /// and inserts no line break, so the key is taken before the field editor
    /// sees it: send, or insert the line break at the cursor.
    func composerReturnKey(requireCommand: Bool, send: @escaping () -> Void) -> some View {
        onKeyPress(.return, phases: .down) { press in
            // The key window is the normal case; the fallbacks cover a window
            // that receives keys without being key (accessibility, scripting).
            let editor: NSResponder? =
                (NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder as? NSTextView
                ?? NSApp.windows.lazy.compactMap { $0.firstResponder as? NSTextView }.first
            switch ComposerKeyPolicy.returnAction(
                command: press.modifiers.contains(.command),
                shift: press.modifiers.contains(.shift),
                option: press.modifiers.contains(.option),
                composing: (editor as? NSTextView)?.hasMarkedText() == true,
                requireCommand: requireCommand
            ) {
            case .send:
                send()
            case .newline:
                // Never swallow the key without inserting the line break.
                guard editor?.tryToPerform(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), with: nil) == true else {
                    return .ignored
                }
            case .passThrough:
                return .ignored
            }
            return .handled
        }
        // Submits that do not arrive as a Return key press (keypad Enter).
        .onSubmit {
            let flags = NSEvent.modifierFlags
            if ComposerKeyPolicy.shouldSend(command: flags.contains(.command), shift: flags.contains(.shift), requireCommand: requireCommand) { send() }
        }
    }

    /// Puts the caret at the end of a restored draft when the composer takes
    /// focus. AppKit selects a field's whole text on focus, so without this
    /// the first keystroke after returning to Chat or Agent replaces the draft.
    func composerCaretAtEnd(whenFocused focused: Bool) -> some View {
        onChange(of: focused) { _, isFocused in
            guard isFocused else { return }
            DispatchQueue.main.async {
                guard
                    let editor = (NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder as? NSTextView
                        ?? NSApp.windows.lazy.compactMap({ $0.firstResponder as? NSTextView }).first
                else { return }
                let length = editor.string.utf16.count
                // Only undo the automatic select-all; a selection the user made stays.
                guard length > 0, editor.selectedRange() == NSRange(location: 0, length: length) else { return }
                editor.setSelectedRange(NSRange(location: length, length: 0))
            }
        }
    }

    /// Dashed accent outline while files are dragged over.
    func fileDropHighlight(_ targeted: Bool, accent: Color) -> some View {
        overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    .overlay { Label("Drop to attach", systemImage: "paperclip").font(ORBFont.footnote.weight(.semibold)).foregroundStyle(accent) }
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Modal prompt for one risky tool call. Escape denies; plain Return does
/// nothing (no button is the default action), so a Return meant for the
/// composer can never approve. Approval needs a click or the deliberate ⌘Return
/// (see `ApprovalSheetKeys`), and both approve buttons arm only after a short
/// delay so a keystroke already in flight cannot land on them.
struct ApprovalSheet: View {
    let request: ApprovalCoordinator.Request
    let waiting: Int
    let decide: (ApprovalCoordinator.Decision) -> Void
    @State private var armed = false

    var body: some View {
        let p = ApprovalPresentation.make(toolName: request.toolName, server: request.server, summary: request.summary)
        let details = ApprovalDetails.make(request)
        let tint: Color = details.isHighRisk ? .red : ORBTheme.warning
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: details.symbol).orbFont(size: 26).foregroundStyle(tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(details.title).font(ORBFont.headline)
                    Label(
                        details.isHighRisk ? "High risk" : p.riskWord,
                        systemImage: details.isHighRisk ? "exclamationmark.triangle.fill" : "exclamationmark.circle"
                    )
                    .font(ORBFont.caption.weight(.semibold))
                    .foregroundStyle(tint)
                }
            }
            Text("The agent wants to use \(request.toolName).")
                .font(ORBFont.footnote).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(details.fields.enumerated()), id: \.offset) { _, field in
                        ApprovalFieldView(field: field)
                    }
                    DisclosureGroup(details.fields.isEmpty ? "Arguments" : "All arguments") {
                        Text(p.displaySummary)
                            .orbFont(size: 12, design: .monospaced)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(.orbSurface(0.06), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .font(ORBFont.caption)
                }
            }
            .frame(maxHeight: 360)
            if p.hiddenCharacters > 0 {
                Label("\(p.hiddenCharacters) characters hidden — too long to display in full", systemImage: "eye.slash")
                    .font(ORBFont.caption.weight(.semibold))
                    .foregroundStyle(ORBTheme.warning)
            }
            if waiting > 0 {
                Text("\(waiting) more waiting").font(ORBFont.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("⌘↩ approves once · esc denies")
                    .font(ORBFont.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Deny") { decide(.denied) }
                    .keyboardShortcut(ApprovalSheetKeys.shortcut(for: .denied))
                Button(details.sessionButtonTitle) { decide(.approvedForSession) }
                    .help(details.sessionButtonHelp)
                    .disabled(!armed)
                Button("Approve once") { decide(.approved) }
                    .keyboardShortcut(ApprovalSheetKeys.shortcut(for: .approved))
                    .help("Approve only this call (⌘↩)")
                    .disabled(!armed)
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
        .task(id: request.id) {
            armed = false
            try? await Task.sleep(for: ApprovalSheetKeys.armingDelay)
            armed = true
        }
    }
}

/// One labelled argument in the approval sheet.
private struct ApprovalFieldView: View {
    let field: ApprovalDetails.Field

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(field.label).font(ORBFont.caption.weight(.semibold)).foregroundStyle(.secondary)
            if field.isBlock {
                ScrollView {
                    Text(field.value)
                        .orbFont(size: 12, design: .monospaced)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 180)
                .background(.orbSurface(0.06), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text(field.value)
                    .orbFont(size: 12, design: .monospaced)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Observes the presenter directly so the sheet appears the moment a request is queued.
struct ApprovalSheetModifier: ViewModifier {
    var presenter: ApprovalPresenter
    var isPresentationHost = true

    func body(content: Content) -> some View {
        content.sheet(
            item: Binding(
                get: { isPresentationHost ? presenter.queue.current : nil },
                // Any dismissal that is not an explicit button press is a denial.
                set: { if isPresentationHost, $0 == nil, let id = presenter.queue.current?.id { presenter.decide(id, .denied) } }
            )
        ) { request in
            ApprovalSheet(request: request, waiting: presenter.queue.waiting) { presenter.decide(request.id, $0) }
        }
    }
}
