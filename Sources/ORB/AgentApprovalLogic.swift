import AppKit
import ORBCore
import SwiftUI

// MARK: - Approval sheet keys (AGENT-1)

/// Keyboard policy for the approval sheet. Plain Return must never approve:
/// the user is often still typing a follow-up in the composer when the sheet
/// takes key focus, and the next Return would run a command they never read.
/// Only an explicit click or the deliberate ⌘Return approves.
enum ApprovalSheetKeys {
    enum Key: Equatable { case returnKey, escape, other }

    /// What a key press in the sheet does. Nil = nothing.
    static func decision(for key: Key, command: Bool) -> ApprovalCoordinator.Decision? {
        switch key {
        case .escape: return .denied
        case .returnKey: return command ? .approved : nil
        case .other: return nil
        }
    }

    /// The SwiftUI shortcut bound to each button. No button owns plain
    /// Return (`.defaultAction`), so it cannot click anything.
    static func shortcut(for decision: ApprovalCoordinator.Decision) -> KeyboardShortcut? {
        switch decision {
        case .denied: return .cancelAction
        case .approved: return KeyboardShortcut(.return, modifiers: .command)
        case .approvedForSession: return nil
        }
    }

    /// Approve buttons stay disabled briefly after the sheet appears, so a
    /// keystroke already in flight cannot land on them.
    static let armingDelay: Duration = .milliseconds(600)

    static func isArmed(elapsed: Duration) -> Bool { elapsed >= armingDelay }
}

// MARK: - Tool-aware approval details (AGENT-5, AGENT-6)

/// Every security-relevant argument of a risky call, labelled, in the order
/// the user should read them. `ApprovalPresentation` (shared chrome) supplies
/// the risk styling; this adds the fields it cannot know about.
struct ApprovalDetails: Equatable {
    struct Field: Equatable {
        let label: String
        let value: String
        /// Monospaced, scrollable block (commands, scripts, diffs).
        var isBlock = false
    }

    let title: String
    let symbol: String
    let isHighRisk: Bool
    let fields: [Field]
    /// Text for the "allow for this run" button.
    let sessionButtonTitle: String
    let sessionButtonHelp: String

    static func make(_ request: ApprovalCoordinator.Request, workspace: String? = nil) -> ApprovalDetails {
        let base = ApprovalPresentation.make(toolName: request.toolName, server: request.server, summary: request.summary)
        let arguments = JSONValue.parse(request.summary.trimmingCharacters(in: .whitespacesAndNewlines))?.objectValue ?? [:]
        func value(_ key: String) -> String? {
            guard let raw = arguments[key] else { return nil }
            if let text = raw.stringValue { return text.isEmpty ? nil : text }
            if case .null = raw { return nil }
            return raw.jsonText
        }
        var fields: [Field] = []
        if let reason = request.reason { fields.append(.init(label: "Why ORB is asking", value: reason)) }

        var title = base.title
        var symbol = base.symbol
        var high = base.risk == .high
        switch request.toolName {
        case "run_command":
            if let command = value("command") { fields.append(.init(label: "Command", value: command, isBlock: true)) }
            let directory = request.resolvedPath ?? value("working_directory") ?? workspace ?? "the workspace"
            fields.append(.init(label: "Runs in", value: directory))
            if let timeout = value("timeout_seconds") { fields.append(.init(label: "Time limit", value: "\(timeout) s")) }
        case "open_application":
            fields.append(.init(label: "Application", value: value("name") ?? value("application") ?? "(none given)"))
        case "open_url":
            fields.append(.init(label: "URL", value: value("url") ?? "(none given)"))
        case "run_applescript":
            fields.append(.init(label: "Script", value: value("script") ?? "", isBlock: true))
        case "computer_action":
            let action = value("action") ?? "(none)"
            fields.append(.init(label: "Action", value: action))
            switch action.lowercased() {
            case "type": fields.append(.init(label: "Text to type", value: value("text") ?? "", isBlock: true))
            case "key": fields.append(.init(label: "Key", value: value("text") ?? ""))
            case "click": fields.append(.init(label: "Position", value: "x \(value("x") ?? "?"), y \(value("y") ?? "?")"))
            default: break
            }
        case "write_file", "speak_text", "generate_image", "capture_screen":
            title = request.toolName == "write_file" ? "Let the agent write this file?" : "Let the agent save a file here?"
            symbol = "doc.badge.ellipsis"
            high = true
            fields.append(.init(label: "File", value: request.resolvedPath ?? value("path") ?? "(temporary file)"))
            if request.toolName == "write_file", let content = value("content") {
                fields.append(
                    .init(
                        label: "Size",
                        value: ByteCountFormatter.string(fromByteCount: Int64(content.utf8.count), countStyle: .file)
                            + " · \(UnifiedDiff.lines(content).count) lines"))
            }
            if let prompt = value("prompt") ?? value("text") { fields.append(.init(label: "Content", value: prompt, isBlock: true)) }
            if let preview = request.preview { fields.append(.init(label: "Changes", value: preview, isBlock: true)) }
        case "read_file", "list_directory", "search_files", "view_image":
            title = "Let the agent read a private location?"
            symbol = "lock.doc"
            high = true
            fields.append(.init(label: "Path", value: request.resolvedPath ?? value("path") ?? ""))
            if let query = value("query") { fields.append(.init(label: "Search for", value: query)) }
            if let question = value("question") { fields.append(.init(label: "Question", value: question)) }
        default:
            if let primary = base.primary, let label = base.primaryLabel {
                fields.append(.init(label: label, value: primary, isBlock: label == "Command" || label == "Script"))
            }
            if let server = request.server { fields.append(.init(label: "MCP server", value: server)) }
        }

        let scope = request.scopeLabel ?? "every \(request.toolName) call"
        return ApprovalDetails(
            title: title, symbol: symbol, isHighRisk: high, fields: fields,
            sessionButtonTitle: "Allow \(scope) this run",
            sessionButtonHelp: "Approves \(scope) without asking again until this run ends. Anything else still asks."
        )
    }
}

// MARK: - Approval attention (AGENT-3)

/// App-wide view of approvals waiting for the user, so the sidebar can badge
/// the Agent item and a notification can reach someone in another app. The
/// sheet itself still lives with the run's own presenter.
@MainActor
@Observable
final class ApprovalAttention {
    static let shared = ApprovalAttention()

    private(set) var pending: [UUID: ApprovalCoordinator.Request] = [:]
    var pendingCount: Int { pending.count }

    /// Requests waiting on runs that belong to one sidebar section.
    func pendingCount(section: String) -> Int {
        pending.values.filter { $0.section == section }.count
    }

    /// Posts the "approval needed" notification. `StudioNotifier` stays
    /// silent while the app is active on that section (the sheet is already
    /// on screen) and never prompts from tests. Injectable for tests.
    @ObservationIgnored var notify: @MainActor (_ section: String, _ title: String, _ body: String) -> Void = { section, title, body in
        StudioNotifier.shared.finished(section: section, title: title, body: body)
    }

    func began(_ request: ApprovalCoordinator.Request) {
        pending[request.id] = request
        let (title, body) = Self.notice(for: request)
        notify(request.section, title, body)
    }

    func ended(_ id: UUID) {
        pending[id] = nil
    }

    nonisolated static func notice(for request: ApprovalCoordinator.Request) -> (title: String, body: String) {
        ("Agent needs your approval", "It wants to use \(request.toolName). Open ORB to approve or deny; the run waits until you do.")
    }
}

extension ApprovalPresenter {
    /// Requests waiting in this presenter (the visible one plus any queued).
    var pendingCount: Int { queue.current == nil ? 0 : queue.waiting + 1 }
}

/// A readable expanded view for a tool card, instead of one line of escaped
/// JSON. `ToolCallCard` (PlaygroundCommon) renders `body` as a code block in
/// `language` when this returns non-nil.
struct ToolCallReadablePreview: Equatable {
    let header: String
    let language: String
    let body: String

    static func make(toolName: String, argumentsJSON: String, result: String?) -> ToolCallReadablePreview? {
        guard let arguments = JSONValue.parse(argumentsJSON)?.objectValue else { return nil }
        switch toolName {
        case "write_file":
            guard let path = arguments["path"]?.stringValue else { return nil }
            let content = arguments["content"]?.stringValue ?? ""
            let lines = UnifiedDiff.lines(content).count
            let size = ByteCountFormatter.string(fromByteCount: Int64(content.utf8.count), countStyle: .file)
            // After the call ran, its result carries the diff; show that.
            if let result, result.hasPrefix("Modified "), let newline = result.firstIndex(of: "\n") {
                return .init(
                    header: String(result[..<newline]), language: "diff",
                    body: String(result[result.index(after: newline)...]))
            }
            let header =
                result.flatMap { $0.hasPrefix("Created ") || $0.hasPrefix("Rewrote ") || $0.hasPrefix("Overwrote ") ? $0 : nil }
                ?? "\(path) · \(lines) line\(lines == 1 ? "" : "s") · \(size)"
            let language = URL(fileURLWithPath: path).pathExtension.lowercased()
            let capped = content.count > 20_000 ? String(content.prefix(20_000)) + "\n… \(content.count - 20_000) more characters …" : content
            return .init(header: header, language: language.isEmpty ? "text" : language, body: capped)
        case "run_command":
            guard let command = arguments["command"]?.stringValue else { return nil }
            let directory = arguments["working_directory"]?.stringValue
            return .init(header: directory.map { "in \($0)" } ?? "in the workspace", language: "sh", body: command)
        case "run_applescript":
            guard let script = arguments["script"]?.stringValue else { return nil }
            return .init(header: "AppleScript", language: "applescript", body: script)
        default:
            return nil
        }
    }
}
