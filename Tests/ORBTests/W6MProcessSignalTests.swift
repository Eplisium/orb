import Darwin
import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Track M (decision 0002, follow-up 2): a command starts with an empty
/// signal mask and default dispositions, not with whatever the spawning
/// libdispatch worker thread had blocked. Before the fix TERM was blocked in
/// the whole descendant tree, so `kill $!` could not stop a background child
/// and the 0.5 s SIGTERM grace period never took effect.
@Suite("W6M process signal state")
struct W6MProcessSignalTests {
    private func isRunningProcess(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return size > 0 && info.pbi_status != 5 // SZOMB
    }

    @Test("a command that sends itself SIGTERM ends with 143")
    func selfTerminateReportsSIGTERM() async throws {
        #expect(try await NativeAgentTools.runProcessForTesting(command: "sh -c 'kill -TERM $$'") == 128 + SIGTERM)
    }

    @Test("catchable signals are neither blocked nor ignored in a command")
    func commonSignalsTerminate() async throws {
        let result = try await NativeAgentTools.runCommandForTesting(
            command: #"for s in HUP TERM ALRM USR1 USR2; do sh -c "kill -$s \$\$"; echo "$s=$?"; done"#,
            timeout: .seconds(10)
        )
        #expect(!result.timedOut)
        let expected: [(String, Int32)] = [
            ("HUP", SIGHUP), ("TERM", SIGTERM), ("ALRM", SIGALRM), ("USR1", SIGUSR1), ("USR2", SIGUSR2),
        ]
        for (name, signal) in expected {
            #expect(result.stdout.contains("\(name)=\(128 + signal)"), "\(name) did not end the command")
        }
    }

    @Test("a script's kill $! stops the background child it started")
    func scriptCanStopItsBackgroundChild() async throws {
        let started = ContinuousClock.now
        let result = try await NativeAgentTools.runCommandForTesting(
            command: "sleep 20 & child=$!; echo \"child=$child\"; kill $child; wait $child; echo \"status=$?\"",
            timeout: .seconds(5)
        )
        let childLine = result.stdout.split(separator: "\n").first { $0.hasPrefix("child=") }
        if let child = childLine.flatMap({ pid_t($0.dropFirst("child=".count)) }), isRunningProcess(child) {
            Darwin.kill(child, SIGKILL)
        }
        #expect(!result.timedOut)
        #expect(result.stdout.contains("status=143"))
        #expect(started.duration(to: .now) < .seconds(4))
    }

    @Test("an ignored SIGPIPE in ORB is reset to the default for a command")
    func ignoredSignalsAreReset() async throws {
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        var previous = sigaction()
        // Ignoring SIGPIPE is always safe for the test process; restore after.
        sigaction(SIGPIPE, &ignore, &previous)
        defer { sigaction(SIGPIPE, &previous, nil) }
        let result = try await NativeAgentTools.runCommandForTesting(
            command: "yes | head -c 1 >/dev/null; echo \"pipe=${pipestatus[1]}\"", timeout: .seconds(10)
        )
        #expect(!result.timedOut)
        #expect(result.stdout.contains("pipe=\(128 + SIGPIPE)"))
    }
}
