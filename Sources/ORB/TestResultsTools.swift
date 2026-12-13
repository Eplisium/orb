import Foundation
import ORBCore

// MARK: - Test results: export, rerun grouping, paging, leaderboard, HTML finder
//
// Pure functions so each rule is unit-testable without the view.

/// The saved verdict stays unchanged for CSV, reruns and experiment compatibility.
/// Break out explicit runner stops for display. A response or project path by
/// itself doesn't establish completion, or distinguish a failed check from a stop.
enum TestRunOutcome: String, CaseIterable {
    case passed = "Passed"
    case unverified = "Unverified"
    case failed = "Failed"
    case partial = "Partial"
    case cancelled = "Cancelled"

    static func of(_ row: TestRunResult) -> Self {
        switch TestVerdictKind.of(row) {
        case .passed: return .passed
        case .unverified: return .unverified
        case .failed:
            if TestResultsTable.isCancelled(row) { return .cancelled }
            if row.errorMessage == "Response truncated or tool budget exhausted."
                || row.errorMessage == TestRunner.RunStopReason.spendCeiling.resultMessage
                || row.errorMessage == TestRunner.RunStopReason.unknownCost.resultMessage
            {
                return .partial
            }
            return .failed
        }
    }

    var supportsTimingComparison: Bool { self == .passed || self == .unverified }
}

/// One row per full model ID. Timing samples need not overlap: old rows and
/// agent runs lack stream measurements. Never estimate speed from wall time.
struct TestModelMetrics: Identifiable {
    struct Measurement {
        let value: Double?
        let samples: Int

        init(_ values: [Double], sum: Bool = false) {
            let aggregate = sum ? values.reduce(0, +) : ModelLeaderboard.median(values)
            value = values.isEmpty || !aggregate.isFinite ? nil : aggregate
            samples = values.count
        }
    }

    let id: String
    let runs: Int
    let counts: [TestRunOutcome: Int]
    let latency: Measurement
    let firstToken: Measurement
    let throughput: Measurement
    let spend: Measurement

    static func grouped(_ rows: [TestRunResult]) -> [Self] {
        Dictionary(grouping: rows, by: \.modelId).map { model, group in
            let completed = group.filter { TestRunOutcome.of($0).supportsTimingComparison }
            return Self(
                id: model, runs: group.count,
                counts: group.reduce(into: [:]) { $0[TestRunOutcome.of($1), default: 0] += 1 },
                latency: Measurement(completed.compactMap { $0.latencyMs > 0 ? Double($0.latencyMs) : nil }),
                firstToken: Measurement(completed.compactMap { $0.ttftMs.flatMap { $0 >= 0 ? Double($0) : nil } }),
                throughput: Measurement(completed.compactMap { $0.tokensPerSec.flatMap(positive) }),
                spend: Measurement(group.compactMap { positive($0.cost) }, sum: true))
        }.sorted { $0.id < $1.id }
    }

    static func positive(_ value: Double) -> Double? { value.isFinite && value > 0 ? value : nil }
}

enum TestResultsCSV {
    static let header = [
        "id", "timestamp", "scenario_id", "scenario_title", "category", "model_id",
        "result", "cost_usd", "latency_ms", "prompt_tokens", "completion_tokens",
        "total_tokens", "error", "output_path", "ttft_ms", "tokens_per_sec",
    ]

    /// RFC 4180: CRLF line endings; fields containing comma, quote, CR or LF
    /// are quoted with embedded quotes doubled. Unknown cost (stored as 0) is
    /// left blank rather than claiming the run was free. Free-text columns
    /// (title, error, path, response) are neutralised against spreadsheet
    /// formula injection. `includeResponses` appends the full model output.
    static func encode(_ rows: [TestRunResult], includeResponses: Bool = false) -> String {
        let iso = ISO8601DateFormatter()
        let columns = includeResponses ? header + ["response"] : header
        var lines = [columns.map(field).joined(separator: ",")]
        for r in rows {
            let cost = TestModelMetrics.positive(r.cost).map { String(format: "%.6f", $0) } ?? ""
            var values: [String] = [
                r.id.uuidString, iso.string(from: r.timestamp), r.scenarioId, safeText(r.scenarioTitle),
                r.category.rawValue, safeText(r.modelId), TestVerdictKind.of(r).rawValue, cost,
                r.latencyMs > 0 ? String(r.latencyMs) : "", String(r.promptTokens), String(r.completionTokens),
                String(r.totalTokens), safeText(r.errorMessage ?? ""), safeText(r.outputPath ?? ""),
                r.ttftMs.flatMap { $0 >= 0 ? String($0) : nil } ?? "",
                r.tokensPerSec.flatMap(TestModelMetrics.positive).map { String(format: "%.2f", $0) } ?? "",
            ]
            if includeResponses { values.append(safeText(r.response)) }
            lines.append(values.map(field).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func field(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// OWASP CSV-injection guard: a cell that a spreadsheet would evaluate
    /// (leading =, +, -, @, tab or CR) is prefixed with a single quote.
    static func safeText(_ value: String) -> String {
        guard let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return value }
        return "'" + value
    }
}

/// A rerun batch for one scenario: at most `TestBatchSelection.maximumModels`
/// models (the batch runner's cap). Overflow becomes additional batches.
struct TestRerunBatch: Equatable {
    let scenarioID: String
    let modelIDs: [String]
}

enum TestRerunPlanner {
    /// Rows needing a rerun: failed or unverified.
    static func needsRerun(_ r: TestRunResult) -> Bool { TestVerdictKind.of(r) != .passed }

    /// Groups the latest failed/unverified result per (scenario, model) into
    /// per-scenario batches. A pair whose *latest* result passed is skipped
    /// (it was already rerun successfully). Order: scenarios by most recent
    /// failure, models by first appearance; chunks respect the model cap.
    static func batches(
        from results: [TestRunResult],
        cap: Int = TestBatchSelection.maximumModels
    ) -> [TestRerunBatch] {
        let newestFirst = results.sorted { $0.timestamp > $1.timestamp }
        var seenPairs = Set<String>()
        var scenarioOrder: [String] = []
        var models: [String: [String]] = [:]
        for r in newestFirst {
            let pair = r.scenarioId + "\u{1F}" + r.modelId
            guard seenPairs.insert(pair).inserted, needsRerun(r) else { continue }
            if models[r.scenarioId] == nil { scenarioOrder.append(r.scenarioId) }
            models[r.scenarioId, default: []].append(r.modelId)
        }
        let size = max(1, cap)
        return scenarioOrder.flatMap { scenario -> [TestRerunBatch] in
            let ids = models[scenario] ?? []
            return stride(from: 0, to: ids.count, by: size).map {
                TestRerunBatch(scenarioID: scenario, modelIDs: Array(ids[$0..<min($0 + size, ids.count)]))
            }
        }
    }

    static func modelCount(_ batches: [TestRerunBatch]) -> Int { batches.reduce(0) { $0 + $1.modelIDs.count } }
}

enum TestResultsPaging {
    /// "Showing newest 200 of 1,234" when truncated; nil when everything is shown.
    static func notice(shown: Int, total: Int) -> String? {
        guard total > shown else { return nil }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return "Showing newest \(f.string(from: NSNumber(value: shown)) ?? "\(shown)") of \(f.string(from: NSNumber(value: total)) ?? "\(total)") results"
    }
}

struct ModelLeaderboardRow: Equatable, Identifiable {
    var id: String { modelID }
    let modelID: String
    let runs: Int
    let passed: Int
    let unverified: Int
    /// Median wall-clock latency in seconds.
    let medianLatency: Double
    /// Sum of reported costs only.
    let knownCost: Double
    /// Runs with no reported cost (so `knownCost` is a lower bound).
    let unknownCostRuns: Int

    var passRate: Double { runs == 0 ? 0 : Double(passed) / Double(runs) }
}

enum ModelLeaderboard {
    enum ModeFilter: String, CaseIterable, Identifiable {
        case all, textProbes, projectBuilds
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "All runs"
            case .textProbes: return "Text probes"
            case .projectBuilds: return "Project builds"
            }
        }
    }

    /// Leaderboard input from full experiment records: user cancellations
    /// are not model failures, so they are excluded (TESTS-7).
    static func summaries(
        _ records: [ExperimentRunRecord], mode: ModeFilter = .all,
        scenarioID: String? = nil
    ) -> [ExperimentRunSummary] {
        records.filter { record in
            guard record.completionStatus != .cancelled else { return false }
            if let scenarioID, record.scenarioID != scenarioID { return false }
            let isText = record.artifactChecks.contains { $0.name == "textResponseMode" }
            switch mode {
            case .all: return true
            case .textProbes: return isText
            case .projectBuilds: return !isText
            }
        }.map {
            ExperimentRunSummary(
                modelID: $0.modelID, verdict: $0.verdict.rawValue,
                latencySeconds: max(0, $0.finishedAt.timeIntervalSince($0.startedAt)),
                knownCost: $0.spend.knownCostUSD)
        }
    }

    /// Per-model stats, ranked by the Wilson 95% lower bound of the pass
    /// rate (so 1/1 does not outrank 49/50), then more runs, then lower
    /// median latency, then model ID (deterministic).
    static func rows(_ runs: [ExperimentRunSummary]) -> [ModelLeaderboardRow] {
        let grouped: [String: [ExperimentRunSummary]] = Dictionary(grouping: runs, by: \.modelID)
        var rows: [ModelLeaderboardRow] = []
        for (model, items) in grouped {
            let passed = items.filter { $0.verdict == ExperimentVerdict.passed.rawValue }.count
            let unverified = items.filter { $0.verdict == ExperimentVerdict.unverified.rawValue }.count
            let latencies = items.compactMap { TestModelMetrics.positive($0.latencySeconds) }
            let costs = items.compactMap(\.knownCost).filter { $0.isFinite && $0 >= 0 }
            let knownCost = costs.reduce(0, +)
            let unknownCostRuns = items.count - costs.count
            rows.append(
                ModelLeaderboardRow(
                    modelID: model, runs: items.count, passed: passed, unverified: unverified,
                    medianLatency: median(latencies), knownCost: knownCost, unknownCostRuns: unknownCostRuns))
        }
        return rows.sorted(by: ranksBefore)
    }

    /// Wilson score interval lower bound (z = 1.96) for `passed` of `runs`.
    static func wilsonLowerBound(passed: Int, runs: Int) -> Double {
        guard runs > 0 else { return 0 }
        let n = Double(runs), p = Double(passed) / n, z = 1.96, z2 = z * z
        let centre = p + z2 / (2 * n)
        let margin = z * ((p * (1 - p) + z2 / (4 * n)) / n).squareRoot()
        return max(0, (centre - margin) / (1 + z2 / n))
    }

    private static func ranksBefore(_ a: ModelLeaderboardRow, _ b: ModelLeaderboardRow) -> Bool {
        let wa = wilsonLowerBound(passed: a.passed, runs: a.runs), wb = wilsonLowerBound(passed: b.passed, runs: b.runs)
        if wa != wb { return wa > wb }
        if a.runs != b.runs { return a.runs > b.runs }
        if a.medianLatency != b.medianLatency {
            return b.medianLatency == 0 || (a.medianLatency > 0 && a.medianLatency < b.medianLatency)
        }
        return a.modelID < b.modelID
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : s[s.count / 2 - 1] / 2 + s[s.count / 2] / 2
    }
}

enum ProjectHTMLFinder {
    static let skippedDirectories: Set<String> = ["node_modules", "build", "dist", ".build", "Pods", "vendor", "target"]
    static let maxDepth = 4
    static let maxResults = 20

    /// HTML files under `root`, skipping hidden entries, package/build
    /// folders and anything deeper than `maxDepth`. Sorted, capped.
    static func find(in root: URL, maxDepth: Int = maxDepth, limit: Int = maxResults) -> [URL] {
        let fm = FileManager.default
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        guard
            let enumerator = fm.enumerator(
                at: base, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) || enumerator.level >= maxDepth {
                    enumerator.skipDescendants()
                }
                continue
            }
            let ext = url.pathExtension.lowercased()
            if ext == "html" || ext == "htm" { found.append(url) }
        }
        return Array(found.sorted { $0.path < $1.path }.prefix(limit))
    }
}
