import Charts
import ORBCore
import ORBDesign
import SwiftUI

/// Shared local calendar windows for creation history and usage.
enum HistoryRange: String, CaseIterable, Identifiable {
    case today = "Today"
    case week = "7 Days"
    case month = "30 Days"
    case allTime = "All Time"
    var id: String { rawValue }
    /// Calendar days the range covers, today included; nil for all time.
    var days: Int? {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .allTime: return nil
        }
    }

    /// Start of the first calendar day in the range, so the totals, the
    /// day list and the chart all cover the same days.
    func start(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        days.map { UsageSeries.windowStart(days: $0, endingAt: now, calendar: calendar) }
    }
}

/// A missing provider price is not a free request. Shares are of reported spend only.
struct UsageSpend {
    let cost: Double
    let requests: Int
    let unpriced: Int

    private var hasPrice: Bool { requests > unpriced && cost.isFinite && cost >= 0 }

    var label: String {
        guard hasPrice else { return ORBMoney.unknown }
        return (unpriced > 0 ? "≥ " : "") + ORBMoney.format(cost)
    }

    func share(of total: Double) -> Int? {
        guard hasPrice, total.isFinite, total > 0 else { return nil }
        return Int((min(cost / total, 1) * 100).rounded())
    }
}

/// Settings → Usage & Credits: saved spend, requests, and tokens from the local ledger,
/// plus observable pending-write failures and an explicit retry action.
struct UsageSettingsView: View {
    private var ledger = UsageLedger.shared
    @State private var range: Range = .allTime
    @State private var features: [UsageBucket] = []
    @State private var models: [UsageBucket] = []
    @State private var days: [UsageBucket] = []
    @State private var months: [UsageBucket] = []
    @State private var firstDate: Date?
    @State private var hoveredDay: Date?

    @State private var expanded: Set<String> = []
    @State private var asOf = Date()

    let accent: Color

    typealias Range = HistoryRange

    private var totalCost: Double { features.reduce(0) { $0 + $1.cost } }
    private var totalRequests: Int { features.reduce(0) { $0 + $1.requests } }
    private var totalTokens: Int { features.reduce(0) { $0 + $1.tokens } }
    private var unpriced: Int { features.reduce(0) { $0 + $1.unpricedRequests } }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SettingsSectionHeader(
                Self.title, symbol: "internaldrive",
                subtitle: Self.subtitle(firstDate: firstDate))
            Picker("Local usage range", selection: $range) {
                ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityLabel("Local usage range")

            if !features.isEmpty {
                let spend = UsageSpend(cost: totalCost, requests: totalRequests, unpriced: unpriced)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: ORBMetrics.spacingXS)], spacing: ORBMetrics.spacingXS) {
                    CreditCard(title: "Reported spend", value: spend.label, icon: "dollarsign.circle", color: accent)
                    CreditCard(title: "Requests", value: totalRequests.formatted(), icon: "arrow.left.arrow.right", color: accent)
                    CreditCard(title: "Tokens", value: Self.compact(totalTokens), icon: "text.word.spacing", color: accent)
                    CreditCard(
                        title: totalCost > 0 ? "Top feature · spend" : "Top feature · requests",
                        value: features.first?.key ?? ORBMoney.unknown, icon: "star", color: accent)
                }
            }

            if let warning = ledger.persistenceWarning {
                VStack(alignment: .leading, spacing: 8) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .orbFont(.footnote).foregroundStyle(ORBTheme.warning)
                    if let error = ledger.persistenceError {
                        Text(error).orbFont(.caption).foregroundStyle(.secondary)
                    }
                    Button("Retry saving usage") { ledger.retryPendingEvents() }
                        .buttonStyle(.bordered)
                }
            }

            if unpriced > 0 {
                SettingsNotice(
                    kind: .warning,
                    message:
                        "No price reported for \(unpriced) of \(totalRequests) requests. Totals, charts and shares include reported costs only. A dash means unknown; ≥ marks partial spend."
                )
            }

            if features.isEmpty {
                SettingsNotice(kind: .info, message: "No saved requests in this range. Only requests ORB saves on this Mac appear here.")
                if range != .allTime { Button("Show All Time") { range = .allTime } }
            } else {
                if totalCost > 0 { charts }
                section("By app feature", features, showShare: true)
                section("By model", models, showShare: true)
                section(range == .allTime ? "By month" : "By day", range == .allTime ? months : days, showShare: false)
            }
        }
        .onChange(of: range, initial: true) { _, _ in
            expanded.removeAll()
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in reload() }
        .onChange(of: ledger.revision) { _, _ in reload() }
    }

    /// All time still charts the last 30 days (see `UsageSeries.chartTitle`).
    private var chartDays: Int { range.days ?? 30 }

    @ViewBuilder
    private var charts: some View {
        let series = UsageSeries.daily(days, days: chartDays, endingAt: asOf)
        let slices = UsageSeries.topModels(models, limit: 5)
        let prices = Dictionary(
            uniqueKeysWithValues: days.map { day in
                (day.key, UsageSpend(cost: day.cost, requests: day.requests, unpriced: day.unpricedRequests).label)
            })
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(UsageSeries.chartTitle(days: chartDays, range: range == .allTime ? .allTime : .bounded))
                        .orbFont(.caption, weight: .semibold).foregroundStyle(.secondary)
                    Spacer()
                    if let hovered = hoverPoint(in: series), let date = hovered.date {
                        Text("\(UsageSeries.shortDate(date)): \(prices[hovered.label] ?? Self.money(hovered.cost))")
                            .orbFont(.caption).monospacedDigit().foregroundStyle(.primary)
                    }
                }
                Chart(series.filter { $0.date != nil }) { point in
                    BarMark(x: .value("Day", point.date ?? asOf, unit: .day), y: .value("Spend", point.cost))
                        .foregroundStyle(accent.opacity(hoveredDay == nil || isHovered(point) ? 1 : 0.45))
                        .accessibilityLabel(point.date.map { UsageSeries.shortDate($0) } ?? point.label)
                        .accessibilityValue(prices[point.label] ?? Self.money(point.cost))
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: UsageSeries.axisStride(days: chartDays))) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                    }
                }
                .chartYAxis {
                    AxisMarks { v in
                        AxisGridLine(); AxisValueLabel { if let d = v.as(Double.self) { Text(Self.money(d)) } }
                    }
                }
                .chartXSelection(value: $hoveredDay)
                .frame(height: 130)
                .accessibilityLabel(UsageSeries.accessibilitySummary(series))
                .help("Hover a bar to see that day's spend")
            }
            if !slices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("SPEND BY MODEL").orbFont(.caption, weight: .semibold).foregroundStyle(.secondary)
                    Chart(slices) { slice in
                        BarMark(x: .value("Spend", slice.cost), y: .value("Model", slice.label))
                            .foregroundStyle(accent.opacity(0.75))
                            .annotation(position: .trailing) { Text(Self.money(slice.cost)).orbFont(.caption).monospacedDigit().foregroundStyle(.secondary) }
                    }
                    .frame(height: CGFloat(slices.count) * 26 + 10)
                    .accessibilityLabel("Spend by model")
                    .accessibilityValue(slices.map { "\($0.label) \(Self.money($0.cost))" }.joined(separator: ", "))
                }
            }
        }
        .padding(ORBMetrics.spacingMD)
        .background(.orbSurface(0.03), in: RoundedRectangle(cornerRadius: ORBMetrics.cardRadius))
    }

    private func isHovered(_ point: UsagePoint) -> Bool {
        guard let hoveredDay, let date = point.date else { return false }
        return Calendar.current.isDate(date, inSameDayAs: hoveredDay)
    }

    private func hoverPoint(in series: [UsagePoint]) -> UsagePoint? {
        guard hoveredDay != nil else { return nil }
        return series.first(where: isHovered)
    }

    private func reload() {
        hoveredDay = nil
        asOf = Date()
        let since = range.start(now: asOf)
        features = ledger.buckets(.feature, since: since)
        models = ledger.buckets(.model, since: since)
        days = ledger.buckets(.day, since: since ?? UsageSeries.windowStart(days: chartDays, endingAt: asOf))
        months = range == .allTime ? ledger.buckets(.month, since: since) : []
        firstDate = ledger.firstEventDate
    }

    private func section(_ title: String, _ rows: [UsageBucket], showShare: Bool) -> some View {
        let limit = showShare ? 12 : 14
        let isExpanded = expanded.contains(title)
        let maxCost = rows.map(\.cost).max() ?? 0
        let maxRequests = max(rows.map(\.requests).max() ?? 0, 1)
        let total = totalCost
        return ORBCard {
            HStack {
                SettingsSubheading(title)
                Spacer()
                Text(maxCost > 0 ? "Reported spend" : "Request volume").orbFont(.caption).foregroundStyle(.secondary)
            }
            ForEach(rows.prefix(isExpanded ? rows.count : limit)) { row in
                let weight = maxCost > 0 ? row.cost / maxCost : Double(row.requests) / Double(maxRequests)
                let spend = UsageSpend(cost: row.cost, requests: row.requests, unpriced: row.unpricedRequests)
                VStack(alignment: .leading, spacing: ORBMetrics.spacingXXS) {
                    HStack {
                        Text(row.key).orbFont(.footnote, weight: .medium).lineLimit(1).truncationMode(.middle).help(row.key)
                        Spacer(minLength: ORBMetrics.spacingXXS)
                        Text("\(row.requests) req · \(Self.compact(row.tokens)) tok")
                            .orbFont(.caption).monospacedDigit().foregroundStyle(.secondary)
                            .accessibilityLabel("\(row.requests) requests, \(row.tokens) tokens")
                        Text(spend.label).orbFont(.footnote, weight: .semibold).monospacedDigit()
                            .frame(minWidth: 76, alignment: .trailing)
                            .accessibilityLabel(spend.label == ORBMoney.unknown ? "Price not reported" : spend.label)
                        if showShare, total > 0 {
                            Text(spend.share(of: total).map { "\($0)%" } ?? ORBMoney.unknown)
                                .orbFont(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 38, alignment: .trailing)
                        }
                    }
                    ProgressView(value: weight.isFinite ? min(max(weight, 0), 1) : 0)
                        .progressViewStyle(.linear).tint(accent).controlSize(.small).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
            if rows.count > limit {
                Button(isExpanded ? "Show fewer" : "Show all \(rows.count)") {
                    if isExpanded { expanded.remove(title) } else { expanded.insert(title) }
                }
                .buttonStyle(.link)
                .accessibilityHint(title)
            }
        }
    }

    /// Ledger spend is never negative; the shared formatter keeps every
    /// money figure in ORB written the same way.
    static func money(_ value: Double) -> String { ORBMoney.format(max(0, value)) }

    /// Section title: the ledger is this Mac's record, not the account's.
    static let title = "Recorded on this Mac"

    static func subtitle(firstDate: Date?) -> String {
        let since = firstDate.map { " since \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
        return
            "Requests ORB saved on this Mac\(since). Other apps and devices using your keys are not included — see “OpenRouter account” above for account-wide figures."
    }

    static func compact(_ value: Int) -> String {
        switch value {
        case 1_000_000...: return String(format: "%.1fM", Double(value) / 1_000_000)
        case 10_000...: return String(format: "%.0fK", Double(value) / 1_000)
        case 1_000...: return String(format: "%.1fK", Double(value) / 1_000)
        default: return "\(value)"
        }
    }
}
