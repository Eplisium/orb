import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Holds every arriving connect until `expected` of them are in flight at
/// once, so a registry that starts servers one after another can never
/// reach `expected`.
private actor StartupBarrier {
    private let expected: Int
    private var inFlight = 0
    private(set) var peak = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(expected: Int) { self.expected = expected }

    func arrive() async {
        inFlight += 1
        peak = max(peak, inFlight)
        if inFlight >= expected { release() }
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func leave() { inFlight -= 1 }

    func release() {
        released = true
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }
}

private struct StartupFixtureFailure: LocalizedError {
    var errorDescription: String? { "fixture handshake failed" }
}

private actor StartupFakeConnection: MCPServerConnection {
    private let config: MCPServerConfig
    private let barrier: StartupBarrier
    private(set) var isRunning = false

    init(config: MCPServerConfig, barrier: StartupBarrier) {
        self.config = config
        self.barrier = barrier
    }

    var name: String { config.name }
    var tools: [MCPToolDescriptor] { [] }
    var resources: [MCPResourceDescriptor] { [] }
    var prompts: [MCPPromptDescriptor] { [] }
    var serverInfo: String? { "startup-fake" }
    var lastError: String? { nil }

    func connect() async throws {
        await barrier.arrive()
        await barrier.leave()
        if config.command == "fails" { throw StartupFixtureFailure() }
        isRunning = true
    }
    func shutdown() { isRunning = false }
    func callTool(name: String, arguments: JSONValue) async throws -> NativeAgentToolResult { .init(content: "", isError: false) }
    func readResource(uri: String) async throws -> String { "" }
    func getPrompt(name: String, arguments: [String: String]) async throws -> String { "" }
}

/// Audit C1: MCP servers start side by side.
@Suite("Audit fix: concurrent MCP startup")
struct AuditFixMCPStartupTests {
    private func start(_ configs: [MCPServerConfig], expecting expected: Int) async -> (registry: MCPRegistry, peak: Int) {
        let barrier = StartupBarrier(expected: expected)
        let registry = MCPRegistry(
            configProvider: { configs }, configRevisionProvider: { [:] },
            connectionFactory: { StartupFakeConnection(config: $0, barrier: barrier) })
        // A serial registry would wait here forever: let it finish and fail.
        let safety = Task {
            try? await Task.sleep(for: .seconds(3))
            await barrier.release()
        }
        await registry.startEnabledServers()
        safety.cancel()
        return (registry, await barrier.peak)
    }

    @Test("enabled servers handshake at the same time, and all of them are published")
    func serversStartTogether() async {
        let configs = (0..<4).map { MCPServerConfig(name: "startup-\($0)", command: "fixture") }
        let (registry, peak) = await start(configs, expecting: 4)
        #expect(peak == 4)
        #expect(Set(registry.captureGenerations().keys) == Set(configs.map(\.name)))
        await registry.shutdownAll()
    }

    @Test("startups are capped, and the servers past the cap still start")
    func startupsAreCapped() async {
        let cap = MCPRegistry.maximumConcurrentStartups
        let configs = (0..<(cap + 3)).map { MCPServerConfig(name: "capped-\($0)", command: "fixture") }
        let (registry, peak) = await start(configs, expecting: cap)
        #expect(peak == cap)
        #expect(registry.captureGenerations().count == cap + 3)
        await registry.shutdownAll()
    }

    @Test("one failing server and one disabled server do not stop the others")
    func failureIsIsolated() async {
        var disabled = MCPServerConfig(name: "mixed-disabled", command: "fixture")
        disabled.isEnabled = false
        let configs = [
            MCPServerConfig(name: "mixed-a", command: "fixture"), MCPServerConfig(name: "mixed-bad", command: "fails"),
            disabled, MCPServerConfig(name: "mixed-b", command: "fixture"),
        ]
        let (registry, peak) = await start(configs, expecting: 3)
        #expect(peak == 3)
        #expect(Set(registry.captureGenerations().keys) == ["mixed-a", "mixed-b"])
        let failed = await registry.rowStatuses()[configs[1].id]
        #expect(failed?.error?.contains("fixture handshake failed") == true)
        #expect(failed?.connected == false)
        await registry.shutdownAll()
    }

    @Test("a repeated identical row starts its server once")
    func repeatedRowStartsOnce() async {
        let config = MCPServerConfig(name: "repeat", command: "fixture")
        let other = MCPServerConfig(name: "repeat-other", command: "fixture")
        let (registry, peak) = await start([config, config, other], expecting: 2)
        #expect(peak == 2)
        #expect(Set(registry.captureGenerations().keys) == ["repeat", "repeat-other"])
        await registry.shutdownAll()
    }
}

/// Audit B1: the Test Suite artifact check stays bounded on a project that
/// installed dependencies or produced build output.
@Suite("Audit fix: bounded artifact check")
struct AuditFixArtifactCheckTests {
    private var scenario: TestScenario {
        TestScenario(
            id: "artifact-fixture", category: .apiDesign, title: "Fixture", subtitle: "", icon: "doc",
            difficulty: .foundational, estimatedSeconds: 1, systemPrompt: "Build", userPrompt: "Create", evaluationCriteria: [])
    }

    private func project(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orb-auditfix-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    private func write(_ contents: Data, _ relativePath: String, in root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
    }

    private func created(_ root: URL) throws -> ArtifactCheckResult {
        let results = ArtifactChecker(projectDirectory: root, scenario: scenario).check()
        return try #require(results.first { $0.name == "atLeastOneFileCreated" })
    }

    @Test("a small project reports what it always did")
    func smallProject() throws {
        let root = try project("small")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(Data("print('hi')\n".utf8), "main.py", in: root)
        try write(Data("body {}\n".utf8), "assets/site.css", in: root)
        try write(Data("   \n\t\n".utf8), "blank.txt", in: root)
        try write(Data(), "empty.txt", in: root)
        try write(Data("ignored".utf8), ".DS_Store", in: root)
        try write(Data([0xFF, 0xFE, 0x00, 0x01]), "image.bin", in: root)
        let result = try created(root)
        #expect(result.passed)
        #expect(result.detail == "3 file(s) created: image.bin, main.py, site.css.")
    }

    @Test("dependency and build folders are neither walked nor counted")
    func dependencyFoldersAreSkipped() throws {
        let root = try project("deps")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(Data("console.log(1)\n".utf8), "src/app.js", in: root)
        try write(Data("{}\n".utf8), "package.json", in: root)
        for folder in ArtifactChecker.skippedDirectories.sorted() {
            try write(Data("generated\n".utf8), "\(folder)/deep/out.txt", in: root)
        }
        try write(Data("nested\n".utf8), "src/node_modules/pkg/index.js", in: root)
        let result = try created(root)
        #expect(result.detail == "2 file(s) created: app.js, package.json.")
        // Only dependency output is not a project.
        let onlyDependencies = try project("deps-only")
        defer { try? FileManager.default.removeItem(at: onlyDependencies) }
        try write(Data("module.exports = 1\n".utf8), "node_modules/pkg/index.js", in: onlyDependencies)
        #expect(try !created(onlyDependencies).passed)
    }

    @Test("the walk stops at its entry cap and says so; long name lists are shortened")
    func walkIsCapped() throws {
        let root = try project("cap")
        defer { try? FileManager.default.removeItem(at: root) }
        let total = ArtifactChecker.maximumVisitedEntries + 40
        for index in 0..<total { try write(Data("x".utf8), String(format: "f%05d.txt", index), in: root) }
        let survey = ArtifactChecker.survey(under: root)
        #expect(survey.truncated)
        #expect(survey.meaningful.count == ArtifactChecker.maximumVisitedEntries)
        let result = try created(root)
        #expect(result.passed)
        #expect(result.detail.hasPrefix("At least \(ArtifactChecker.maximumVisitedEntries) file(s) created (stopped counting after"))
        #expect(result.detail.hasSuffix("and \(ArtifactChecker.maximumVisitedEntries - ArtifactChecker.maximumListedNames) more."))
        #expect(result.detail.utf8.count < 600)
    }

    @Test("a large file is judged from its first bytes; a large blank one is still blank")
    func largeFiles() throws {
        let root = try project("large")
        defer { try? FileManager.default.removeItem(at: root) }
        let size = ArtifactChecker.blankProbeBytes * 3
        try write(Data(repeating: UInt8(ascii: " "), count: size), "spaces.txt", in: root)
        #expect(try !created(root).passed)
        var late = Data(repeating: UInt8(ascii: "\n"), count: size)
        late.append(Data("x".utf8))
        try write(late, "late.txt", in: root)
        try write(Data(repeating: UInt8(ascii: "a"), count: size), "big.txt", in: root)
        try write(Data(repeating: 0xFF, count: size), "binary.bin", in: root)
        #expect(try created(root).detail == "3 file(s) created: big.txt, binary.bin, late.txt.")
    }

    @Test("the runner's check runs off the main actor and matches the synchronous one")
    @MainActor
    func checkRunsOffMain() async throws {
        let root = try project("offmain")
        defer { try? FileManager.default.removeItem(at: root) }
        try write(Data("ok\n".utf8), "main.py", in: root)
        let direct = ExperimentEvaluation.checkArtifacts(projectDirectory: root, scenario: scenario, evaluationMode: .projectBuild)
        let awaited = await ExperimentEvaluation.artifactChecks(projectDirectory: root, scenario: scenario, evaluationMode: .projectBuild)
        #expect(awaited == direct)
        let record = ExperimentEvaluation.record(
            scenario: scenario, modelID: "fixture/model", policy: .projectBuild, projectDirectory: nil, response: "done",
            usage: nil, completionStatus: .completed, startedAt: Date(), finishedAt: Date(), errorMessage: nil,
            evaluationMode: .projectBuild, artifactChecks: awaited)
        #expect(record.artifactChecks == awaited)
        #expect(
            await ExperimentEvaluation.artifactChecks(projectDirectory: nil, scenario: scenario, evaluationMode: .textResponse).map(\.name)
                == ["textResponseMode"])
    }
}
