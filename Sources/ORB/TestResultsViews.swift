import AppKit
import ORBCore
import ORBDesign
import SwiftUI

/// "Open in browser" buttons for a test project's HTML files. The folder is
/// scanned once per path, off the main actor (bounded depth, hidden and
/// package/build folders skipped) — never in the view body.
struct ProjectHTMLButtons: View {
    let projectPath: String
    let accent: Color
    let controlRadius: CGFloat
    @State private var files: [URL] = []

    var body: some View {
        Group {
            if !files.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("OPEN IN BROWSER")
                        .orbFont(size: 11, weight: .bold)
                        .foregroundStyle(.secondary)
                    ForEach(files, id: \.self) { file in
                        Button {
                            NSWorkspace.shared.open(file)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "safari.fill")
                                Text(relativeName(file)).lineLimit(1)
                            }
                            .orbFont(size: 11, weight: .medium)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(accent.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: controlRadius))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .task(id: projectPath) {
            let root = URL(fileURLWithPath: projectPath, isDirectory: true)
            files = await Task.detached(priority: .utility) { ProjectHTMLFinder.find(in: root) }.value
        }
    }

    private func relativeName(_ url: URL) -> String {
        let base = URL(fileURLWithPath: projectPath).standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let path = url.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent
    }
}

/// Experiment records have wall times, not the saved result's approval-adjusted latency.
struct ModelLeaderboardView: View {
    let rows: [ModelLeaderboardRow]

    var body: some View {
        if rows.isEmpty {
            Text("No recorded runs for this mode.").orbFont(.caption).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("Ordered by confidence-adjusted check pass rate, not answer quality. Unverified runs are not passes. Cancellations are excluded.")
                    .orbFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.modelID).orbFont(.body, weight: .medium).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Text(row.passRate.formatted(.percent.precision(.fractionLength(0))) + " passed")
                                .orbFont(.footnote, weight: .semibold).monospacedDigit()
                        }
                        Text(
                            "\(row.runs) runs · \(row.passed) passed · \(row.unverified) unverified · \(row.runs - row.passed - row.unverified) failed or stopped"
                        )
                        let wall = row.medianLatency > 0 ? row.medianLatency.formatted(.number.precision(.significantDigits(1...3))) + " s" : "—"
                        Text("Median wall time \(wall) · Known spend \(spend(row))")
                    }
                    .orbFont(.caption).monospacedDigit().accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func spend(_ row: ModelLeaderboardRow) -> String {
        if row.unknownCostRuns == row.runs { return "—" }
        let amount = TestResultsTable.costText(row.knownCost, zeroAsDash: false)
        return row.unknownCostRuns > 0 ? "≥ \(amount) · \(row.unknownCostRuns) incomplete" : amount
    }
}

struct TestRunMeasurements: View {
    let result: TestRunResult

    var body: some View {
        FlowLayout(spacing: 10) {
            Label("Latency " + TestResultsTable.latencyText(result.latencyMs), systemImage: "clock")
                .help(TestResultsTable.latencyHelp(result))
            Label("First token " + TestResultsTable.ttftText(result.ttftMs), systemImage: "bolt")
            Label("Speed " + TestResultsTable.throughputText(result.tokensPerSec), systemImage: "speedometer")
            Label(result.totalTokens > 0 ? "\(result.totalTokens.formatted()) tokens" : "Tokens —", systemImage: "text.word.spacing")
            Label("Reported " + TestResultsTable.costText(result.cost), systemImage: "dollarsign.circle")
        }
        .orbFont(.caption, weight: .medium).monospacedDigit().foregroundStyle(.secondary)
        Text("— means unavailable or zero/unreported cost. Spend may be partial.")
            .orbFont(.caption).foregroundStyle(.secondary)
    }
}

/// Show latest attempts, including explicit stop states. Legacy CompareCell
/// drops the stop reason and can treat an unreported cost as the cheapest.
struct TestResultsMatrix: View {
    let results: [TestRunResult]

    var body: some View {
        let models = Set(results.map(\.modelId)).sorted()
        let groups = Dictionary(grouping: results, by: \.scenarioId)
        let scenarios = groups.values.compactMap { $0.first }.sorted { $0.scenarioTitle < $1.scenarioTitle }
        if models.count < 2 {
            Text("Run a scenario on two models to compare them.").orbFont(.footnote).foregroundStyle(.secondary)
        } else {
            Text("Latest loaded run per scenario and model. Highlights compare reported values from passing runs only.")
                .orbFont(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        Text("Scenario").frame(width: 156, alignment: .leading)
                        ForEach(models, id: \.self) { model in
                            Text(model).frame(width: 180, alignment: .leading)
                        }
                    }
                    .orbFont(.footnote, weight: .semibold)
                    ForEach(scenarios) { scenario in
                        matrixRow(scenario, rows: groups[scenario.scenarioId] ?? [], models: models)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)
            }
        }
    }

    private func matrixRow(_ scenario: TestRunResult, rows: [TestRunResult], models: [String]) -> some View {
        let highlights = ScenarioComparison.Highlights(rows: rows, scenarioID: scenario.scenarioId)
        return HStack(alignment: .top) {
            Text(scenario.scenarioTitle).frame(width: 156, alignment: .leading)
            ForEach(models, id: \.self) { model in
                VStack(alignment: .leading, spacing: 3) {
                    if let cell = highlights.cells[model] {
                        TestOutcomeLabel(result: cell)
                        Text("\(TestResultsTable.latencyText(cell.latencyMs)) · \(TestResultsTable.costText(cell.cost))").monospacedDigit()
                        if cell.success, cell.latencyMs == highlights.latencyMs { Text("Fastest measured") }
                        if cell.success, cell.cost == highlights.cost { Text("Lowest reported spend") }
                    } else {
                        Text("No loaded run").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 180, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .orbFont(.caption)
    }
}

// MARK: - Side-by-side outputs (TESTS-11)

/// The latest output of each model on one scenario, as scrolling columns.
struct ScenarioComparisonView: View {
    let results: [TestRunResult]
    var accent: Color = ORBTheme.accent
    @State private var copiedID: UUID?

    var body: some View {
        if results.count < 2 {
            Text("Run this test on at least two models (Compare Models…) to read their answers side by side.")
                .font(ORBFont.caption).foregroundStyle(.secondary)
        } else {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(results) { column($0) }
                }
                .padding(2)
            }
        }
    }

    private func column(_ r: TestRunResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(r.modelId).orbFont(.headline).fixedSize(horizontal: false, vertical: true)
            HStack {
                TestOutcomeLabel(result: r)
                Spacer()
                Text(TestResultsTable.whenText(r.timestamp)).orbFont(.caption).foregroundStyle(.secondary)
            }
            TestRunMeasurements(result: r)
            if !r.response.isEmpty, let error = r.errorMessage {
                Text(error).orbFont(.caption).foregroundStyle(TestRunOutcome.of(r).tone)
            }
            ScrollView {
                Group {
                    if r.response.isEmpty {
                        Text(r.errorMessage ?? "No response.").font(ORBFont.footnote).foregroundStyle(.secondary)
                    } else {
                        MarkdownText(content: r.response, accent: accent)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .frame(height: 320)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(r.response, forType: .string)
                copiedID = r.id
            } label: {
                Label(copiedID == r.id ? "Copied" : "Copy", systemImage: copiedID == r.id ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless).font(ORBFont.caption)
            .disabled(r.response.isEmpty)
        }
        .padding(10)
        .frame(width: 300, alignment: .topLeading)
        .background(.orbSurface(0.03), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(.orbSurface(0.06), lineWidth: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(r.modelId), \(TestRunOutcome.of(r).rawValue)")
    }
}
