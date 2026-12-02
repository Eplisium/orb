import Darwin
import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Pins the observable behaviour of ORB's command spawning (pitfall 17):
/// what a spawned command sees, how its exit is reported, and how long its
/// descendants may outlive a time limit or the shell that started them.
@Suite("J5 process spawning parity")
struct J5ProcessSpawnParityTests {
    private func isRunningProcess(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return size > 0 && info.pbi_status != 5 // SZOMB
    }

    private func pidFile(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ORB-J5-\(tag)-\(UUID().uuidString).pid")
    }

    @Test("a timed-out command's TERM-ignoring grandchild is killed with the group")
    func timeoutKillsGrandchild() async throws {
        let file = pidFile("timeout")
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try await NativeAgentTools.runCommandForTesting(
            command: "(trap '' HUP TERM; exec sleep 30) & child=$!; printf '%s' $child > \(file.path); wait $child",
            timeout: .seconds(1)
        )
        #expect(result.timedOut)
        let child = try #require(pid_t(try String(contentsOf: file, encoding: .utf8)))
        defer { if isRunningProcess(child) { Darwin.kill(child, SIGKILL) } }
        // Today the group gets SIGKILL 0.5 s after SIGTERM, before the call
        // returns; allow scheduling slack but no longer-lived survivor.
        for _ in 0..<100 where isRunningProcess(child) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(isRunningProcess(child) == false)
    }

    @Test("output a pipe-owning grandchild writes after the shell exits is collected")
    func waitsForPipeOwningGrandchild() async throws {
        let started = ContinuousClock.now
        let result = try await NativeAgentTools.runCommandForTesting(
            command: "echo early-J5; (sleep 0.4; echo late-J5) & exit 0",
            timeout: .seconds(20)
        )
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        #expect(result.stdout.contains("early-J5"))
        #expect(result.stdout.contains("late-J5"))
        #expect(started.duration(to: .now) >= .milliseconds(350))
    }

    @Test("stdin is closed, so a reader sees end of file at once")
    func stdinIsClosed() async throws {
        let result = try await NativeAgentTools.runCommandForTesting(
            command: "cat; echo after-cat-J5", timeout: .seconds(10)
        )
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "after-cat-J5")
    }

    @Test("exit codes and fatal signals are reported like a shell")
    func exitStatusReporting() async throws {
        #expect(try await NativeAgentTools.runProcessForTesting(command: "exit 3") == 3)
        #expect(try await NativeAgentTools.runProcessForTesting(command: "kill -9 $$") == 128 + SIGKILL)
    }

    @Test("the command inherits ORB's environment and runs in the requested directory")
    func environmentAndDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ORB-J5-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        let result = try await NativeAgentTools.execute(
            name: "run_command",
            argumentsJSON: #"{"command":"pwd -P; printf 'home=%s\n' \"$HOME\""}"#,
            workspace: directory.path,
            fullComputerAccess: true
        )
        #expect(!result.isError)
        let resolved = directory.resolvingSymlinksInPath().path
        #expect(result.content.contains(resolved))
        #expect(result.content.contains("home=\(home)"))
    }

    @Test("a missing working directory fails with the same message")
    func missingWorkingDirectory() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("ORB-J5-missing-\(UUID().uuidString)").path
        let result = try await NativeAgentTools.execute(
            name: "run_command",
            argumentsJSON: #"{"command":"pwd","working_directory":"\#(missing)"}"#,
            workspace: NSTemporaryDirectory(),
            fullComputerAccess: true
        )
        #expect(result.isError)
        #expect(result.content == "run_command failed: \(POSIXError(.ENOENT).localizedDescription)")
    }

    @Test("ORB's other open descriptors are not inherited by a command")
    func descriptorsAreNotInherited() async throws {
        // A plain open() without O_CLOEXEC, like a descriptor a framework
        // may hold; POSIX_SPAWN_CLOEXEC_DEFAULT must still keep it out.
        let fd = open("/dev/null", O_RDONLY)
        try #require(fd > 2)
        defer { close(fd) }
        let result = try await NativeAgentTools.runCommandForTesting(
            command: "if [ -e /dev/fd/\(fd) ]; then echo leaked-J5; else echo closed-J5; fi",
            timeout: .seconds(10)
        )
        #expect(result.stdout.contains("closed-J5"))
    }
}
