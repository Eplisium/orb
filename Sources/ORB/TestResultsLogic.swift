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
                "Every automatic check for this run succeeded. For project builds that means the expected files exist; their contents and builds are not verified. Text probes pass only when exact checks cover the whole rubric."
        case .unverified: return "The model answered, but the scenario's rubric was not graded. Read the response yourself."
        case .failed: return "A check failed, the run errored, or it was cancelled or truncated."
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
        switch of(result) {
        case .passed: return result.outputPath == nil ? "Exact Checks Passed" : "Expected Files Present"
        case .unverified: return "Text Response — Needs Review"
        case .failed: return TestResultsTable.isCancelled(result) ? "Cancelled" : "Test Failed"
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
        guard let ms else { return "—" }
        return ms < 1_000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1_000)
    }

    static func throughputText(_ tokensPerSec: Double?) -> String {
        guard let tokensPerSec, tokensPerSec.isFinite, tokensPerSec > 0 else { return "—" }
        return tokensPerSec >= 100 ? "\(Int(tokensPerSec.rounded())) tok/s" : String(format: "%.1f tok/s", tokensPerSec)
    }

    /// Exact latency plus streaming speed. The table has no room for more
    /// fixed columns at 960 pt, so TTFT and throughput live here, in the
    /// detail metrics, the side-by-side view and the CSV.
    static func latencyHelp(_ r: TestRunResult) -> String {
        var text = "\(r.latencyMs.formatted()) ms, excluding time waiting on approvals"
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
            case .verdict: return Double(TestVerdictKind.of(r).rank)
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
        var text: String { (isLowerBound ? "≥ " : "") + TestResultsTable.costText(amount, zeroAsDash: false) }
    }

    /// A zero cost means "unreported", so any zero makes the total a floor.
    static func totalCost(_ rows: [TestRunResult]) -> Total {
        Total(amount: rows.reduce(0) { $0 + $1.cost }, isLowerBound: rows.contains { $0.cost <= 0 })
    }

    static func costText(_ value: Double, zeroAsDash: Bool = true) -> String {
        if value <= 0 { return zeroAsDash ? "—" : "$0.00" }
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
    @State private var verdict: TestVerdictKind?

    private var rows: [TestRunResult] {
        TestResultsTable.sorted(TestResultsTable.filter(results, verdict: verdict), by: field, ascending: ascending)
    }

    var body: some View {
        // Filtered and sorted once per render.
        let rows = self.rows
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("RESULTS").font(ORBFont.caption.weight(.bold)).foregroundStyle(.secondary)
                Text(TestResultsTable.summary(results)).font(ORBFont.caption).foregroundStyle(.secondary)
                Spacer()
                Text("Spend " + TestResultsTable.totalCost(results).text)
                    .font(ORBFont.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help("A dash means the provider reported no cost, so the total is a lower bound.")
                Picker("Show", selection: $verdict) {
                    Text("All").tag(TestVerdictKind?.none)
                    ForEach(TestVerdictKind.allCases, id: \.self) { Text($0.label).tag(TestVerdictKind?.some($0)) }
                }
                .pickerStyle(.menu).fixedSize()
            }
            header
            // Lazy: the overview scrolls, and "Show all" can hold thousands
            // of rows. Same spacing and width as the enclosing stack.
            if !rows.isEmpty {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { r in
                        row(r)
                    }
                }
            }
            DisclosureGroup("What do these results mean?") { TestVerdictLegend().padding(.top, 6) }
                .font(ORBFont.footnote)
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
        Button {
            onOpen(r)
        } label: {
            HStack(spacing: 8) {
                Text(r.scenarioTitle).lineLimit(1).resultsColumn(.scenario)
                Text(shortModelName(r.modelId)).lineLimit(1).resultsColumn(.model)
                TestVerdictPill(kind: .of(r)).resultsColumn(.verdict)
                Text(TestResultsTable.costText(r.cost)).monospacedDigit().lineLimit(1).resultsColumn(.cost)
                Text(TestResultsTable.latencyText(r.latencyMs)).monospacedDigit().lineLimit(1).resultsColumn(.latency)
                    .help(TestResultsTable.latencyHelp(r))
                Text(r.totalTokens.formatted(.number.notation(.compactName))).monospacedDigit().lineLimit(1)
                    .resultsColumn(.tokens)
                    .help("\(r.totalTokens.formatted()) tokens")
                Text(TestResultsTable.whenText(r.timestamp)).lineLimit(1).resultsColumn(.when)
                    .help(r.timestamp.formatted(date: .complete, time: .shortened))
                if let onRerun {
                    Button {
                        onRerun(r)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Rerun this scenario with this model")
                    .accessibilityLabel("Rerun \(r.scenarioTitle) with \(shortModelName(r.modelId))")
                }
            }
            .font(ORBFont.footnote)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.orbSurface(0.03), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(TestVerdictKind.of(r).explanation)
        .contextMenu {
            if let onRerun {
                Button("Rerun") { onRerun(r) }
                Divider()
            }
            Button("Delete Result", role: .destructive) { onDelete(r) }
        }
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
