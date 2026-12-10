import Darwin
import Foundation
import Synchronization

/// Native functions owned and executed by ORB.
/// Full-access tools intentionally run with the current user's permissions.
package enum NativeAgentTools {
    package typealias ProcessSignalSender = @Sendable (pid_t, Int32) -> Int32

    package static func definitions(fullComputerAccess: Bool) -> [AgentToolDefinition] {
        var tools = [
            definition(
                name: "fetch_url",
                description: "Fetch the text content of an HTTP or HTTPS URL.",
                properties: [
                    "url": .init(type: "string", description: "The absolute HTTP or HTTPS URL to fetch.")
                ],
                required: ["url"]
            )
        ]
        guard fullComputerAccess else { return tools }

        tools += [
            definition(
                name: "read_file",
                description: "Read a UTF-8 text file from the Mac. Paths may be absolute or relative to the workspace.",
                properties: [
                    "path": .init(type: "string", description: "File path."),
                    "offset": .init(type: "integer", description: "Optional one-based starting line."),
                    "limit": .init(type: "integer", description: "Optional maximum number of lines, up to 2000."),
                ],
                required: ["path"]
            ),
            definition(
                name: "list_directory",
                description: "List files and folders in a directory on the Mac.",
                properties: [
                    "path": .init(type: "string", description: "Directory path, absolute or relative to the workspace.")
                ],
                required: ["path"]
            ),
            definition(
                name: "search_files",
                description: "Recursively search text files for a case-insensitive query.",
                properties: [
                    "path": .init(type: "string", description: "Directory to search."),
                    "query": .init(type: "string", description: "Text to find."),
                ],
                required: ["path", "query"]
            ),
            definition(
                name: "write_file",
                description: "Create or completely overwrite a UTF-8 text file. Creates parent directories.",
                properties: [
                    "path": .init(type: "string", description: "Destination file path."),
                    "content": .init(type: "string", description: "Complete file contents."),
                ],
                required: ["path", "content"]
            ),
            definition(
                name: "run_command",
                description:
                    "Run a zsh command on the Mac and return stdout, stderr, and exit status. Use for builds, scripts, and system operations. Commands are stopped after timeout_seconds (default 120); never start servers or watchers that do not exit.",
                properties: [
                    "command": .init(type: "string", description: "Shell command to run."),
                    "working_directory": .init(type: "string", description: "Optional working directory; defaults to the selected workspace."),
                    "timeout_seconds": .init(
                        type: "integer", description: "Optional time limit in seconds (default 120, maximum 1800). Raise it only for long builds or test runs."),
                ],
                required: ["command"]
            ),
            definition(
                name: "run_applescript",
                description: "Run AppleScript for native macOS application automation. System Events actions require Accessibility permission.",
                properties: [
                    "script": .init(type: "string", description: "AppleScript source to execute.")
                ],
                required: ["script"]
            ),
            definition(
                name: "open_application",
                description: "Launch or activate a macOS application by name.",
                properties: [
                    "name": .init(type: "string", description: "Application name, such as Safari or Notes.")
                ],
                required: ["name"]
            ),
            definition(
                name: "open_url",
                description: "Open a URL using its default macOS application.",
                properties: [
                    "url": .init(type: "string", description: "URL to open.")
                ],
                required: ["url"]
            ),
            definition(
                name: "capture_screen",
                description: "Capture the current macOS screen to a PNG file and return its path. Use before coordinate-based computer actions.",
                properties: [
                    "path": .init(type: "string", description: "Optional destination PNG path.")
                ]
            ),
            definition(
                name: "computer_action",
                description:
                    "Control the Mac with a trusted mouse click, text entry, or keyboard key. Capture the screen before coordinate clicks. Requires macOS Accessibility permission.",
                properties: [
                    "action": .init(type: "string", description: "One of: click, type, key."),
                    "x": .init(type: "number", description: "Screen x coordinate for click."),
                    "y": .init(type: "number", description: "Screen y coordinate for click."),
                    "text": .init(
                        type: "string", description: "Text for the type action, or key name for key: return, tab, escape, space, delete, left, right, up, down."
                    ),
                ],
                required: ["action"]
            ),
            definition(
                name: "view_image",
                description:
                    "Look at an image file (PNG, JPEG, GIF, WebP) and describe what you see. Use this on screenshots from capture_screen so you can ground coordinates and verify UI state.",
                properties: [
                    "path": .init(type: "string", description: "Image file path, absolute or relative to the workspace."),
                    "question": .init(type: "string", description: "Optional question to answer about the image, e.g. where is the login button."),
                ],
                required: ["path"]
            ),
            definition(
                name: "remember",
                description: "Store a durable fact for future sessions (preferences, project paths, conventions, lessons). Keep it short and factual.",
                properties: [
                    "content": .init(type: "string", description: "The fact to remember, as a complete sentence.")
                ],
                required: ["content"]
            ),
            definition(
                name: "recall",
                description: "Search stored memories for a topic before acting, so you reuse what past sessions learned.",
                properties: [
                    "query": .init(type: "string", description: "Topic to search for, e.g. build commands or user preferences.")
                ],
                required: ["query"]
            ),
            definition(
                name: "plan_tasks",
                description:
                    "Keep an explicit task list for multi-step work: create it at the start, check items off as you finish, so nothing is silently dropped.",
                properties: [
                    "tasks": .init(type: "string", description: "JSON array of {title, status} where status is pending, in_progress, or completed.")
                ],
                required: ["tasks"]
            ),
            definition(
                name: "web_search",
                description: "Search the web for current information (docs, prices, news). Prefer this over guessing about anything that changes.",
                properties: [
                    "query": .init(type: "string", description: "Search query."),
                    "count": .init(type: "string", description: "Optional max results (1-10, default 5)."),
                ],
                required: ["query"]
            ),
            definition(
                name: "speak_text",
                description:
                    "Synthesize speech from text with an OpenRouter TTS model and save the audio to a file. Ask the user which voice they want, or omit for the default.",
                properties: [
                    "text": .init(type: "string", description: "Text to speak (a sentence or two works best)."),
                    "path": .init(type: "string", description: "Destination audio path, e.g. ~/speech.mp3."),
                    "model": .init(type: "string", description: "Optional TTS model id. Defaults to a cheap OpenRouter TTS model."),
                    "voice": .init(type: "string", description: "Optional voice id for models that support voices."),
                ],
                required: ["text", "path"]
            ),
            definition(
                name: "generate_image",
                description:
                    "Generate an image from a text prompt with an OpenRouter image model and save it to a file. Uses the user's API key and spends credits.",
                properties: [
                    "prompt": .init(type: "string", description: "Text description of the desired image."),
                    "path": .init(type: "string", description: "Destination image path, e.g. ~/Pictures/orb-dragon.png."),
                    "model": .init(type: "string", description: "Optional image model id. Defaults to a cheap OpenRouter image model."),
                ],
                required: ["prompt", "path"]
            ),
        ]
        return tools
    }

    package static func execute(
        name: String,
        argumentsJSON: String,
        workspace: String,
        fullComputerAccess: Bool,
        constrainPathsToWorkspace: Bool = false
    ) async throws -> NativeAgentToolResult {
        if name != "fetch_url", !fullComputerAccess {
            return .init(content: "Computer Access is off. Enable it before using \(name).", isError: true)
        }

        guard let data = argumentsJSON.data(using: .utf8),
            let arguments = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return .init(content: "Invalid JSON arguments for \(name).", isError: true)
        }

        do {
            switch name {
            case "fetch_url":
                return try await fetchURL(arguments)
            case "read_file":
                return try readFile(arguments, workspace: workspace, constrained: constrainPathsToWorkspace)
            case "list_directory":
                return try listDirectory(arguments, workspace: workspace, constrained: constrainPathsToWorkspace)
            case "search_files":
                return try searchFiles(arguments, workspace: workspace, constrained: constrainPathsToWorkspace)
            case "write_file":
                return try writeFile(arguments, workspace: workspace, constrained: constrainPathsToWorkspace)
            case "run_command":
                return try await runCommand(arguments, workspace: workspace)
            case "run_applescript":
                return try await runAppleScript(arguments)
            case "open_application":
                return try await openApplication(arguments)
            case "open_url":
                return try await openURL(arguments)
            case "capture_screen":
                return try await captureScreen(arguments, workspace: workspace)
            case "computer_action":
                return try await computerAction(arguments)
            case "view_image":
                return try await describeImage(arguments, workspace: workspace)
            case "remember":
                return remember(arguments)
            case "recall":
                return recall(arguments)
            case "plan_tasks":
                return planTasks(arguments)
            case "web_search":
                return try await agentWebSearch(arguments)
            case "speak_text":
                return try await speakText(arguments, workspace: workspace)
            case "generate_image":
                return try await agentGenerateImage(arguments, workspace: workspace)
            default:
                return .init(content: "Unknown native function: \(name)", isError: true)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .init(content: "\(name) failed: \(error.localizedDescription)", isError: true)
        }
    }

    private static func definition(
        name: String,
        description: String,
        properties: [String: AgentToolProperty],
        required: [String] = []
    ) -> AgentToolDefinition {
        AgentToolDefinition(
            function: .init(
                name: name,
                description: description,
                parameters: .native(AgentToolParameters(properties: properties, required: required))
            ))
    }

    private static func resolvedPath(_ rawPath: String, workspace: String) -> URL {
        let expanded = NSString(string: rawPath).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return URL(fileURLWithPath: workspace, isDirectory: true)
            .appendingPathComponent(expanded)
            .standardizedFileURL
    }

    /// Lines as `sed -n`, compilers and editors number them: only a line feed
    /// ends a line, the carriage return of a CRLF pair is dropped, and a final
    /// newline does not start another line. Splitting on `CharacterSet.newlines`
    /// broke at CR and LF separately (doubling CRLF line numbers) and at form
    /// feeds. The split runs on UTF-8 because "\r\n" is one `Character`.
    static func numberedLines(_ text: String) -> [Substring] {
        var lines = text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map { Substring($0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0) }
    }

    private static func readFile(
        _ arguments: [String: Any],
        workspace: String,
        constrained: Bool = false
    ) throws -> NativeAgentToolResult {
        guard let rawPath = arguments["path"] as? String else {
            throw ToolError.missing("path")
        }
        let url =
            constrained
            ? try WorkspacePathGuard.containedURL(forRawPath: rawPath, workspace: workspace)
            : resolvedPath(rawPath, workspace: workspace)
        // Decide from what the path really is (symlinks followed) before
        // opening it: a device or pipe reports size 0 and must never be read,
        // and a missing path falls through to the read's own error.
        let target = url.resolvingSymlinksInPath()
        if let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]) {
            guard values.isRegularFile == true else {
                return .init(
                    content: values.isDirectory == true
                        ? "\(url.path) is a directory; read_file only reads files. Use list_directory to see what it contains."
                        : "\(url.path) is not a regular file (for example a device, pipe or socket); read_file only reads regular files.",
                    isError: true
                )
            }
            // Never load a huge file wholesale: whatever is read becomes a tool
            // result replayed in every later prompt of the conversation.
            let fileSize = values.fileSize ?? 0
            guard fileSize <= 2_000_000 else {
                return .init(
                    content: "File is \(fileSize) bytes; read_file only loads files up to 2 MB. "
                        + "Use run_command with sed -n 'START,ENDp' to read a window of it.",
                    isError: true
                )
            }
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = numberedLines(text)
        let oneBasedOffset = arguments["offset"] as? Int ?? 1
        guard oneBasedOffset >= 1 else {
            throw ToolError.message("offset must be a positive one-based line number.")
        }
        let offset = oneBasedOffset - 1
        let limit = min(max(arguments["limit"] as? Int ?? 400, 1), 2000)
        guard offset < lines.count else {
            return .init(content: "File has \(lines.count) lines; offset is past the end.", isError: false)
        }
        let end = offset + min(limit, lines.count - offset)
        let numbered = lines[offset..<end].enumerated().map {
            "\(offset + $0.offset + 1)|\($0.element)"
        }.joined(separator: "\n")
        return .init(
            content: "path: \(url.path)\nlines: \(lines.count)\n\(numbered)",
            isError: false
        )
    }

    private static func listDirectory(
        _ arguments: [String: Any],
        workspace: String,
        constrained: Bool = false
    ) throws -> NativeAgentToolResult {
        guard let rawPath = arguments["path"] as? String else {
            throw ToolError.missing("path")
        }
        let url =
            constrained
            ? try WorkspacePathGuard.containedURL(forRawPath: rawPath, workspace: workspace)
            : resolvedPath(rawPath, workspace: workspace)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]
        let entries = try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        let shown = entries.prefix(listDirectoryLimit)
        var output = try shown.map { entry -> String in
            let values = try entry.resourceValues(forKeys: keys)
            return values.isDirectory == true
                ? "[dir]  \(entry.lastPathComponent)/"
                : "[file] \(entry.lastPathComponent)  \(values.fileSize ?? 0) bytes"
        }.joined(separator: "\n")
        if entries.isEmpty { output = "(empty folder; hidden files are not listed)" }
        if entries.count > shown.count {
            // Never let a cut-off listing read as complete.
            output +=
                "\n… and \(entries.count - shown.count) more entries (showing the first \(shown.count) of \(entries.count), sorted by name). "
                + "Use search_files, or run_command with ls or find, to see the rest."
        }
        return .init(content: "path: \(url.path)\n\(output)", isError: false)
    }

    static func searchFiles(
        _ arguments: [String: Any],
        workspace: String,
        constrained: Bool = false,
        sensitiveHome: URL? = nil
    ) throws -> NativeAgentToolResult {
        guard let rawPath = arguments["path"] as? String else { throw ToolError.missing("path") }
        guard let query = arguments["query"] as? String, !query.isEmpty else { throw ToolError.missing("query") }
        let root =
            constrained
            ? try WorkspacePathGuard.containedURL(forRawPath: rawPath, workspace: workspace)
            : resolvedPath(rawPath, workspace: workspace)
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else {
            throw ToolError.message("Could not enumerate \(root.path)")
        }
        let workspaceURL = resolvedPath(workspace, workspace: workspace)
        let resolvedWorkspace = SensitivePaths.resolve(workspace, workspace: workspace)
        var matches: [String] = []
        var visited = 0
        var unreadable = 0
        var skippedTooLarge = 0
        var skippedSensitive = 0
        var skippedUncontained = 0
        var hitVisitLimit = false
        var hitMatchLimit = false
        for case let file as URL in enumerator {
            // Stop must end a large search at once, not after the whole walk.
            try Task.checkCancellation()
            visited += 1
            if visited > 5_000 { hitVisitLimit = true; break }
            if matches.count >= 100 { hitMatchLimit = true; break }
            // Enumeration may yield symlinked files or descendants. Recheck
            // every entry before stat/read; this is best effort, not a sandbox
            // against concurrent replacement of filesystem components.
            if constrained {
                do {
                    _ = try WorkspacePathGuard.containedURL(forRawPath: file.path, workspace: workspace)
                } catch {
                    skippedUncontained += 1
                    enumerator.skipDescendants()
                    continue
                }
            }
            let resolved = SensitivePaths.resolve(file.path, workspace: workspace)
            // Recursive search cannot request approval per descendant, so skip
            // sensitive names and symlink targets in every access mode.
            if SensitivePaths.isSensitiveSearchEntry(file, workspace: workspaceURL, home: sensitiveHome)
                || SensitivePaths.isSensitiveSearchEntry(resolved, workspace: resolvedWorkspace, home: sensitiveHome)
            {
                skippedSensitive += 1
                enumerator.skipDescendants()
                continue
            }
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            if (values?.fileSize ?? 0) > 2_000_000 { skippedTooLarge += 1; continue }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                unreadable += 1
                continue
            }
            // Most files do not match: test the whole text once (with the same
            // comparison the lines use) and split into lines only on a hit.
            guard text.localizedCaseInsensitiveContains(query) else { continue }
            for (index, line) in numberedLines(text).enumerated() where line.localizedCaseInsensitiveContains(query) {
                matches.append("\(file.path):\(index + 1): \(line.prefix(300))")
                if matches.count >= 100 { hitMatchLimit = true; break }
            }
        }
        var notes: [String] = []
        if unreadable > 0 { notes.append("\(unreadable) file(s) could not be read as UTF-8 text") }
        if skippedTooLarge > 0 { notes.append("\(skippedTooLarge) file(s) skipped for exceeding the 2 MB size limit") }
        if skippedSensitive > 0 { notes.append("\(skippedSensitive) sensitive entry/entries skipped, including any descendants") }
        if skippedUncontained > 0 { notes.append("\(skippedUncontained) entry/entries skipped because workspace containment could not be established") }
        if hitVisitLimit { notes.append("stopped after scanning 5,000 files") }
        if hitMatchLimit { notes.append("stopped at 100 matches — refine the query or path to see more") }
        var content = matches.isEmpty ? "No matches found." : matches.joined(separator: "\n")
        if !notes.isEmpty {
            content += "\n\n[Search notes] " + notes.joined(separator: "; ") + "."
        }
        return .init(content: content, isError: false)
    }

    private static func writeFile(
        _ arguments: [String: Any],
        workspace: String,
        constrained: Bool = false
    ) throws -> NativeAgentToolResult {
        guard let rawPath = arguments["path"] as? String else { throw ToolError.missing("path") }
        guard let content = arguments["content"] as? String else { throw ToolError.missing("content") }
        let url =
            constrained
            ? try WorkspacePathGuard.containedURL(forRawPath: rawPath, workspace: workspace)
            : resolvedPath(rawPath, workspace: workspace)
        // Compare with what is there before replacing it, so the card (and
        // the model) can see created vs modified and the actual line changes.
        let report = WriteFileReport.make(writing: content, to: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return .init(content: report, isError: false)
    }

    private static func runCommand(
        _ arguments: [String: Any],
        workspace: String
    ) async throws -> NativeAgentToolResult {
        guard let command = arguments["command"] as? String, !command.isEmpty else {
            throw ToolError.missing("command")
        }
        let workingDirectory: String
        if let raw = arguments["working_directory"] as? String {
            workingDirectory = resolvedPath(raw, workspace: workspace).path
        } else {
            workingDirectory = workspace
        }
        let timeout = commandTimeout(arguments["timeout_seconds"])
        let result = try await runProcess(
            executable: "/bin/zsh",
            arguments: ["-lc", command],
            workingDirectory: workingDirectory,
            timeout: .seconds(timeout),
            onOutput: ToolOutputRelay.current
        )
        // The pipe collectors already cap output once, at 60 KB per stream,
        // with a correct omitted-size notice. Capping again here used to chop
        // that notice off and report a 10 MB stream as "57 bytes omitted".
        if result.timedOut {
            return .init(
                content: "Timed out: the command was still running after \(timeout) s, so ORB stopped it and every process it started. "
                    + "Output so far is below. Re-run with a larger timeout_seconds (up to \(maximumCommandTimeout)) if it needs longer, "
                    + "or run long-lived servers in the background yourself.\nstdout:\n\(result.stdout)\nstderr:\n\(result.stderr)",
                isError: true
            )
        }
        return .init(
            content: "exit_code: \(result.exitCode)\nstdout:\n\(result.stdout)\nstderr:\n\(result.stderr)",
            isError: result.exitCode != 0
        )
    }

    /// Default time limit for `run_command`, in seconds.
    static let defaultCommandTimeout = 120
    /// The most a model may ask for, in seconds.
    static let maximumCommandTimeout = 1800

    /// The model's `timeout_seconds`, clamped to 1…max; default when absent
    /// or unusable.
    static func commandTimeout(_ raw: Any?) -> Int {
        let requested: Int?
        switch raw {
        case let value as Int: requested = value
        case let value as Double where value.isFinite: requested = Int(value.rounded(.up))
        case let value as String: requested = Int(value.trimmingCharacters(in: .whitespaces))
        default: requested = nil
        }
        guard let requested, requested > 0 else { return defaultCommandTimeout }
        return min(requested, maximumCommandTimeout)
    }

    private static func runAppleScript(_ arguments: [String: Any]) async throws -> NativeAgentToolResult {
        guard let script = arguments["script"] as? String, !script.isEmpty else {
            throw ToolError.missing("script")
        }
        let result = try await runProcess(executable: "/usr/bin/osascript", arguments: ["-e", script])
        return .init(content: result.stdout.isEmpty ? result.stderr : result.stdout, isError: result.exitCode != 0)
    }

    private static func openApplication(_ arguments: [String: Any]) async throws -> NativeAgentToolResult {
        guard let name = arguments["name"] as? String, !name.isEmpty else { throw ToolError.missing("name") }
        let result = try await runProcess(executable: "/usr/bin/open", arguments: ["-a", name])
        return .init(content: result.exitCode == 0 ? "Opened \(name)." : result.stderr, isError: result.exitCode != 0)
    }

    private static func openURL(_ arguments: [String: Any]) async throws -> NativeAgentToolResult {
        guard let value = arguments["url"] as? String, URL(string: value) != nil else { throw ToolError.missing("url") }
        let result = try await runProcess(executable: "/usr/bin/open", arguments: [value])
        return .init(content: result.exitCode == 0 ? "Opened \(value)." : result.stderr, isError: result.exitCode != 0)
    }

    private static func captureScreen(
        _ arguments: [String: Any],
        workspace: String
    ) async throws -> NativeAgentToolResult {
        let defaultPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ORB-\(UUID().uuidString).png").path
        let rawPath = arguments["path"] as? String ?? defaultPath
        let path = resolvedPath(rawPath, workspace: workspace).path
        let result = try await runProcess(executable: "/usr/sbin/screencapture", arguments: ["-x", path])
        return .init(content: result.exitCode == 0 ? "Screenshot saved to \(path)" : result.stderr, isError: result.exitCode != 0)
    }

    private static func computerAction(_ arguments: [String: Any]) async throws -> NativeAgentToolResult {
        guard let action = arguments["action"] as? String else { throw ToolError.missing("action") }
        let script: String
        switch action.lowercased() {
        case "click":
            guard let x = number(arguments["x"]), let y = number(arguments["y"]),
                // `Int(exactly:)`: a model-supplied 1e20 (or NaN) must fail
                // the call, not trap the app.
                let px = Int(exactly: x.rounded()), let py = Int(exactly: y.rounded())
            else {
                throw ToolError.message("click requires numeric x and y coordinates")
            }
            script = "tell application \"System Events\" to click at {\(px), \(py)}"
        case "type":
            guard let text = arguments["text"] as? String else { throw ToolError.missing("text") }
            script = "tell application \"System Events\" to keystroke \"\(appleScriptEscaped(text))\""
        case "key":
            guard let key = (arguments["text"] as? String)?.lowercased() else { throw ToolError.missing("text") }
            let keyCodes = [
                "return": 36, "enter": 36, "tab": 48, "space": 49,
                "delete": 51, "escape": 53, "left": 123, "right": 124,
                "down": 125, "up": 126,
            ]
            guard let code = keyCodes[key] else {
                throw ToolError.message("Unsupported key. Use return, tab, escape, space, delete, left, right, up, or down.")
            }
            script = "tell application \"System Events\" to key code \(code)"
        default:
            throw ToolError.message("Unsupported computer action: \(action)")
        }
        let result = try await runProcess(executable: "/usr/bin/osascript", arguments: ["-e", script])
        return .init(
            content: result.exitCode == 0 ? "Completed computer action: \(action)" : result.stderr,
            isError: result.exitCode != 0
        )
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }

    private static func appleScriptEscaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Most entries `list_directory` returns.
    static let listDirectoryLimit = 500
    /// Most body bytes `fetch_url` keeps for the model.
    static let fetchByteCap = 120_000

    private static func fetchURL(_ arguments: [String: Any], session: URLSession = .shared) async throws -> NativeAgentToolResult {
        guard let value = arguments["url"] as? String,
            let url = URL(string: value),
            ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        else {
            throw ToolError.message("A valid HTTP or HTTPS url is required.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = NetworkTimeouts.fetch
        request.setValue("ORB/1.0", forHTTPHeaderField: "User-Agent")
        // Stream the body and stop at the cap: a multi-GB download must never
        // be buffered in memory just to keep the first 120 KB.
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let expected = response.expectedContentLength
        let mime = (http?.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType ?? "").lowercased()
        func sizeText(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

        if FetchBody.isBinaryMIME(mime) {
            let size = expected > 0 ? sizeText(expected) : "unknown size"
            return .init(
                content: "HTTP \(status)\n<binary response: \(mime), \(size); not downloaded>",
                isError: !(200..<400).contains(status))
        }

        var data = Data()
        data.reserveCapacity(min(fetchByteCap + 1, 256 * 1024))
        var hasMore = false
        for try await byte in bytes {
            if data.count >= fetchByteCap { hasMore = true; break }
            data.append(byte)
        }
        // Text vs. binary is decided from the bytes read; a multibyte
        // character split by the cap does not make a valid page look binary.
        guard FetchBody.looksLikeText(data, truncated: hasMore) else {
            let size = expected > 0 ? sizeText(expected) : (hasMore ? "more than \(sizeText(Int64(data.count)))" : sizeText(Int64(data.count)))
            return .init(content: "HTTP \(status)\n<binary response: \(size)>", isError: !(200..<400).contains(status))
        }
        var body = String(decoding: data, as: UTF8.self)
        if hasMore {
            let omitted =
                expected > Int64(data.count)
                ? "\(expected - Int64(data.count)) bytes omitted"
                : "the rest was not downloaded"
            body += "\n… [response truncated after \(data.count) bytes: \(omitted)] …"
        }
        return .init(content: "HTTP \(status)\n\(body)", isError: !(200..<400).contains(status))
    }

    /// Test seam: `fetch_url` against an injected session.
    static func fetchURLForTesting(_ url: String, session: URLSession) async throws -> NativeAgentToolResult {
        try await fetchURL(["url": url], session: session)
    }

    private struct ProcessResult: Sendable {
        let stdout: String
        let stderr: String
        let exitCode: Int32
        var timedOut = false
    }

    /// Every child process group ORB's agent tools started and has not yet
    /// reaped, so quitting ORB can stop them instead of orphaning a build or
    /// a server it launched.
    private final class LiveProcessRegistry: Sendable {
        private let groups = Mutex<Set<pid_t>>([])

        func insert(_ pid: pid_t) { _ = groups.withLock { $0.insert(pid) } }
        func remove(_ pid: pid_t) { _ = groups.withLock { $0.remove(pid) } }
        var snapshot: Set<pid_t> { groups.withLock { $0 } }
    }

    private static let liveProcesses = LiveProcessRegistry()

    /// Process groups started by agent tools that are still running.
    static var runningProcessGroupCount: Int { liveProcesses.snapshot.count }

    /// Stops every process group the agent tools started: SIGTERM, a short
    /// grace period, then SIGKILL for anything left. Synchronous, so the app
    /// delegate can call it from `applicationWillTerminate`.
    package static func terminateAllRunningProcesses(
        grace: TimeInterval = 0.3,
        sendSignal: ProcessSignalSender = { Darwin.kill($0, $1) }
    ) {
        let groups = liveProcesses.snapshot
        guard !groups.isEmpty else { return }
        for pid in groups where pid > 0 { _ = sendSignal(-pid, SIGTERM) }
        if grace > 0 { Thread.sleep(forTimeInterval: grace) }
        for pid in liveProcesses.snapshot.intersection(groups) where pid > 0 { _ = sendSignal(-pid, SIGKILL) }
    }

    /// One lifecycle lock serializes group signalling with process
    /// observation (pitfall 17): the leader is observed with `waitid(WNOWAIT)`
    /// and only reaped once its pipes reach EOF or the group is killed.
    private final class ProcessBox: Sendable {
        private struct State {
            var pid: pid_t?
            var cancelled = false
            var didTimeOut = false
            var forceKillDeadline: ContinuousClock.Instant?
        }
        private let state = Mutex(State())
        private let sendSignal: ProcessSignalSender
        /// Wakes `waitForExit` when something it watches may have changed:
        /// the leader exited, a pipe reached EOF, or the command was
        /// cancelled or timed out. A surplus signal only costs one more pass.
        private let wake = DispatchSemaphore(value: 0)
        /// Upper bound on one wait without an event, in case an exit event
        /// arrives before `waitid` can observe the exited leader.
        private static let backstop: TimeInterval = 1

        init(sendSignal: @escaping ProcessSignalSender = { Darwin.kill($0, $1) }) {
            self.sendSignal = sendSignal
        }

        /// A watched pipe reached EOF.
        func pipeClosed() {
            wake.signal()
        }

        /// The time limit passed: stop the group like a cancellation, but
        /// report partial output instead of throwing.
        func timeOut() {
            let running = state.withLock { state in
                let running = state.pid != nil && !state.cancelled
                if running { state.didTimeOut = true }
                return running
            }
            if running { terminate() }
        }

        var timedOut: Bool {
            state.withLock { $0.didTimeOut }
        }

        func store(_ pid: pid_t) {
            state.withLock { state in
                state.pid = pid
                if state.cancelled {
                    signalProcessGroup(pid, signal: SIGTERM)
                    state.forceKillDeadline = ContinuousClock.now.advanced(by: .milliseconds(500))
                }
            }
        }

        func terminate() {
            state.withLock { state in
                state.cancelled = true
                if let pid = state.pid {
                    signalProcessGroup(pid, signal: SIGTERM)
                    if state.forceKillDeadline == nil {
                        state.forceKillDeadline = ContinuousClock.now.advanced(by: .milliseconds(500))
                    }
                }
            }
            wake.signal()
        }

        private func signalProcessGroup(_ pid: pid_t, signal: Int32) {
            guard pid > 0 else { return }
            _ = sendSignal(-pid, signal)
        }

        private enum WaitStep {
            case wait(TimeInterval)
            case exited(Int32)
            case failed(POSIXErrorCode)
        }

        /// Reaps the leader. Called with the lifecycle lock held.
        private static func reap(_ expectedPID: pid_t, _ state: inout State) -> WaitStep {
            var status: Int32 = 0
            let result = Darwin.waitpid(expectedPID, &status, 0)
            if result == expectedPID {
                state.pid = nil
                let signal = status & 0x7f
                return .exited(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
            }
            let code = errno
            state.pid = nil
            return .failed(POSIXErrorCode(rawValue: code) ?? .EIO)
        }

        func waitForExit(
            _ expectedPID: pid_t,
            pipesClosed: @Sendable () -> Bool
        ) throws -> Int32 {
            // A kqueue process source reports the leader's exit without
            // reaping it, so the zombie still reserves the PID and group.
            // Registered before the first check: an exit before this point is
            // seen by that check, a later one fires the source.
            let exitSource = DispatchSource.makeProcessSource(
                identifier: expectedPID, eventMask: .exit, queue: .global(qos: .utility)
            )
            exitSource.setEventHandler { [wake] in wake.signal() }
            exitSource.resume()
            defer { exitSource.cancel() }
            while true {
                // Each pass inspects and signals under the lock; waiting
                // happens outside it so terminate() is never blocked.
                let step: WaitStep = state.withLock { state in
                    guard state.pid == expectedPID else { return .failed(.ECHILD) }

                    if let deadline = state.forceKillDeadline {
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        if remaining > .zero {
                            let parts = remaining.components
                            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                            return .wait(seconds)
                        }
                        signalProcessGroup(expectedPID, signal: SIGKILL)
                        state.forceKillDeadline = nil
                    }

                    if state.cancelled {
                        return Self.reap(expectedPID, &state)
                    }

                    var info = siginfo_t()
                    let observed = Darwin.waitid(
                        P_PID,
                        id_t(expectedPID),
                        &info,
                        WEXITED | WNOHANG | WNOWAIT
                    )
                    if observed == -1, errno != EINTR {
                        let code = errno
                        state.pid = nil
                        return .failed(POSIXErrorCode(rawValue: code) ?? .EIO)
                    }
                    guard info.si_pid == expectedPID, pipesClosed() else {
                        return .wait(Self.backstop)
                    }
                    return Self.reap(expectedPID, &state)
                }
                switch step {
                case .wait(let seconds):
                    _ = wake.wait(timeout: .now() + seconds)
                case .exited(let code):
                    return code
                case .failed(let code):
                    throw POSIXError(code)
                }
            }
        }

        var isCancelled: Bool {
            state.withLock { $0.cancelled }
        }
    }

    private final class BoundedPipeCollector: Sendable {
        private struct State {
            var data = Data()
            var omitted = 0
            var eof = false
        }
        private let state = Mutex(State())
        private let limit: Int

        init(limit: Int = 60_000) { self.limit = limit }

        /// Returns true only for the chunk that first reports EOF.
        @discardableResult
        func append(_ chunk: Data) -> Bool {
            state.withLock { state in
                guard !chunk.isEmpty else {
                    defer { state.eof = true }
                    return !state.eof
                }
                let remaining = max(0, limit - state.data.count)
                state.data.append(chunk.prefix(remaining))
                state.omitted += max(0, chunk.count - remaining)
                return false
            }
        }

        var reachedEOF: Bool {
            state.withLock { $0.eof }
        }

        var output: String {
            state.withLock { state in
                let value = String(decoding: state.data, as: UTF8.self)
                return state.omitted == 0 ? value : value + "\n… output truncated (\(state.omitted) bytes omitted) …"
            }
        }
    }

    private static func spawn(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        outputPipe: Pipe,
        errorPipe: Pipe
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0,
            posix_spawnattr_init(&attributes) == 0
        else {
            throw POSIXError(.ENOMEM)
        }
        defer {
            posix_spawn_file_actions_destroy(&fileActions)
            posix_spawnattr_destroy(&attributes)
        }

        let outputRead = outputPipe.fileHandleForReading.fileDescriptor
        let outputWrite = outputPipe.fileHandleForWriting.fileDescriptor
        let errorRead = errorPipe.fileHandleForReading.fileDescriptor
        let errorWrite = errorPipe.fileHandleForWriting.fileDescriptor
        posix_spawn_file_actions_addclose(&fileActions, outputRead)
        posix_spawn_file_actions_addclose(&fileActions, errorRead)
        posix_spawn_file_actions_adddup2(&fileActions, outputWrite, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errorWrite, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outputWrite)
        posix_spawn_file_actions_addclose(&fileActions, errorWrite)
        // stdin is /dev/null: a command must never share ORB's stdin.
        let nullFD = open("/dev/null", O_RDONLY)
        guard nullFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(nullFD) }
        posix_spawn_file_actions_adddup2(&fileActions, nullFD, STDIN_FILENO)
        if let workingDirectory {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)
        }

        // Close every inherited descriptor the child does not explicitly map:
        // without POSIX_SPAWN_CLOEXEC_DEFAULT a detached background child
        // keeps ORB's MCP stdin write ends open (servers linger after quit)
        // and concurrent commands can hold each other's pipe ends.
        //
        // Start from a clean signal state (decision 0002): otherwise the child
        // inherits the spawning libdispatch worker's mask, which blocks TERM,
        // HUP, ALRM, USR1/2 and more for the whole descendant tree (a script's
        // `kill $!` does nothing and the SIGTERM grace period never works),
        // plus any disposition ORB set to ignore, such as SIGPIPE.
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        sigdelset(&defaultSignals, SIGKILL)
        sigdelset(&defaultSignals, SIGSTOP)
        let flags = Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        )
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
            posix_spawnattr_setpgroup(&attributes, 0) == 0,
            posix_spawnattr_setsigmask(&attributes, &emptyMask) == 0,
            posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0
        else {
            throw POSIXError(.EINVAL)
        }

        let argumentStrings = [executable] + arguments
        var argv = argumentStrings.map { strdup($0) } + [nil]
        let environmentStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var envp = environmentStrings.map { strdup($0) } + [nil]
        defer {
            argv.compactMap { $0 }.forEach { free($0) }
            envp.compactMap { $0 }.forEach { free($0) }
        }

        var pid: pid_t = 0
        let status = argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(
                    &pid,
                    executable,
                    &fileActions,
                    &attributes,
                    argvBuffer.baseAddress!,
                    envBuffer.baseAddress!
                )
            }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        return pid
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        launchDelay: Duration = .zero,
        timeout: Duration? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil,
        sendSignal: @escaping ProcessSignalSender = { Darwin.kill($0, $1) }
    ) async throws -> ProcessResult {
        let box = ProcessBox(sendSignal: sendSignal)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        if launchDelay != .zero {
                            Thread.sleep(forTimeInterval: Double(launchDelay.components.seconds) + Double(launchDelay.components.attoseconds) / 1e18)
                        }
                        if box.isCancelled { throw CancellationError() }
                        let outputPipe = Pipe()
                        let errorPipe = Pipe()
                        let output = BoundedPipeCollector()
                        let errors = BoundedPipeCollector()
                        let progress = onOutput.map { OutputProgress(sink: $0) }
                        outputPipe.fileHandleForReading.readabilityHandler = {
                            let chunk = $0.availableData
                            let reachedEOF = output.append(chunk)
                            progress?.append(chunk)
                            if reachedEOF { box.pipeClosed() }
                        }
                        errorPipe.fileHandleForReading.readabilityHandler = {
                            let chunk = $0.availableData
                            let reachedEOF = errors.append(chunk)
                            progress?.append(chunk)
                            if reachedEOF { box.pipeClosed() }
                        }
                        defer {
                            outputPipe.fileHandleForReading.readabilityHandler = nil
                            errorPipe.fileHandleForReading.readabilityHandler = nil
                            try? outputPipe.fileHandleForReading.close()
                            try? errorPipe.fileHandleForReading.close()
                        }
                        let pid = try spawn(
                            executable: executable,
                            arguments: arguments,
                            workingDirectory: workingDirectory,
                            outputPipe: outputPipe,
                            errorPipe: errorPipe
                        )
                        try? outputPipe.fileHandleForWriting.close()
                        try? errorPipe.fileHandleForWriting.close()
                        liveProcesses.insert(pid)
                        defer { liveProcesses.remove(pid) }
                        box.store(pid)
                        if box.isCancelled { box.terminate() }
                        if let timeout {
                            let parts = timeout.components
                            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { box.timeOut() }
                        }
                        let exitCode = try box.waitForExit(pid) {
                            output.reachedEOF && errors.reachedEOF
                        }
                        if box.timedOut {
                            // Keep what was collected. Reading to EOF could
                            // block on a descendant that escaped the group.
                            outputPipe.fileHandleForReading.readabilityHandler = nil
                            errorPipe.fileHandleForReading.readabilityHandler = nil
                            continuation.resume(
                                returning: ProcessResult(
                                    stdout: output.output, stderr: errors.output, exitCode: exitCode, timedOut: true
                                ))
                            return
                        }
                        if box.isCancelled { throw CancellationError() }
                        outputPipe.fileHandleForReading.readabilityHandler = nil
                        errorPipe.fileHandleForReading.readabilityHandler = nil
                        output.append((try? outputPipe.fileHandleForReading.readToEnd()) ?? Data())
                        errors.append((try? errorPipe.fileHandleForReading.readToEnd()) ?? Data())
                        progress?.flush()
                        continuation.resume(
                            returning: ProcessResult(
                                stdout: output.output,
                                stderr: errors.output,
                                exitCode: exitCode
                            ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.terminate()
        }
    }

    static func runProcessForTesting(
        command: String,
        launchDelay: Duration = .zero,
        sendSignal: @escaping ProcessSignalSender = { Darwin.kill($0, $1) }
    ) async throws -> Int32 {
        try await runProcess(
            executable: "/bin/zsh",
            arguments: ["-lc", command],
            launchDelay: launchDelay,
            sendSignal: sendSignal
        ).exitCode
    }

    /// Test seam for the time limit and live output.
    static func runCommandForTesting(
        command: String,
        timeout: Duration,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, exitCode: Int32, timedOut: Bool) {
        let result = try await runProcess(
            executable: "/bin/zsh", arguments: ["-lc", command], timeout: timeout, onOutput: onOutput
        )
        return (result.stdout, result.exitCode, result.timedOut)
    }

    /// Throttles live command output to a rolling tail, at most a few
    /// updates per second, so a chatty build cannot flood the UI.
    private final class OutputProgress: Sendable {
        private struct State {
            var tail = Data()
            var lastSent = ContinuousClock.now.advanced(by: .seconds(-1))
            var dirty = false
        }
        private let state = Mutex(State())
        private let sink: @Sendable (String) -> Void
        static let tailBytes = 4_000
        static let interval: Duration = .milliseconds(250)

        init(sink: @escaping @Sendable (String) -> Void) { self.sink = sink }

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            let text: String? = state.withLock { state in
                state.tail.append(chunk)
                if state.tail.count > Self.tailBytes { state.tail = Data(state.tail.suffix(Self.tailBytes)) }
                state.dirty = true
                let due = ContinuousClock.now - state.lastSent >= Self.interval
                let text = due ? String(decoding: state.tail, as: UTF8.self) : nil
                if due { state.lastSent = .now; state.dirty = false }
                return text
            }
            if let text { sink(text) }
        }

        func flush() {
            let text: String? = state.withLock { state in
                let text = state.dirty ? String(decoding: state.tail, as: UTF8.self) : nil
                state.dirty = false
                return text
            }
            if let text { sink(text) }
        }
    }

    // MARK: - Hermes-parity tools (Phase D)

    /// Vision: describes an image for a blind model. Loads the file locally
    /// to validate it, then asks a vision-capable chat model to describe it.
    /// The model answers in text, so even a text-only agent can now "see"
    /// its own screenshots before acting on coordinates.
    static func describeImage(
        _ arguments: [String: Any],
        workspace: String,
        client: any OpenRouterClientProtocol = OpenRouterClient(),
        credential: @Sendable () -> String? = { KeychainManager.getAPIKey() },
        recordUsage: @Sendable (ChatUsage?) async -> Void = { usage in
            await MainActor.run {
                UsageLedger.shared.record(.agentVision, model: "google/gemini-2.5-flash-lite", usage: usage)
            }
        }
    ) async throws -> NativeAgentToolResult {
        guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else {
            throw ToolError.missing("path")
        }
        let url = resolvedPath(rawPath, workspace: workspace)
        let data: Data
        do {
            // Check kind and size from metadata first (symlinks followed), so
            // a video or a device is rejected without loading it into memory.
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw ToolError.message("\(url.lastPathComponent) is not a regular file, so it cannot be read as an image.")
            }
            guard (values.fileSize ?? 0) <= 12_000_000 else {
                throw ToolError.message("Image is larger than the 12 MB vision limit.")
            }
            data = try Data(contentsOf: url)
        } catch let error as ToolError {
            throw error
        } catch {
            throw ToolError.message("Could not read image at \(url.path): \(error.localizedDescription)")
        }
        guard data.count <= 12_000_000 else {
            throw ToolError.message("Image is larger than the 12 MB vision limit.")
        }
        let mime = mimeType(for: url, data: data)
        guard mime.hasPrefix("image/") else {
            throw ToolError.message("\(url.lastPathComponent) is not an image file.")
        }
        guard let apiKey = credential(), !apiKey.isEmpty else {
            throw ToolError.message("No OpenRouter API key configured. Add one in Settings → Accounts & Keys first.")
        }
        let question = (arguments["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptText =
            question?.isEmpty == false
            ? question! : "Describe this image in detail: layout, UI elements with approximate positions, text content, and anything unusual."
        // A cheap vision-capable default; the router falls back if unavailable.
        let visionModel = "google/gemini-2.5-flash-lite"
        var settings = GenerationSettings()
        settings.maxTokens = 1024
        let message = AgentAPIMessage.multimodal(
            text: promptText,
            parts: [.imageDataPart(data, mimeType: mime, detail: .high)]
        )
        let request = OpenRouterRequest(apiKey: apiKey, model: visionModel, messages: [message], settings: settings)
        var text = ""
        var visionUsage: ChatUsage?
        // No event for validation failures or cancellation before dispatch.
        try Task.checkCancellation()
        do {
            let stream = try await client.stream(request)
            for try await event in stream {
                try Task.checkCancellation()
                if case .usage(let value) = event { visionUsage = value }
                if case .apiError(let error) = event { throw ToolError.message(error.message) }
                if case .contentDelta(let choice, let delta) = event, choice == 0 {
                    text += delta
                }
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            await recordUsage(visionUsage)
            throw CancellationError()
        } catch {
            await recordUsage(visionUsage)
            throw ToolError.message("Vision request failed: \(error.localizedDescription)")
        }
        await recordUsage(visionUsage)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolError.message("The vision model returned no description.")
        }
        return .init(content: trimmed, isError: false)
    }

    private static func mimeType(for url: URL, data: Data) -> String {
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType?.preferredMIMEType {
            return type
        }
        // Magic-byte sniffing for extension-less screenshots.
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        let jpegMagic: [UInt8] = [0xFF, 0xD8, 0xFF]
        if data.prefix(4).elementsEqual(pngMagic) { return "image/png" }
        if data.prefix(3).elementsEqual(jpegMagic) { return "image/jpeg" }
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }

    // MARK: Agent memory (SQLite-backed, per-workspace)

    private static func remember(_ arguments: [String: Any]) -> NativeAgentToolResult {
        guard let content = (arguments["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !content.isEmpty
        else {
            return .init(content: "Missing required argument: content", isError: true)
        }
        do {
            try DatabaseManager.shared.saveMemory(content: String(content.prefix(2000)))
            return .init(content: "Remembered.", isError: false)
        } catch {
            return .init(content: "Could not save memory: \(error.localizedDescription)", isError: true)
        }
    }

    private static func recall(_ arguments: [String: Any]) -> NativeAgentToolResult {
        guard let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !query.isEmpty
        else {
            return .init(content: "Missing required argument: query", isError: true)
        }
        let hits = DatabaseManager.shared.searchMemories(query: query, limit: 8)
        guard !hits.isEmpty else {
            return .init(content: "No memories match \"\(query)\".", isError: false)
        }
        return .init(
            content: hits.map { "- \($0.content)" }.joined(separator: "\n"),
            isError: false
        )
    }

    // MARK: Task planning (in-memory, per-process)

    private static func planTasks(_ arguments: [String: Any]) -> NativeAgentToolResult {
        guard let raw = arguments["tasks"] as? String,
            let data = raw.data(using: .utf8),
            let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return .init(content: "tasks must be a JSON array of {title, status}.", isError: true)
        }
        var lines: [String] = []
        for item in items.prefix(50) {
            guard let title = item["title"] as? String, !title.isEmpty else { continue }
            let status = (item["status"] as? String ?? "pending").lowercased()
            let mark: String
            switch status {
            case "completed": mark = "[x]"
            case "in_progress": mark = "[>]"
            default: mark = "[ ]"
            }
            lines.append("\(mark) \(title)")
        }
        guard !lines.isEmpty else {
            return .init(content: "No valid tasks found. Each needs a title and a status.", isError: true)
        }
        AgentTaskBoard.shared.replace(with: items)
        return .init(content: "Task list updated:\n" + lines.joined(separator: "\n"), isError: false)
    }

    /// Web search via OpenRouter's `:online` models. No API keys beyond the
    /// user's OpenRouter key, no new dependencies: asks a cheap search model
    /// and returns its cited answer as the tool result.
    static func agentWebSearch(
        _ arguments: [String: Any],
        client: any OpenRouterClientProtocol = OpenRouterClient(),
        credential: @Sendable () -> String? = { KeychainManager.getAPIKey() },
        recordUsage: @Sendable (ChatUsage?) async -> Void = { usage in
            await MainActor.run {
                UsageLedger.shared.record(.agentWebSearch, model: "openai/gpt-4o-mini", usage: usage)
            }
        }
    ) async throws -> NativeAgentToolResult {
        guard let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !query.isEmpty
        else {
            throw ToolError.missing("query")
        }
        guard let apiKey = credential(), !apiKey.isEmpty else {
            throw ToolError.message("No OpenRouter API key configured. Add one in Settings → Accounts & Keys first.")
        }
        let count: Int = {
            guard let raw = arguments["count"] as? String, let n = Int(raw) else { return 5 }
            return min(max(n, 1), 10)
        }()
        var settings = GenerationSettings()
        settings.webSearch = true
        settings.webSearchMaxResults = count
        settings.maxTokens = 1500
        let request = OpenRouterRequest(
            apiKey: apiKey, model: "openai/gpt-4o-mini",
            messages: [.init(role: "user", content: "Search the web and answer with citations: \(query)")],
            settings: settings
        )
        var text = ""
        var usage: ChatUsage?
        try Task.checkCancellation()
        do {
            let stream = try await client.stream(request)
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case .contentDelta(let choice, let delta) where choice == 0: text += delta
                case .usage(let value): usage = value
                case .apiError(let error): throw ToolError.message(error.message)
                default: break
                }
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            await recordUsage(usage)
            throw CancellationError()
        } catch {
            await recordUsage(usage)
            throw ToolError.message("Web search failed: \(error.localizedDescription)")
        }
        await recordUsage(usage)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolError.message("Web search returned no answer.")
        }
        return .init(content: trimmed, isError: false)
    }

    /// Media services normally ledger their own response. If they fail before
    /// that record (or return without one), conservatively retain unknown spend
    /// for the invocation instead of treating an absent record as a free call.
    /// This adds no second charge when the service already recorded usage.
    static func accountedMediaHelper<T: Sendable>(
        recordUnknown: @Sendable () async -> Void,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let collector = AgentHelperUsageCollector.current ?? AgentHelperUsageCollector()
        let before = collector.snapshot.requestCount
        return try await AgentHelperUsageCollector.$current.withValue(collector) {
            do {
                let value = try await operation()
                if collector.snapshot.requestCount == before { await recordUnknown() }
                return value
            } catch {
                if collector.snapshot.requestCount == before { await recordUnknown() }
                throw error
            }
        }
    }

    /// TTS via `POST /audio/speech`, run synchronously on the MainActor
    /// service. Spends credits; the model default is cheap.
    private static func speakText(
        _ arguments: [String: Any],
        workspace: String
    ) async throws -> NativeAgentToolResult {
        guard let text = (arguments["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            throw ToolError.missing("text")
        }
        guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else {
            throw ToolError.missing("path")
        }
        let url = resolvedPath(rawPath, workspace: workspace)
        let modelArg =
            ((arguments["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).orbNilIfEmpty
            ?? "openai/gpt-4o-mini-tts"
        var request = SpeechRequest(
            model: modelArg,
            input: String(text.prefix(4000))
        )
        let voice = (arguments["voice"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        request.voice = voice?.isEmpty == false ? voice : nil
        let (data, contentType): (Data, String?)
        let capturedRequest = request
        let speechService = await MainActor.run { SpeechService() }
        do {
            (data, contentType) = try await accountedMediaHelper(recordUnknown: {
                await UsageLedger.shared.record(.speech, model: capturedRequest.model, cost: nil)
            }) {
                try await speechService.synthesize(capturedRequest)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolError.message("Speech synthesis failed: \(error.localizedDescription)")
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url)
        } catch {
            throw ToolError.message("Could not save audio to \(url.path): \(error.localizedDescription)")
        }
        return .init(
            content: "Saved \(data.count) bytes of audio (\(contentType ?? "audio")) to \(url.path).",
            isError: false
        )
    }

    /// Image generation via `POST /images`, saved straight to disk.
    /// Spends credits; defaults to a cheap image model.
    private static func agentGenerateImage(
        _ arguments: [String: Any],
        workspace: String
    ) async throws -> NativeAgentToolResult {
        guard let prompt = (arguments["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !prompt.isEmpty
        else {
            throw ToolError.missing("prompt")
        }
        guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else {
            throw ToolError.missing("path")
        }
        let url = resolvedPath(rawPath, workspace: workspace)
        let imageModelArg =
            ((arguments["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).orbNilIfEmpty
            ?? "google/gemini-2.0-flash-preview-image-generation"
        var request = ImageGenRequest(
            model: imageModelArg,
            prompt: prompt
        )
        request.outputFormat = "png"
        let attachments: [ChatImageAttachment]
        let capturedImageRequest = request
        let imageService = await MainActor.run { ImageGenService() }
        do {
            attachments = try await accountedMediaHelper(recordUnknown: {
                await UsageLedger.shared.record(.images, model: capturedImageRequest.model, cost: nil)
            }) {
                try await imageService.generate(capturedImageRequest)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolError.message("Image generation failed: \(error.localizedDescription)")
        }
        guard let first = attachments.first, let data = first.inlineData else {
            throw ToolError.message("Image generation returned no image data.")
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url)
        } catch {
            throw ToolError.message("Could not save image to \(url.path): \(error.localizedDescription)")
        }
        return .init(content: "Saved image to \(url.path).", isError: false)
    }

    private enum ToolError: LocalizedError {
        case missing(String)
        case message(String)
        var errorDescription: String? {
            switch self {
            case .missing(let name): return "Missing required argument: \(name)"
            case .message(let message): return message
            }
        }
    }
}
