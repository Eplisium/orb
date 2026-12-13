import Charts
import ORBCore
import ORBDesign
import SwiftUI

extension TestRunOutcome {
    var symbol: String {
        switch self {
        case .passed: TestVerdictKind.passed.symbol
        case .unverified: TestVerdictKind.unverified.symbol
        case .failed: TestVerdictKind.failed.symbol
        case .partial: "circle.lefthalf.filled"
        case .cancelled: "stop.circle"
        }
    }

    var tone: Color {
        switch self {
        case .passed: ORBTheme.success
        case .unverified: ORBTheme.warning
        case .failed: ORBTheme.danger
        case .partial: .indigo
        case .cancelled: .secondary
        }
    }
}

struct TestOutcomeLabel: View {
    let result: TestRunResult

    var body: some View {
        let outcome = TestRunOutcome.of(result)
        Label(outcome.rawValue, systemImage: outcome.symbol)
            .orbFont(.caption, weight: .semibold)
            .foregroundStyle(outcome.tone)
            .fixedSize()
            .help(TestVerdictKind.headline(result))
    }
}

/// Aligned horizontal small multiples. Each plot uses the same zero-based
/// domain and width; labels live outside Charts so long IDs can wrap.
struct TestResultsDashboard: View {
    let results: [TestRunResult]
    var initialMetric: Metric = .results
    @State private var selection: Metric?
    @State private var expanded = false

    enum Metric: String, CaseIterable {
        case results = "Results"
        case latency = "Latency"
        case firstToken = "First token"
        case throughput = "Throughput"
        case cost = "Cost"

        var explanation: String {
            switch self {
            case .results:
                return "Passed means automatic checks only. Unverified answers need review. Partial runs stopped at a limit."
            case .latency:
                return "Median run time excluding approval waits. Only passed and unverified runs with recorded latency."
            case .firstToken:
                return "Median time to the first streamed token, including reasoning. Measured on passed and unverified text runs."
            case .throughput:
                return "Median completion tokens per second after the first token. Measured on passed and unverified text runs."
            case .cost:
                return "Reported USD subtotals for all attempts, including failures and stops. Missing charges may raise the total."
            }
        }

        func measurement(_ model: TestModelMetrics) -> TestModelMetrics.Measurement? {
            switch self {
            case .results: nil
            case .latency: model.latency
            case .firstToken: model.firstToken
            case .throughput: model.throughput
            case .cost: model.spend
            }
        }

        func display(_ value: Double) -> String {
            switch self {
            case .results: return value.formatted()
            case .latency, .firstToken:
                if value < 1_000 { return value.formatted(.number.precision(.fractionLength(0...1))) + " ms" }
                return (value / 1_000).formatted(.number.precision(.fractionLength(1...2))) + " s"
            case .throughput: return TestResultsTable.throughputText(value)
            case .cost: return TestResultsTable.costText(value)
            }
        }
    }

    private var metric: Metric { selection ?? initialMetric }

    var body: some View {
        let models = TestModelMetrics.grouped(results)
        let maximum = models.compactMap { model -> Double? in
            metric == .results ? Double(model.runs) : metric.measurement(model)?.value
        }.max()
        ORBCard {
            HStack {
                Text("Model comparison").orbFont(.headline)
                Spacer()
                Text("\(results.count) runs · \(models.count) models").orbFont(.caption).foregroundStyle(.secondary)
            }
            FlowLayout(spacing: 12) {
                ForEach(TestRunOutcome.allCases, id: \.self) { outcome in
                    let count = models.reduce(0) { $0 + ($1.counts[outcome] ?? 0) }
                    if count > 0 || outcome == .passed || outcome == .failed {
                        Label("\(count) \(outcome.rawValue)", systemImage: outcome.symbol)
                            .orbFont(.footnote, weight: .semibold).monospacedDigit()
                            .foregroundStyle(count > 0 ? outcome.tone : Color.secondary)
                    }
                }
            }
            ViewThatFits(in: .horizontal) {
                metricPicker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                metricPicker.pickerStyle(.menu)
            }
            Text(metric.explanation).orbFont(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            if let maximum {
                ForEach(models.prefix(expanded ? models.count : 6)) { model in
                    plot(model, maximum: maximum > 0 ? maximum : 1)
                }
                if models.count > 6 {
                    Button(expanded ? "Show fewer models" : "Show all \(models.count) models") { expanded.toggle() }
                        .buttonStyle(.link)
                }
            } else {
                Label("No measurements for these runs", systemImage: "chart.bar")
                    .orbFont(.body).foregroundStyle(.secondary).padding(.vertical, 12)
            }
        }
    }

    private var metricPicker: some View {
        Picker("Compare by", selection: Binding(get: { metric }, set: { selection = $0 })) {
            ForEach(Metric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden()
    }

    private func plot(_ model: TestModelMetrics, maximum: Double) -> some View {
        let sample = metric.measurement(model)
        let outcomes = TestRunOutcome.allCases.filter { model.counts[$0] != nil }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.id).orbFont(.body, weight: .medium).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let sample {
                    if let value = sample.value {
                        Text((metric == .cost && sample.samples < model.runs ? "≥ " : "") + metric.display(value))
                            .orbFont(.headline).monospacedDigit()
                        Text("\(sample.samples)/\(model.runs) runs").orbFont(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(metric == .cost ? "Zero or unreported" : "Not measured").orbFont(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Text("\(model.runs) runs").orbFont(.footnote, weight: .medium).monospacedDigit()
                }
            }
            if sample == nil || sample?.value != nil {
                Chart {
                    if let value = sample?.value {
                        BarMark(x: .value(metric.rawValue, value), y: .value("Model", model.id))
                            .foregroundStyle(PlaygroundTheme.testAccent)
                    } else {
                        ForEach(outcomes, id: \.self) { outcome in
                            BarMark(x: .value("Runs", Double(model.counts[outcome] ?? 0)), y: .value("Model", model.id))
                                .foregroundStyle(outcome.tone)
                        }
                    }
                }
                .chartXScale(domain: 0...maximum)
                .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
                .frame(height: 12)
                .background(.orbSurface(0.04), in: RoundedRectangle(cornerRadius: 3))
                .accessibilityHidden(true)
            }
            if metric == .results {
                FlowLayout(spacing: 10) {
                    ForEach(outcomes, id: \.self) { outcome in
                        Label("\(model.counts[outcome] ?? 0) \(outcome.rawValue)", systemImage: outcome.symbol)
                            .foregroundStyle(outcome.tone)
                    }
                }
                .orbFont(.caption, weight: .medium)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
