import Foundation
import OSLog

/// Structured runtime logging for ORB (unified logging, `com.eplisium.orb`).
///
/// View it with Console.app or
/// `log stream --level info --predicate 'subsystem == "com.eplisium.orb"'`.
///
/// Privacy rules — ORB is a public app that handles user secrets:
/// - Never log API keys, auth headers, prompts, message or reasoning text,
///   tool arguments or results, file contents, MCP environment values,
///   OAuth codes/verifiers/state, or error descriptions (they can echo any of
///   these). Log the *kind* of an error with `ORBLog.kind(of:)` instead.
/// - Anything user-derived (paths, server names, job IDs, conversation IDs)
///   is interpolated with `privacy: .private`.
/// - Code identifiers, model IDs, HTTP status codes, counts, durations, and
///   finish reasons are `.public`.
/// - Keep every log call on one line: `RuntimeLoggingPrivacyTests` lints the
///   call sites line by line.
///
/// Logging is cheap by design: log at request, turn, stream, and transaction
/// boundaries, never per streamed delta.
package enum ORBLog {
    static let subsystem = "com.eplisium.orb"

    /// HTTP requests to OpenRouter: start, retry, finish, status.
    static let network = Logger(subsystem: subsystem, category: "network")
    /// Chat/Agent streaming runs: first-token latency, finish reason, outcome.
    package static let stream = Logger(subsystem: subsystem, category: "stream")
    /// Native agent loop: turns and tool executions.
    package static let agent = Logger(subsystem: subsystem, category: "agent")
    /// MCP server lifecycle: start, stop, crash, request timeout.
    static let mcp = Logger(subsystem: subsystem, category: "mcp")
    /// SQLite: open, migration, recovery, transaction failures.
    package static let db = Logger(subsystem: subsystem, category: "db")
    /// Durable media jobs: state transitions.
    package static let jobs = Logger(subsystem: subsystem, category: "jobs")
    /// Credentials and PKCE: failure kinds only, never material.
    static let auth = Logger(subsystem: subsystem, category: "auth")

    /// Every category above, for tests and documentation.
    static let categories = ["network", "stream", "agent", "mcp", "db", "jobs", "auth"]

    /// Intervals for Instruments (Points of Interest): stream request → first
    /// token → finish, tool execution, and DB transactions.
    package static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)

    /// Whole milliseconds elapsed since `start`.
    package static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        let parts = elapsed.components
        return Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    /// A log-safe description of an error: its type and case (or Cocoa
    /// domain and code), never its message or associated values, which can
    /// carry provider text, paths, or echoed secrets.
    package static func kind(of error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        let typeName = String(describing: type(of: error))
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            if let label = mirror.children.first?.label { return "\(typeName).\(label)" }
            // A payload-free case prints as its bare case name unless the type
            // supplies its own description (checked on the metatype, because
            // every error value bridges to a describable NSError).
            let errorType = type(of: error)
            if !(errorType is CustomStringConvertible.Type), !(errorType is CustomDebugStringConvertible.Type) {
                return "\(typeName).\(String(describing: error))"
            }
        }
        let bridged = error as NSError
        return "\(typeName)(\(bridged.domain)#\(bridged.code))"
    }
}
