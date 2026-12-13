import Foundation
import ORBCore
import Observation

// MARK: - Chat and Agent chrome logic (Phase 5)
//
// Pure value types behind the header, sidebar and composer. None of this
// touches streaming or agent data flow; views only read it.

// MARK: Sidebar search, grouping and pinning

extension ChatConversation {
    /// When the session was last used: its newest message, or its creation
    /// for an empty one. Derived (no schema change): messages are appended in
    /// time order and keep their original `createdAt`.
    var lastActivity: Date {
        guard let last = messages.last?.createdAt else { return createdAt }
        return max(createdAt, last)
    }
}

enum ConversationListModel {
    /// Local navigation only. Never turn a transcript, attachment or tool
    /// result into a prompt, and never suggest an empty session.
    static func recentStarters(_ sessions: [ChatConversation], mode: PlaygroundMode, excluding activeID: UUID?) -> [UUID] {
        sessions.filter { $0.mode == mode && $0.id != activeID && !$0.messages.isEmpty }
            .sorted { $0.lastActivity > $1.lastActivity }
            .prefix(2).map(\.id)
    }

    struct Section: Identifiable, Equatable {
        let title: String
        let items: [ChatConversation]
        var id: String { title }
    }

    /// Matches title, model id, or any message text. Whitespace-trimmed, case-insensitive.
    static func filter(_ conversations: [ChatConversation], query: String) -> [ChatConversation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return conversations }
        return conversations.filter { c in
            c.title.localizedCaseInsensitiveContains(q)
                || c.modelId.localizedCaseInsensitiveContains(q)
                || c.messages.contains { $0.content.localizedCaseInsensitiveContains(q) }
        }
    }

    /// Pinned first (in `pinOrder`), then date buckets, newest first. Empty buckets are omitted
    /// and a pinned conversation never appears twice.
    static func sections(
        _ conversations: [ChatConversation],
        query: String = "",
        pinned: Set<UUID>,
        pinOrder: [UUID] = [],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [Section] {
        let visible = filter(conversations, query: query)
        let pinnedItems: [ChatConversation] = {
            let items = visible.filter { pinned.contains($0.id) }
            let rank = Dictionary(uniqueKeysWithValues: pinOrder.enumerated().map { ($1, $0) })
            return items.sorted { (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
        }()
        var result: [Section] = []
        if !pinnedItems.isEmpty { result.append(Section(title: "Pinned", items: pinnedItems)) }

        // Ordered and bucketed by last activity, so a chat you just continued
        // moves to Today; pinned sessions keep their own order on top.
        let rest = visible.filter { !pinned.contains($0.id) }.sorted { $0.lastActivity > $1.lastActivity }
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday

        let buckets: [(String, (Date) -> Bool)] = [
            ("Today", { $0 >= startOfToday }),
            ("Yesterday", { $0 >= startOfYesterday && $0 < startOfToday }),
            ("Previous 7 Days", { $0 >= startOfWeek && $0 < startOfYesterday }),
            ("Older", { $0 < startOfWeek }),
        ]
        for (title, test) in buckets {
            let items = rest.filter { test($0.lastActivity) }
            if !items.isEmpty { result.append(Section(title: title, items: items)) }
        }
        return result
    }
}

/// Memoizes `ConversationListModel.sections`. The sidebar body re-evaluates
/// on every streamed publish (the conversation array changes), and a search
/// query scans every message's text; recompute only when something the
/// sections depend on changed.
@MainActor
final class ConversationSectionsCache {
    struct Key: Equatable {
        struct Item: Equatable {
            let id: UUID, title: String, modelId: String, lastActivity: Date
            let messageCount: Int, lastMessageLength: Int
        }
        let items: [Item]
        let query: String
        let pinned: Set<UUID>
        let pinOrder: [UUID]
        let day: Date
    }

    /// Stands in for the last message's length while its run is streaming.
    private static let streamingLength = -1

    private(set) var computeCount = 0
    private var key: Key?
    private var value: [ConversationListModel.Section] = []

    /// `isStreaming` names the conversations whose last message is still
    /// growing. With a query, their text is searched when the run starts
    /// (the message count changes) and again when it ends, not on every
    /// streamed frame.
    func sections(
        _ conversations: [ChatConversation], query: String, pinned: Set<UUID>, pinOrder: [UUID],
        now: Date = .now, calendar: Calendar = .current,
        isStreaming: (UUID) -> Bool = { _ in false }
    ) -> [ConversationListModel.Section] {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let key = Key(
            items: conversations.map {
                // UTF-8 length: a change detector, and O(1) for native strings
                // where a Character count walks the whole message.
                var lastMessageLength = 0
                if searching {
                    lastMessageLength = isStreaming($0.id) ? Self.streamingLength : ($0.messages.last?.content.utf8.count ?? 0)
                }
                return .init(
                    id: $0.id, title: $0.title, modelId: $0.modelId, lastActivity: $0.lastActivity,
                    messageCount: searching ? $0.messages.count : 0,
                    lastMessageLength: lastMessageLength)
            },
            query: query, pinned: pinned, pinOrder: pinOrder, day: calendar.startOfDay(for: now)
        )
        if key == self.key { return value }
        computeCount += 1
        self.key = key
        value = ConversationListModel.sections(conversations, query: query, pinned: pinned, pinOrder: pinOrder, now: now, calendar: calendar)
        return value
    }
}

/// The session-search text that filters the list. The field keeps its own
/// text; it is debounced into `applied` (as the model browser's search is),
/// so a keystroke does not scan every message of every session. Clearing
/// applies at once.
@MainActor
@Observable
final class SessionSearchQuery {
    nonisolated static let debounce: Duration = .milliseconds(150)

    private(set) var applied = ""
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private var task: Task<Void, Never>?

    init(delay: Duration = SessionSearchQuery.debounce) {
        self.delay = delay
    }

    /// Whether typed text is still waiting to be applied.
    var isPending: Bool { task != nil }

    func update(_ text: String) {
        task?.cancel()
        task = nil
        guard text != applied else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applied = text
            return
        }
        task = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.applied = text
        }
    }
}

/// Persisted, ordered set of pinned conversation IDs. Takes its defaults as a
/// seam so tests never touch the real preferences.
@Observable
final class ConversationPinStore {
    private let defaults: UserDefaults
    private let key: String
    private(set) var order: [UUID]

    init(defaults: UserDefaults = .standard, key: String) {
        self.defaults = defaults
        self.key = key
        let raw = defaults.stringArray(forKey: key) ?? []
        var seen = Set<UUID>()
        order = raw.compactMap(UUID.init(uuidString:)).filter { seen.insert($0).inserted }
    }

    var ids: Set<UUID> { Set(order) }

    func isPinned(_ id: UUID) -> Bool { order.contains(id) }

    func toggle(_ id: UUID) {
        if let index = order.firstIndex(of: id) { order.remove(at: index) } else { order.append(id) }
        save()
    }

    /// Moves `id` to sit immediately before `target`. Unknown IDs are a no-op.
    func move(_ id: UUID, before target: UUID) {
        guard id != target, let from = order.firstIndex(of: id), order.contains(target) else { return }
        order.remove(at: from)
        let to = order.firstIndex(of: target) ?? order.endIndex
        order.insert(id, at: to)
        save()
    }

    func prune(existing: Set<UUID>) {
        let kept = order.filter(existing.contains)
        guard kept != order else { return }
        order = kept
        save()
    }

    private func save() { defaults.set(order.map(\.uuidString), forKey: key) }
}

// MARK: Slash commands

enum SlashCommand: Equatable {
    case model(String?)
    case system(String?)
    case clear

    struct Entry: Equatable, Identifiable {
        let name: String
        let summary: String
        var id: String { name }
    }

    static let catalog: [Entry] = [
        Entry(name: "model", summary: "Choose a model"),
        Entry(name: "system", summary: "Set the system prompt"),
        Entry(name: "clear", summary: "Start a new conversation"),
    ]

    /// Only a single-line message that starts with a known command counts, so
    /// file paths and prose are never swallowed.
    static func parse(_ text: String) -> SlashCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/"), !trimmed.contains("\n") else { return nil }
        let body = trimmed.dropFirst()
        let name = body.prefix { !$0.isWhitespace }
        let argument = body.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
        let arg: String? = argument.isEmpty ? nil : argument
        switch name {
        case "clear": return arg == nil ? .clear : nil
        case "model": return .model(arg)
        case "system": return .system(arg)
        default: return nil
        }
    }

    /// Menu entries while the user is still typing the command word.
    static func suggestions(for text: String) -> [Entry] {
        guard text.hasPrefix("/"), !text.contains(" "), !text.contains("\n") else { return [] }
        let prefix = text.dropFirst().lowercased()
        return catalog.filter { prefix.isEmpty || $0.name.hasPrefix(prefix) }
    }
}

// MARK: Context gauge

struct ContextGauge: Equatable {
    enum Level: Equatable { case normal, warning, critical }

    let usedTokens: Int
    let contextLength: Int

    /// About four bytes per token. UTF-8 length is O(1) for native strings,
    /// unlike `count`, which walks every grapheme.
    static func estimateTokens(_ text: String) -> Int { (text.utf8.count + 3) / 4 }

    static func make(system: String, messages: [String], draft: String, contextLength: Int?) -> ContextGauge? {
        guard let contextLength, contextLength > 0 else { return nil }
        let used = estimateTokens(system) + messages.reduce(0) { $0 + estimateTokens($1) } + estimateTokens(draft)
        return ContextGauge(usedTokens: used, contextLength: contextLength)
    }

    /// Flat allowances for attachments the text estimate cannot measure.
    static let imageAllowance = 1_500
    static let fileAllowance = 3_000
    static let mediaAllowance = 3_000

    static func allowance(for part: MessageContentPart) -> Int {
        switch part {
        case .text(let text, _): return estimateTokens(text)
        case .image: return imageAllowance
        case .file: return fileAllowance
        case .audio, .video: return mediaAllowance
        }
    }

    /// Measured where possible: the newest reply's reported prompt plus
    /// completion tokens cover everything up to and including it, so only
    /// later messages, the draft, and attachment allowances are estimated.
    /// Without a reported usage block it falls back to estimating it all.
    static func make(
        system: String, history messages: [ChatMessage], draft: String, draftAllowance: Int = 0,
        contextLength: Int?
    ) -> ContextGauge? {
        guard let contextLength, contextLength > 0 else { return nil }
        var used = estimateTokens(draft) + draftAllowance
        var newer = messages[...]
        if let index = messages.lastIndex(where: { $0.role == "assistant" && ($0.usage?.promptTokens ?? 0) > 0 }),
            let usage = messages[index].usage
        {
            used += (usage.promptTokens ?? 0) + (usage.completionTokens ?? 0)
            newer = messages[messages.index(after: index)...]
        } else {
            used += estimateTokens(system)
        }
        for message in newer {
            used += estimateTokens(message.content) + (message.parts ?? []).reduce(0) { $0 + allowance(for: $1) }
        }
        return ContextGauge(usedTokens: used, contextLength: contextLength)
    }

    var fraction: Double { min(1, Double(usedTokens) / Double(contextLength)) }
    var isOver: Bool { usedTokens > contextLength }

    var level: Level {
        if isOver || fraction >= 0.9 { return .critical }
        return fraction >= 0.7 ? .warning : .normal
    }

    var percentText: String { isOver ? "100%+" : "\(Int((fraction * 100).rounded()))%" }

    /// Words and symbols carry the level so colour is never the only signal.
    var statusWord: String {
        switch level {
        case .normal: return "Room left"
        case .warning: return "Getting full"
        case .critical: return "Nearly full"
        }
    }

    var symbol: String {
        switch level {
        case .normal: return "circle.dotted"
        case .warning: return "exclamationmark.circle"
        case .critical: return "exclamationmark.triangle.fill"
        }
    }

    var summary: String { "\(BrowserFormat.context(usedTokens)) / \(BrowserFormat.context(contextLength))" }

    var accessibilityLabel: String {
        "Context window \(percentText) used, \(statusWord). Estimated \(usedTokens) of \(contextLength) tokens."
    }
}

// MARK: Presets

enum GenerationPreset: String, CaseIterable, Identifiable {
    case precise, balanced, creative
    var id: String { rawValue }

    var title: String { rawValue.capitalized }

    /// The only field a preset sets. Everything else is left exactly as the user had it.
    var temperature: Double {
        switch self {
        case .precise: return 0.2
        case .balanced: return 0.7
        case .creative: return 1.1
        }
    }

    func applied(to settings: GenerationSettings) -> GenerationSettings {
        var copy = settings
        copy.temperature = temperature
        return copy
    }

    static func matching(temperature: Double?) -> GenerationPreset? {
        guard let temperature else { return nil }
        return allCases.first { abs($0.temperature - temperature) < 0.001 }
    }
}

// MARK: Header meter and run status

enum ConversationMeter {
    static func text(tokens: Int, cost: Double) -> String {
        guard tokens > 0 else { return "No usage yet" }
        let tokenText = tokens < 1000 ? "\(tokens) tokens" : String(format: "%.1fK tokens", Double(tokens) / 1000)
        guard cost > 0 else { return tokenText }
        return "\(tokenText) · \(money(cost))"
    }

    /// One short figure for headers that cannot fit `text`: cost when known, else the token count.
    /// `nil` before any usage, so a narrow header drops the meter instead of wrapping "No usage yet".
    static func compactText(tokens: Int, cost: Double) -> String? {
        guard tokens > 0 else { return nil }
        if cost > 0 { return money(cost) }
        return tokens < 1000 ? "\(tokens)" : String(format: "%.1fK", Double(tokens) / 1000)
    }

    private static func money(_ cost: Double) -> String {
        cost < 0.01 ? String(format: "$%.4f", cost) : String(format: "$%.2f", cost)
    }
}

struct RunStatusSummary: Equatable {
    let turns: Int
    let toolCalls: Int
    let failedToolCalls: Int
    let elapsed: TimeInterval

    var elapsedText: String {
        let total = max(0, Int(elapsed))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var text: String {
        let turnWord = turns == 1 ? "turn" : "turns"
        let toolWord = toolCalls == 1 ? "tool" : "tools"
        var parts = ["\(turns) \(turnWord)", "\(toolCalls) \(toolWord)"]
        if failedToolCalls > 0 { parts.append("\(failedToolCalls) failed") }
        parts.append(elapsedText)
        return parts.joined(separator: " · ")
    }

    /// Counts only messages after the most recent user message (the current run).
    static func make(messages: [ChatMessage], startedAt: Date?, now: Date) -> RunStatusSummary {
        let start = messages.lastIndex { $0.role == "user" }.map { $0 + 1 } ?? 0
        let run = messages[start...]
        let assistants = run.filter { $0.role == "assistant" }
        let calls = assistants.flatMap { $0.toolCalls ?? [] }
        return RunStatusSummary(
            turns: assistants.count,
            toolCalls: calls.count,
            failedToolCalls: calls.filter(\.isError).count,
            elapsed: startedAt.map { now.timeIntervalSince($0) } ?? 0
        )
    }
}

// MARK: Unread while scrolled

struct UnreadTracker: Equatable {
    private(set) var unread = 0
    private var baseline: Int?

    mutating func update(messageCount: Int, followsLatest: Bool) {
        if followsLatest {
            baseline = messageCount
            unread = 0
            return
        }
        let base = min(baseline ?? messageCount, messageCount)
        baseline = base
        unread = max(0, messageCount - base)
    }

    static func jumpLabel(unread: Int) -> String {
        switch unread {
        case ...0: return "Jump to latest"
        case 1: return "1 new message"
        default: return "\(unread) new messages"
        }
    }
}

// MARK: Undo toast

/// One showing of an undo toast: the payload plus the identity of the showing.
/// The id keys the auto-dismiss timer (`.task(id:)`), because the message text
/// is not unique — two "Deleted 1 session" toasts must each get their own
/// countdown, and the second must not die on the first one's timer.
struct UndoToastItem<Payload> {
    let id = UUID()
    let payload: Payload

    init(_ payload: Payload) { self.payload = payload }
}

enum UndoToast {
    static let visibleDuration: TimeInterval = 8

    static func message(deleted count: Int) -> String {
        "Deleted \(count) session\(count == 1 ? "" : "s")"
    }

    static func message(deletedMessages count: Int) -> String {
        count == 1 ? "Deleted message" : "Deleted \(count) messages"
    }

}

// MARK: Edit in progress

enum ConversationEditCopy {
    /// Banner text while a message is being edited. `count` is how many
    /// messages sending will replace: the edited one plus everything after.
    static func banner(replacing count: Int) -> String {
        let following = count - 1
        guard following > 0 else { return "Editing your message. Sending replaces it." }
        return "Editing an earlier message. Sending replaces it and the \(following) message\(following == 1 ? "" : "s") after it."
    }
}

// MARK: Stored generation settings

/// `GenerationSettings` as an `@AppStorage` value (JSON text), so Chat's
/// advanced settings survive a section switch and a relaunch like the Agent's
/// sliders do. Text that no longer decodes (a field added by an update) reads
/// as nil, which makes `@AppStorage` fall back to its default.
struct StoredGenerationSettings: RawRepresentable, Equatable {
    var value: GenerationSettings

    init(_ value: GenerationSettings) { self.value = value }

    init?(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(GenerationSettings.self, from: data)
        else { return nil }
        value = decoded
    }

    var rawValue: String {
        guard let data = try? JSONEncoder().encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: Quick sampling ("model default" is a real choice)

/// The quick temperature control. nil means "send nothing" so the provider's
/// own default applies; ORB never invents one.
struct QuickSampling: Equatable {
    var temperature: Double?

    var requestTemperature: Double? { temperature }
    var display: String { temperature.map { String(format: "%.2f", $0) } ?? "Model default" }
    /// Where the slider rests while the value is unset.
    var sliderValue: Double { temperature ?? 0.7 }
}

// MARK: Approval presentation

struct ApprovalPresentation: Equatable {
    enum Risk: Equatable { case elevated, high }

    let risk: Risk
    let title: String
    let symbol: String
    let riskWord: String
    /// The key argument in full (the shell command, file path, URL, script),
    /// or nil when the tool has none. Shown prominently, never truncated.
    let primary: String?
    let primaryLabel: String?
    /// Every argument, pretty-printed. Capped only as a rendering guard.
    let displaySummary: String
    /// Characters of `displaySummary` cut by the rendering cap (0 = none).
    let hiddenCharacters: Int

    /// Rendering guard for pathological payloads (e.g. a whole file being
    /// written). Anything cut is announced, never silently dropped.
    static let displayLimit = 20_000

    static func make(toolName: String, server: String?, summary: String) -> ApprovalPresentation {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let object = JSONValue.parse(trimmed)?.objectValue
        let (primaryLabel, primary) = primaryArgument(arguments: object)
        let pretty = object.map { prettyJSON(.object($0)) } ?? trimmed
        let hidden = max(0, pretty.count - displayLimit)
        let shown = pretty.isEmpty ? "No arguments." : String(pretty.prefix(displayLimit))
        func build(_ risk: Risk, _ title: String, _ symbol: String, _ word: String) -> ApprovalPresentation {
            .init(
                risk: risk, title: title, symbol: symbol, riskWord: word,
                primary: primary, primaryLabel: primaryLabel,
                displaySummary: shown, hiddenCharacters: hidden)
        }
        switch toolName {
        case "run_command":
            return build(.high, "Run a command on this Mac?", "terminal.fill", "High risk")
        case "run_applescript", "computer_action", "open_application", "open_url", "capture_screen", "view_image":
            return build(.high, "Let the agent control this Mac?", "desktopcomputer.trianglebadge.exclamationmark", "High risk")
        default:
            let name = server ?? "an MCP server"
            return build(.elevated, "Allow a tool from \(name)?", "puzzlepiece.extension.fill", "Needs review")
        }
    }

    private static func prettyJSON(_ value: JSONValue) -> String {
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: value.anyValue, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        else { return value.jsonText }
        return String(decoding: data, as: UTF8.self)
    }

    private static let primaryKeys: [(key: String, label: String)] = [
        ("command", "Command"), ("script", "Script"), ("path", "Path"), ("url", "URL"),
        ("application", "Application"), ("app", "Application"), ("action", "Action"), ("uri", "URI"),
    ]

    private static func primaryArgument(arguments: [String: JSONValue]?) -> (String?, String?) {
        guard let arguments else { return (nil, nil) }
        for candidate in primaryKeys {
            if let value = arguments[candidate.key]?.stringValue, !value.isEmpty {
                return (candidate.label, value)
            }
        }
        return (nil, nil)
    }
}

/// Prompts show one at a time, in arrival order.
struct ApprovalQueue {
    private var requests: [ApprovalCoordinator.Request] = []

    var current: ApprovalCoordinator.Request? { requests.first }
    var waiting: Int { max(0, requests.count - 1) }

    mutating func enqueue(_ request: ApprovalCoordinator.Request) { requests.append(request) }
    mutating func resolve(_ id: UUID) { requests.removeAll { $0.id == id } }
}

// MARK: Composer keys

enum ComposerKeyPolicy {
    /// What a Return key press in the composer does.
    enum ReturnAction: Equatable {
        case send
        /// Insert a line break at the cursor.
        case newline
        /// Leave the key to the text field.
        case passThrough
    }

    /// Shift-Return is always a newline. With `requireCommand`, plain Return is too.
    static func shouldSend(command: Bool, shift: Bool, requireCommand: Bool) -> Bool {
        if shift { return false }
        return requireCommand ? command : true
    }

    /// Decides a Return press. Two cases belong to the text field: an input
    /// method uses Return to commit its composition (`composing`), and
    /// Option-Return is the field's own line break.
    static func returnAction(command: Bool, shift: Bool, option: Bool, composing: Bool, requireCommand: Bool) -> ReturnAction {
        if composing { return .passThrough }
        if option, !command { return .passThrough }
        return shouldSend(command: command, shift: shift, requireCommand: requireCommand) ? .send : .newline
    }

    static func hint(requireCommand: Bool) -> String {
        requireCommand ? "⌘↩ send · ↩ new line" : "↩ send · ⇧↩ new line"
    }
}

// MARK: Approval presenter

/// Bridges `ApprovalCoordinator` (an actor) to the UI. The coordinator's
/// handler awaits `present`; the sheet calls `decide`. Anything still open
/// when a run stops is denied, so nothing is ever approved by default.
@MainActor
@Observable
final class ApprovalPresenter {
    private(set) var queue = ApprovalQueue()
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<ApprovalCoordinator.Decision, Never>] = [:]

    func present(_ request: ApprovalCoordinator.Request) async -> ApprovalCoordinator.Decision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .denied)
                    return
                }
                waiting[request.id] = continuation
                queue.enqueue(request)
            }
        } onCancel: {
            Task { @MainActor in self.decide(request.id, .denied) }
        }
    }

    func decide(_ id: UUID, _ decision: ApprovalCoordinator.Decision) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        queue.resolve(id)
        continuation.resume(returning: decision)
    }

    func denyAll() {
        let pending = waiting
        waiting.removeAll()
        queue = ApprovalQueue()
        for continuation in pending.values { continuation.resume(returning: .denied) }
    }
}
