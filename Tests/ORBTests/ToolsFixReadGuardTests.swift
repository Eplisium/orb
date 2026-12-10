import Foundation
import Testing

@testable import ORBCore

/// Holds a tool result produced on another task so a test can wait for it
/// with a deadline instead of hanging when the tool blocks.
final class ToolsFixOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: NativeAgentToolResult?
    private var failure: String?
    private var finished = false

    func finish(_ result: NativeAgentToolResult?, failure: String? = nil) {
        lock.withLock {
            self.result = result
            self.failure = failure
            finished = true
        }
    }

    var isFinished: Bool { lock.withLock { finished } }
    var value: NativeAgentToolResult? { lock.withLock { result } }
    var errorText: String? { lock.withLock { failure } }

    func wait(seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if isFinished { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return isFinished
    }

    /// Waits for the tool; when it is blocked reading `fifo`, opens the write
    /// end once so the stuck reader sees end-of-file and the thread is freed.
    func waitReleasing(fifo: URL) async -> Bool {
        if await wait(seconds: 15) { return true }
        let descriptor = open(fifo.path, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 { close(descriptor) }
        _ = await wait(seconds: 15)
        return false
    }
}

private struct ToolsFixCountingClient: OpenRouterClientProtocol {
    let calls = ToolsFixOutcomeBox()
    func stream(_ request: OpenRouterRequest) async throws -> AsyncThrowingStream<OpenRouterStreamEvent, Error> {
        calls.finish(nil)
        return AsyncThrowingStream { continuation in
            continuation.yield(.contentDelta(choiceIndex: 0, text: "A fixture picture."))
            continuation.finish()
        }
    }
}

enum ToolsFixFixtures {
    static func directory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("orb-toolsfix-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    static func read(_ path: String, in workspace: URL, constrained: Bool = false, extra: [String: Any] = [:]) async throws -> NativeAgentToolResult {
        var arguments = extra
        arguments["path"] = path
        return try await NativeAgentTools.execute(
            name: "read_file", argumentsJSON: try json(arguments), workspace: workspace.path,
            fullComputerAccess: true, constrainPathsToWorkspace: constrained)
    }
}

/// Audit B5: read_file and view_image must check what a path is, and how big
/// it is, before reading it.
@Suite("ToolsFix: read guards for non-regular and oversize files")
struct ToolsFixReadGuardTests {
    @Test("read_file refuses a FIFO promptly instead of blocking on it", arguments: ["direct", "constrained", "symlink"])
    func readFileFIFO(shape: String) async throws {
        let directory = try ToolsFixFixtures.directory("fifo")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifo = directory.appendingPathComponent("pipe")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        if shape == "symlink" {
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.txt"), withDestinationURL: fifo)
        }
        let path = shape == "symlink" ? "link.txt" : "pipe"
        let outcome = ToolsFixOutcomeBox()
        Task.detached {
            outcome.finish(try? await ToolsFixFixtures.read(path, in: directory, constrained: shape == "constrained"))
        }
        let prompt = await outcome.waitReleasing(fifo: fifo)
        #expect(prompt, "read_file blocked on a FIFO with no writer")
        guard prompt else { return }
        let result = try #require(outcome.value)
        #expect(result.isError)
        #expect(result.content.contains("not a regular file"))
    }

    @Test("read_file names a directory for what it is and points at list_directory")
    func readFileDirectory() async throws {
        let directory = try ToolsFixFixtures.directory("dir")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let result = try await ToolsFixFixtures.read("Sources", in: directory)
        #expect(result.isError)
        #expect(result.content.contains("is a directory"))
        #expect(result.content.contains("list_directory"))
    }

    @Test("read_file still follows a symlink to a regular file, and still reports a missing file")
    func readFileSymlinkAndMissing() async throws {
        let directory = try ToolsFixFixtures.directory("link")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("real.txt")
        try Data("linked content".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("alias.txt"), withDestinationURL: file)
        for constrained in [false, true] {
            let linked = try await ToolsFixFixtures.read("alias.txt", in: directory, constrained: constrained)
            #expect(!linked.isError)
            #expect(linked.content.contains("1|linked content"))
        }
        let missing = try await ToolsFixFixtures.read("absent.txt", in: directory)
        #expect(missing.isError)
        #expect(missing.content.hasPrefix("read_file failed:"))
    }

    @Test("read_file still refuses a regular file over 2 MB")
    func readFileOversize() async throws {
        let directory = try ToolsFixFixtures.directory("big")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("big.log")
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 2_000_001)
        try handle.close()
        let result = try await ToolsFixFixtures.read("big.log", in: directory)
        #expect(result.isError)
        #expect(result.content.contains("2 MB"))
    }

    private static func describe(_ url: URL, client: ToolsFixCountingClient) async -> String {
        do {
            let result = try await NativeAgentTools.describeImage(
                ["path": url.path], workspace: url.deletingLastPathComponent().path,
                client: client, credential: { "fixture" }, recordUsage: { _ in })
            return "returned: \(result.content)"
        } catch {
            return error.localizedDescription
        }
    }

    @Test("view_image rejects an oversize file from its size, before reading it")
    func viewImageOversize() async throws {
        let directory = try ToolsFixFixtures.directory("image")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("huge.png")
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 13_000_000)
        try handle.close()
        // Unreadable on purpose: the size check must not need the bytes. A
        // tool that reads first reports a read failure instead of the limit.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let client = ToolsFixCountingClient()
        let message = await Self.describe(file, client: client)
        #expect(message.contains("12 MB"))
        #expect(!client.calls.isFinished, "no vision request may be sent for a rejected file")
    }

    @Test("view_image refuses a FIFO or a directory without reading it", arguments: ["fifo", "directory"])
    func viewImageNonRegular(kind: String) async throws {
        let directory = try ToolsFixFixtures.directory("image-kind")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("shot.png")
        if kind == "fifo" {
            try #require(mkfifo(target.path, 0o600) == 0)
        } else {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        }
        let client = ToolsFixCountingClient()
        let outcome = ToolsFixOutcomeBox()
        Task.detached {
            let message = await Self.describe(target, client: client)
            outcome.finish(nil, failure: message)
        }
        let prompt = await outcome.waitReleasing(fifo: target)
        #expect(prompt, "view_image blocked on a \(kind)")
        guard prompt else { return }
        #expect(outcome.errorText?.contains("not a regular file") == true)
        #expect(!client.calls.isFinished)
    }

    @Test("view_image still accepts a small regular image")
    func viewImageSmall() async throws {
        let directory = try ToolsFixFixtures.directory("image-ok")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("tiny.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: file)
        let client = ToolsFixCountingClient()
        let message = await Self.describe(file, client: client)
        #expect(message.hasPrefix("returned:"))
        #expect(client.calls.isFinished)
    }
}
