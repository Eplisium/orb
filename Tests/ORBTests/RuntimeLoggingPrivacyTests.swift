import Foundation
import Testing
@testable import ORB

/// Lints every unified-logging call in Sources/ORB so a secret, prompt, tool
/// payload, or error description can never reach the system log, and so
/// user-derived values never go out `.public`.
@Suite("Runtime logging privacy")
struct RuntimeLoggingPrivacyTests {
    private var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ORB")
    }

    /// A Logger call: `ORBLog.<category>.<level>(` or `logger.<level>(`.
    static let logCall = try! NSRegularExpression(
        pattern: #"\b(ORBLog\.[a-z]+|[A-Za-z_]*[Ll]ogger)\.(trace|debug|info|notice|log|warning|error|fault|critical)\("#
    )

    /// Never logged at any privacy level: credentials and anything that can
    /// carry prompt, message, tool, file, or MCP environment content.
    static let forbiddenAnywhere = [
        "apikey", "api_key", "authorization", "bearer", "secret", "password", "verifier",
        "localizeddescription", "prompt", "content", "arguments", "reasoning", "environment",
        "env", "body", "header", "payload", "result.content", "stderr", "messages",
    ]

    /// Fine as `.private`, never `.public`: user-derived identifiers.
    /// A line may opt out of this list only with a trailing
    /// `// privacy-reviewed: <reason>` comment (e.g. native tool names, which
    /// are code identifiers); `forbiddenAnywhere` has no opt-out.
    static let forbiddenPublic = ["path", "url", "reference", "name", "title", "description"]
    static let reviewedMarker = "// privacy-reviewed:"

    struct Interpolation: Equatable {
        let expression: String
        let privacy: String?
    }

    /// The `\(…)` interpolations of one source line, with their privacy.
    static func interpolations(in line: String) -> [Interpolation] {
        var found: [Interpolation] = []
        let chars = Array(line)
        var index = 0
        while index + 1 < chars.count {
            guard chars[index] == "\\", chars[index + 1] == "(" else { index += 1; continue }
            var depth = 1
            var cursor = index + 2
            var inner = ""
            while cursor < chars.count, depth > 0 {
                if chars[cursor] == "(" { depth += 1 }
                if chars[cursor] == ")" { depth -= 1; if depth == 0 { break } }
                inner.append(chars[cursor])
                cursor += 1
            }
            let parts = inner.components(separatedBy: ", privacy: .")
            let privacy = parts.count > 1 ? parts.last?.trimmingCharacters(in: .whitespaces) : nil
            found.append(Interpolation(expression: parts[0], privacy: privacy))
            index = cursor + 1
        }
        return found
    }

    /// Problems with one source line that contains a log call.
    static func violations(in line: String) -> [String] {
        let range = NSRange(line.startIndex..., in: line)
        guard logCall.firstMatch(in: line, range: range) != nil else { return [] }
        var problems: [String] = []
        let reviewed = line.contains(reviewedMarker)
        let code = line.components(separatedBy: reviewedMarker)[0]
        let opens = code.filter { $0 == "(" }.count
        let closes = code.filter { $0 == ")" }.count
        if opens != closes { problems.append("log call must fit on one line") }
        for interpolation in interpolations(in: code) {
            let expression = interpolation.expression.lowercased()
            let tokens = expression.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "." })
                .flatMap { $0.split(separator: ".") }
                .map { String($0) }
            for banned in forbiddenAnywhere {
                let hit = banned.contains(".") ? expression.contains(banned) : tokens.contains { $0 == banned || $0.hasPrefix(banned) || $0.hasSuffix(banned) }
                if hit { problems.append("never log `\(interpolation.expression)`") }
            }
            guard let privacy = interpolation.privacy else {
                problems.append("`\(interpolation.expression)` needs an explicit privacy level")
                continue
            }
            if privacy.hasPrefix("public") {
                if expression.hasPrefix("error") || expression == "error" {
                    problems.append("raw error `\(interpolation.expression)` cannot be public; use ORBLog.kind(of:)")
                }
                for banned in forbiddenPublic where !reviewed {
                    if tokens.contains(where: { $0.hasSuffix(banned) || $0.hasPrefix(banned) }) {
                        problems.append("`\(interpolation.expression)` is user-derived; use privacy: .private")
                    }
                }
            }
        }
        return problems
    }

    @Test("the linter rejects secrets, payloads, and user-derived public values")
    func linterRejectsKnownBadLines() {
        let bad = [
            #"ORBLog.network.info("key \(apiKey, privacy: .public)")"#,
            #"ORBLog.network.debug("auth \(request.value(forHTTPHeaderField: "Authorization"), privacy: .private)")"#,
            #"ORBLog.stream.info("delta \(content, privacy: .public)")"#,
            #"ORBLog.stream.info("delta \(message.content, privacy: .private)")"#,
            #"ORBLog.agent.info("args \(call.arguments, privacy: .public)")"#,
            #"ORBLog.mcp.info("env \(config.env, privacy: .private)")"#,
            #"ORBLog.db.error("failed \(error.localizedDescription, privacy: .public)")"#,
            #"ORBLog.db.error("failed \(error, privacy: .public)")"#,
            #"ORBLog.db.info("opened \(dbPath, privacy: .public)")"#,
            #"ORBLog.mcp.info("server \(config.name, privacy: .public)")"#,
            #"ORBLog.auth.info("saved \(reference)")"#,
            #"ORBLog.agent.info("prompt \(prompt.count, privacy: .public)"#,
            #"logger.info("token \(secretToken, privacy: .public)")"#,
            #"ORBLog.agent.info("args \(arguments, privacy: .public)") // privacy-reviewed: no"#,
        ]
        for line in bad {
            #expect(!Self.violations(in: line).isEmpty, "linter accepted: \(line)")
        }
        let good = [
            #"ORBLog.network.info("request start model=\(model, privacy: .public) tools=\(request.tools?.count ?? 0, privacy: .public)")"#,
            #"ORBLog.db.error("transaction rolled back error=\(ORBLog.kind(of: error), privacy: .public) sqlite=\(code, privacy: .public)")"#,
            #"ORBLog.mcp.info("server stop name=\(self.config.name, privacy: .private)")"#,
            #"ORBLog.auth.info("PKCE flow started")"#,
            #"ORBLog.agent.info("tool name=\(name, privacy: .public)") // privacy-reviewed: native tool ids"#,
        ]
        for line in good {
            #expect(Self.violations(in: line).isEmpty, "linter rejected: \(line) \(Self.violations(in: line))")
        }
    }

    @Test("every log call in Sources/ORB passes the privacy lint")
    func sourcesPassPrivacyLint() throws {
        let files = (FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 50, "Sources/ORB not found from #filePath")
        var offenders: [String] = []
        var callCount = 0
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                let range = NSRange(line.startIndex..., in: line)
                if Self.logCall.firstMatch(in: line, range: range) != nil { callCount += 1 }
                for problem in Self.violations(in: line) {
                    offenders.append("\(file.lastPathComponent):\(number + 1): \(problem)")
                }
            }
        }
        #expect(callCount >= 20, "expected ORB's runtime log calls to be found (found \(callCount))")
        #expect(offenders.isEmpty, "\(offenders.joined(separator: "\n"))")
    }

    @Test("os_log, NSLog, and print never carry runtime state in owned runtime files")
    func noUnstructuredLoggingInRuntime() throws {
        let runtime = [
            "ChatService.swift", "OpenRouterClient.swift", "OpenRouterStream.swift", "NativeAgentRunner.swift",
            "NativeAgentTools.swift", "MCPConnection.swift", "MCPRegistry.swift", "DatabaseManager.swift",
        ]
        var offenders: [String] = []
        for name in runtime {
            let text = try String(contentsOf: sourcesRoot.appendingPathComponent(name), encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated()
            where line.contains("NSLog(") || line.contains("os_log(") || line.range(of: #"^\s*print\("#, options: .regularExpression) != nil {
                offenders.append("\(name):\(number + 1)")
            }
        }
        #expect(offenders.isEmpty, "\(offenders)")
    }

    @Test("error kinds never include messages or associated values")
    func errorKindIsPayloadFree() {
        let secret = "sk-or-v1-0123456789abcdef"
        let samples: [any Error] = [
            MCPError.transport("server said \(secret)"),
            MCPError.server(code: 7, message: secret),
            PKCEError.keyDeliveryFailed(secret),
            OpenRouterStreamError.malformedEvent(secret),
            NSError(domain: "Test", code: 9, userInfo: [NSLocalizedDescriptionKey: secret]),
            URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://example.com/?key=\(secret)"]),
        ]
        for error in samples {
            let kind = ORBLog.kind(of: error)
            #expect(!kind.contains(secret), "\(kind)")
            #expect(!kind.isEmpty)
        }
        #expect(ORBLog.kind(of: MCPError.transport(secret)) == "MCPError.transport")
        #expect(ORBLog.kind(of: MCPError.notConnected) == "MCPError.notConnected")
        #expect(ORBLog.kind(of: CancellationError()) == "cancelled")
        // Cocoa-bridged errors report as their domain and code only.
        #expect(ORBLog.kind(of: URLError(.timedOut)).hasSuffix("(NSURLErrorDomain#-1001)"))
    }

    @Test("logging categories are stable and documented")
    func categories() {
        #expect(ORBLog.subsystem == "com.eplisium.orb")
        #expect(ORBLog.categories == ["network", "stream", "agent", "mcp", "db", "jobs", "auth"])
    }

    @Test("first-token detection ignores metadata and empty deltas")
    func firstTokenCandidate() {
        #expect(OpenRouterStreamEvent.contentDelta(choiceIndex: 0, text: "a").isFirstTokenCandidate)
        #expect(OpenRouterStreamEvent.reasoningDelta(choiceIndex: 0, text: "a").isFirstTokenCandidate)
        #expect(!OpenRouterStreamEvent.contentDelta(choiceIndex: 0, text: "").isFirstTokenCandidate)
        #expect(!OpenRouterStreamEvent.contentDelta(choiceIndex: 1, text: "a").isFirstTokenCandidate)
        #expect(!OpenRouterStreamEvent.metadata(id: "gen", model: "m").isFirstTokenCandidate)
        #expect(!OpenRouterStreamEvent.done.isFirstTokenCandidate)
    }
}
