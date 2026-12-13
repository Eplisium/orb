import ORBCore
import ORBDesign
import SwiftUI
import Synchronization

// MARK: - Test Suite results (Phase 6)

enum TestVerdictKind: String, CaseIterable, Sendable {
    case passed, unverified, failed

    static func of(_ result: TestRunResult) -> TestVerdictKind {
        if result.success { return .passed }
        return result.errorMessage == TestRunner.unverifiedMessage ? .unverified : .failed
    }

    var label: String {
        switch self {
        case .passed: return "Passed"
        case .unverified: return "Unverified"
        case .failed: return "Failed"
        }
    }

    var symbol: String {
        switch self {
        case .passed: return "checkmark.circle.fill"
        case .unverified: return "questionmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    var tone: Color {
        switch self {
        case .passed: return ORBTheme.success
        case .unverified: return ORBTheme.warning
        case .failed: return ORBTheme.danger
        }
    }

    var explanation: String {
        switch self {
        case .passed:
            return
                "Automatic checks passed. For projects, file evidence is checked; correctness and builds are not verified. Text probes can pass defined response checks."
        case .unverified: return "The model answered, but the scenario's rubric was not graded. Read the response yourself."
        case .failed:
            return "A check failed or the run errored. Partial (limit reached) and cancelled attempts are listed separately here; both export as failed."
        }
    }

    /// Sort rank: passed first, failed last.
    var rank: Int {
        switch self {
        case .passed: return 0
        case .unverified: return 1
        case .failed: return 2
        }
    }

    /// Short label for detail headers and per-model lists, scoped to what was checked.
    static func headline(_ result: TestRunResult) -> String {
        switch TestRunOutcome.of(result) {
        case .passed: return result.outputPath == nil ? "Response Checks Passed" : "File Checks Passed"
        case .unverified: return "Text Response — Needs Review"
        case .failed: return "Test Failed"
        case .partial: return "Partial Run — Stopped at a Limit"
        case .cancelled: return "Cancelled"
        }
    }

    static let legendFootnote = "Unverified results are not graded and need your review: a response arrived, but nothing confirmed it is correct."
}

/// Scenario-card badges (TESTS-6): "Built" only for a passing project run.
enum ScenarioCardBadge {
    static func showsBuilt(_ result: TestRunResult?) -> Bool {
        guard let result, result.outputPath != nil else { return false }
        return TestVerdictKind.of(result) == .passed
    }
}

/// Side-by-side output comparison for one scenario (TESTS-11).
enum ScenarioComparison {
    struct Highlights {
        let cells: [String: TestRunResult]
        let latencyMs: Int?
        let cost: Double?

        init(rows: [TestRunResult], scenarioID: String) {
            let latest = ScenarioComparison.latestPerModel(rows, scenarioID: scenarioID, limit: rows.count)
            cells = Dictionary(uniqueKeysWithValues: latest.map { ($0.modelId, $0) })
            let passed = latest.filter(\.success)
            let latencies = passed.map(\.latencyMs).filter { $0 > 0 }
            let costs = passed.compactMap { TestModelMetrics.positive($0.cost) }
            latencyMs = latencies.count > 1 ? latencies.min() : nil
            cost = costs.count > 1 ? costs.min() : nil
        }
    }

    /// The newest result per model for `scenarioID`, newest first, capped.
    static func latestPerModel(
        _ results: [TestRunResult], scenarioID: String,
        limit: Int = TestBatchSelection.maximumModels
    ) -> [TestRunResult] {
        var seen = Set<String>()
        return Array(
            results.filter { $0.scenarioId == scenarioID }
                .enumerated()
                .sorted { $0.element.timestamp != $1.element.timestamp ? $0.element.timestamp > $1.element.timestamp : $0.offset < $1.offset }
                .map(\.element)
                .filter { seen.insert($0.modelId).inserted }
                .prefix(limit))
    }
}

enum TestResultsTable {
    static let cancelledMessage = "Cancelled by user"

    static func isCancelled(_ result: TestRunResult) -> Bool { result.errorMessage == cancelledMessage }

    static func ttftText(_ ms: Int?) -> String {
        guard let ms, ms >= 0 else { return "—" }
        return ms < 1_000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1_000)
    }

    static func throughputText(_ tokensPerSec: Double?) -> String {
        guard let tokensPerSec, tokensPerSec.isFinite, tokensPerSec > 0 else { return "—" }
        if tokensPerSec < 0.1 { return "<0.1 tok/s" }
        return String(format: tokensPerSec >= 100 ? "%.0f tok/s" : "%.1f tok/s", tokensPerSec)
    }

    /// Exact latency plus streaming speed. The table has no room for more
    /// fixed columns at 960 pt, so TTFT and throughput live here, in the
    /// detail metrics, the side-by-side view and the CSV.
    static func latencyHelp(_ r: TestRunResult) -> String {
        var text = r.latencyMs > 0 ? "\(r.latencyMs.formatted()) ms, excluding time waiting on approvals" : "Run latency not measured"
        if r.ttftMs != nil || r.tokensPerSec != nil {
            text += " · first token \(ttftText(r.ttftMs)) · \(throughputText(r.tokensPerSec))"
        }
        return text
    }

    enum Field: String, CaseIterable, Identifiable {
        case scenario, model, verdict, cost, latency, tokens, when
        var id: String { rawValue }
        var title: String {
            switch self {
            case .scenario: return "Scenario"
            case .model: return "Model"
            case .verdict: return "Result"
            case .cost: return "Cost"
            case .latency: return "Latency"
            case .tokens: return "Tokens"
            case .when: return "When"
            }
        }

        /// Fixed column width in points; `nil` columns share the remaining space. Equal flexible shares
        /// squeezed badges and numbers into 3-line wraps ("Pa/ss/ed", "1,894,55/6 ms") at 960pt.
        var fixedWidth: CGFloat? {
            switch self {
            case .scenario, .model: return nil
            case .verdict: return 104
            case .cost: return 64
            case .latency: return 66
            case .tokens: return 58
            case .when: return 70
            }
        }
    }

    static func latencyText(_ ms: Int) -> String {
        guard ms > 0 else { return "—" }
        if ms < 1_000 { return "\(ms) ms" }
        if ms < 60_000 { return String(format: "%.1f s", Double(ms) / 1_000) }
        let seconds = ms / 1_000
        if seconds < 3_600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3_600)h \((seconds % 3_600) / 60)m"
    }

    static func whenText(
        _ date: Date, now: Date = Date(), calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let style: WhenStyle
        if calendar.isDate(date, inSameDayAs: now) {
            style = .time
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            style = .monthDay
        } else {
            style = .numericDate
        }
        return whenFormatter(style, calendar: calendar, locale: locale).string(from: date)
    }

    enum WhenStyle: Hashable { case time, monthDay, numericDate }

    private struct WhenFormatterKey: Hashable {
        let style: WhenStyle
        let calendar: Calendar
        let locale: Locale
    }

    private static let whenFormatters = Mutex<[WhenFormatterKey: DateFormatter]>([:])

    /// One configured formatter per style, calendar and locale: building a
    /// `DateFormatter` costs far more than using one, and the table asks for
    /// every row. A formatter is never changed after it is stored.
    static func whenFormatter(_ style: WhenStyle, calendar: Calendar, locale: Locale) -> DateFormatter {
        let key = WhenFormatterKey(style: style, calendar: calendar, locale: locale)
        return whenFormatters.withLock { cache in
            if let formatter = cache[key] { return formatter }
            let f = DateFormatter()
            f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = locale
            switch style {
            case .time: f.dateFormat = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: locale)
            case .monthDay: f.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMd", options: 0, locale: locale)
            case .numericDate: f.dateStyle = .short; f.timeStyle = .none
            }
            // Calendars and locales are few in practice; never grow unbounded.
            if cache.count >= 24 { cache.removeAll() }
            cache[key] = f
            return f
        }
    }

    /// Stable: rows with equal keys keep their input order in both directions.
    static func sorted(_ rows: [TestRunResult], by field: Field, ascending: Bool) -> [TestRunResult] {
        func key(_ r: TestRunResult) -> Double {
            switch field {
            case .cost: return r.cost
            case .latency: return Double(r.latencyMs)
            case .tokens: return Double(r.totalTokens)
            case .when: return r.timestamp.timeIntervalSince1970
            case .verdict:
                switch TestRunOutcome.of(r) {
                case .partial: return 3
                case .cancelled: return 4
                default: return Double(TestVerdictKind.of(r).rank)
                }
            case .scenario, .model: return 0
            }
        }
        func text(_ r: TestRunResult) -> String { field == .scenario ? r.scenarioTitle : r.modelId }
        let indexed = rows.enumerated().map { ($0.offset, $0.element) }
        let ordered = indexed.sorted { lhs, rhs in
            let (li, l) = lhs, (ri, r) = rhs
            let cmp: ComparisonResult
            if field == .scenario || field == .model {
                cmp = text(l).localizedCaseInsensitiveCompare(text(r))
            } else {
                let a = key(l), b = key(r)
                cmp = a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
            }
            if cmp == .orderedSame { return li < ri }
            return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
        }
        return ordered.map(\.1)
    }

    static func counts(_ rows: [TestRunResult]) -> [TestVerdictKind: Int] {
        rows.reduce(into: [:]) { $0[TestVerdictKind.of($1), default: 0] += 1 }
    }

    static func filter(_ rows: [TestRunResult], verdict: TestVerdictKind?) -> [TestRunResult] {
        guard let verdict else { return rows }
        return rows.filter { TestVerdictKind.of($0) == verdict }
    }

    static func summary(_ rows: [TestRunResult]) -> String {
        guard !rows.isEmpty else { return "No results yet" }
        let c = counts(rows)
        return TestVerdictKind.allCases.map { "\(c[$0] ?? 0) \($0.label.lowercased())" }.joined(separator: " · ")
    }

    struct Total: Equatable {
        let amount: Double
        let isLowerBound: Bool
        var text: String { amount > 0 && amount.isFinite ? (isLowerBound ? "≥ " : "") + TestResultsTable.costText(amount) : "—" }
    }

    /// A zero cost means "unreported", so any zero makes the total a floor.
    static func totalCost(_ rows: [TestRunResult]) -> Total {
        let costs = rows.compactMap { TestModelMetrics.positive($0.cost) }
        return Total(amount: costs.reduce(0, +), isLowerBound: costs.count < rows.count)
    }

    static func costText(_ value: Double, zeroAsDash: Bool = true) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        if value == 0 { return zeroAsDash ? "—" : "$0.00" }
        if value < 0.0001 { return String(format: "$%.3g", value) }
        return value < 0.01 ? String(format: "$%.4f", value) : String(format: "$%.2f", value)
    }
}

struct TestVerdictPill: View {
    let kind: TestVerdictKind

    var body: some View {
        Label(kind.label, systemImage: kind.symbol)
            .font(ORBFont.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(kind.tone)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(kind.tone.opacity(ORBPalette.subtleFillAlpha), in: Capsule())
            .accessibilityElement(children: .combine)
    }
}

struct TestVerdictLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(TestVerdictKind.allCases, id: \.self) { kind in
                HStack(alignment: .top, spacing: 8) {
                    TestVerdictPill(kind: kind)
                    Text(kind.explanation).font(ORBFont.caption).foregroundStyle(.secondary)
                }
            }
            Text(TestVerdictKind.legendFootnote).font(ORBFont.caption.weight(.medium))
        }
    }
}

/// Sortable results table with a verdict filter. Selecting a row reopens the scenario.
struct TestResultsTableView: View {
    let results: [TestRunResult]
    let onOpen: (TestRunResult) -> Void
    let onDelete: (TestRunResult) -> Void
    var onRerun: ((TestRunResult) -> Void)? = nil
    @State private var field: TestResultsTable.Field = .when
    @State private var ascending = false
    @State private var verdict: TestRunOutcome?
    @State private var compact = true
    @Environment(\.orbTextScale) private var scale

    private var rows: [TestRunResult] {
        let filtered = verdict.map { selected in results.filter { TestRunOutcome.of($0) == selected } } ?? results
        return TestResultsTable.sorted(filtered, by: field, ascending: ascending)
    }

    var body: some View {
        let rows = self.rows
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Run history").orbFont(.headline)
                Spacer()
                Picker("Show", selection: $verdict) {
                    Text("All results").tag(TestRunOutcome?.none)
                    ForEach(TestRunOutcome.allCases, id: \.self) { Text($0.rawValue).tag(TestRunOutcome?.some($0)) }
                }
                .pickerStyle(.menu).fixedSize()
            }
            if compact || scale > 1 {
                HStack {
                    Picker("Sort by", selection: $field) {
                        ForEach(TestResultsTable.Field.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.menu).fixedSize()
                    Button {
                        ascending.toggle()
                    } label: {
                        Label(ascending ? "Ascending" : "Descending", systemImage: ascending ? "arrow.up" : "arrow.down")
                    }
                }
            } else {
                header
            }
            if rows.isEmpty {
                Text("No matching runs.").orbFont(.footnote).foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(rows) { row($0) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < 730
        } action: { narrow in
            compact = narrow
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ForEach(TestResultsTable.Field.allCases) { f in
                Button {
                    if field == f { ascending.toggle() } else { field = f; ascending = (f == .scenario || f == .model) }
                } label: {
                    HStack(spacing: 2) {
                        Text(f.title)
                        if field == f { Image(systemName: ascending ? "chevron.up" : "chevron.down").orbFont(size: 11) }
                    }
                    .font(ORBFont.caption.weight(.semibold))
                    .lineLimit(1)
                    .resultsColumn(f)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sort by \(f.title)")
                .accessibilityValue(field == f ? (ascending ? "ascending" : "descending") : "")
            }
            // Keep header columns aligned with rows that carry a trailing rerun button.
            if onRerun != nil { Color.clear.frame(width: 16, height: 1).accessibilityHidden(true) }
        }
        .padding(.horizontal, 10)
        .foregroundStyle(.secondary)
    }

    private func row(_ r: TestRunResult) -> some View {
        HStack(spacing: 8) {
            Button {
                onOpen(r)
            } label: {
                Group {
                    if compact || scale > 1 {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(r.scenarioTitle).orbFont(.body, weight: .semibold)
                                Spacer(minLength: 4)
                                TestOutcomeLabel(result: r)
                            }
                            Text(r.modelId).orbFont(.footnote)
                            Text(
                                "\(TestResultsTable.costText(r.cost)) · \(TestResultsTable.latencyText(r.latencyMs)) · \(tokenText(r)) tokens · \(TestResultsTable.whenText(r.timestamp))"
                            )
                            .orbFont(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text(r.scenarioTitle).resultsColumn(.scenario)
                            Text(r.modelId).resultsColumn(.model)
                            TestOutcomeLabel(result: r).resultsColumn(.verdict)
                            Text(TestResultsTable.costText(r.cost)).monospacedDigit().resultsColumn(.cost)
                            Text(TestResultsTable.latencyText(r.latencyMs)).monospacedDigit().resultsColumn(.latency)
                                .help(TestResultsTable.latencyHelp(r))
                            Text(tokenText(r)).monospacedDigit().resultsColumn(.tokens)
                            Text(TestResultsTable.whenText(r.timestamp)).resultsColumn(.when)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(r.timestamp.formatted()) · \(TestVerdictKind.headline(r)) · \(TestResultsTable.latencyHelp(r))")
            if let onRerun {
                Button {
                    onRerun(r)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .frame(width: 16)
                .buttonStyle(.borderless)
                .help("Rerun this scenario with this model")
                .accessibilityLabel("Rerun \(r.scenarioTitle) with \(r.modelId)")
            }
        }
        .orbFont(.footnote)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.orbSurface(0.03), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            if let onRerun {
                Button("Rerun") { onRerun(r) }
                Divider()
            }
            Button("Delete Result", role: .destructive) { onDelete(r) }
        }
    }

    private func tokenText(_ r: TestRunResult) -> String {
        r.totalTokens > 0 ? r.totalTokens.formatted(.number.notation(.compactName)) : "—"
    }
}

// MARK: - Spend ceiling progress

struct CostCeilingProgress: Equatable {
    enum State: CaseIterable, Equatable {
        case ok, near, reached

        var symbol: String {
            switch self {
            case .ok: return "gauge.with.dots.needle.33percent"
            case .near: return "exclamationmark.triangle"
            case .reached: return "octagon"
            }
        }

        var label: String {
            switch self {
            case .ok: return "Within limit"
            case .near: return "Close to limit"
            case .reached: return "Limit reached"
            }
        }
    }

    let spent: Double
    let ceiling: Double?
    var unreportedRuns = 0

    private var validCeiling: Double? {
        guard let ceiling, ceiling.isFinite, ceiling > 0 else { return nil }
        return ceiling
    }

    var fraction: Double? { validCeiling.map { min(max(spent / $0, 0), 1) } }

    var state: State {
        guard let c = validCeiling else { return .ok }
        if spent >= c { return .reached }
        return spent / c >= 0.8 ? .near : .ok
    }

    var text: String {
        guard let c = validCeiling else { return "No spend limit" }
        let floor = unreportedRuns > 0 ? "≥ " : ""
        var line = "\(floor)\(Self.money(spent)) of \(Self.money(c)) limit"
        if spent > c { line += " (over: the turn in flight can exceed the limit)" }
        return line
    }

    /// Limits are small, so amounts under ten cents keep four decimals.
    private static func money(_ v: Double) -> String {
        v > 0 && v < 0.1 ? String(format: "$%.4f", v) : String(format: "$%.2f", v)
    }

    var accessibilityValue: String {
        guard let f = fraction else { return "No spend limit" }
        return "\(Int((f * 100).rounded())) percent of the spend limit"
    }
}

struct CostCeilingBar: View {
    let progress: CostCeilingProgress

    var body: some View {
        if let fraction = progress.fraction {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label(progress.state.label, systemImage: progress.state.symbol)
                        .font(ORBFont.caption.weight(.semibold))
                    Text(progress.text).font(ORBFont.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: fraction)
                    .tint(progress.state == .ok ? ORBTheme.accent : (progress.state == .near ? ORBTheme.warning : ORBTheme.danger))
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Spend limit")
            .accessibilityValue(progress.accessibilityValue)
        }
    }
}

extension View {
    /// Lays a results cell out at its column's fixed width, or flexible for scenario/model.
    @ViewBuilder fileprivate func resultsColumn(_ field: TestResultsTable.Field) -> some View {
        if let width = field.fixedWidth {
            frame(width: width, alignment: .leading)
        } else {
            frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)
        }
    }
}
