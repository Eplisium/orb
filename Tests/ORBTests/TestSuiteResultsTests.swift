import Foundation
import SwiftUI
import Testing

@testable import ORB
@testable import ORBCore

private func result(
    _ title: String, model: String = "a/m", success: Bool = true, message: String? = nil,
    cost: Double = 0, latency: Int = 100, tokens: Int = 10, at seconds: TimeInterval = 0
) -> TestRunResult {
    TestRunResult(
        scenarioId: title, scenarioTitle: title, category: .allCases.first!, modelId: model, response: "",
        promptTokens: 0, completionTokens: 0, totalTokens: tokens, cost: cost, latencyMs: latency,
        success: success, errorMessage: message, timestamp: Date(timeIntervalSince1970: seconds)
    )
}

@Suite("Phase 6: test verdicts")
struct TestVerdictPresentationTests {
    @Test("Compare picker does not send another scenario's instructions")
    func scenarioIsolation() {
        #expect(TestBatchLaunchPlan.instructions("draft", from: "one", for: "one") == "draft")
        #expect(TestBatchLaunchPlan.instructions("draft", from: "one", for: "two").isEmpty)
        #expect(TestBatchLaunchPlan.instructions("draft", from: nil, for: "two").isEmpty)
    }

    @Test("Verdict derives from success and the unverified marker")
    @MainActor
    func verdict() {
        #expect(TestVerdictKind.of(result("a")) == .passed)
        #expect(TestVerdictKind.of(result("a", success: false, message: "boom")) == .failed)
        #expect(TestVerdictKind.of(result("a", success: false, message: TestRunner.unverifiedMessage)) == .unverified)
    }

    @Test("Every verdict has a distinct symbol, a word, and an explanation; none relies on colour")
    func presentation() {
        let all = TestVerdictKind.allCases
        #expect(Set(all.map(\.symbol)).count == all.count)
        #expect(Set(all.map(\.label)).count == all.count)
        #expect(all.allSatisfy { !$0.explanation.isEmpty && !$0.label.isEmpty })
        #expect(TestVerdictKind.unverified.explanation.localizedCaseInsensitiveContains("not graded"))
        #expect(TestVerdictKind.passed.explanation.localizedCaseInsensitiveContains("checks"))
    }

    @Test("Passed is never described as proof the answer is correct for unverified results")
    func honesty() {
        let text = TestVerdictKind.legendFootnote
        #expect(text.localizedCaseInsensitiveContains("unverified"))
        #expect(text.localizedCaseInsensitiveContains("review"))
    }
}

@Suite("Phase 6: results table model")
@MainActor
struct TestResultsTableTests {
    private let rows = [
        result("b", model: "x/zed", success: true, cost: 0.02, latency: 300, tokens: 50, at: 20),
        result("a", model: "x/alpha", success: false, message: "bad", cost: 0.00, latency: 100, tokens: 10, at: 30),
        result("c", model: "x/mid", success: false, message: TestRunner.unverifiedMessage, cost: 0.01, latency: 200, tokens: 30, at: 10),
    ]

    @Test("Sorts by every column in both directions")
    func sorting() {
        func titles(_ f: TestResultsTable.Field, _ asc: Bool) -> [String] {
            TestResultsTable.sorted(rows, by: f, ascending: asc).map(\.scenarioTitle)
        }
        #expect(titles(.scenario, true) == ["a", "b", "c"])
        #expect(titles(.scenario, false) == ["c", "b", "a"])
        #expect(titles(.model, true) == ["a", "c", "b"])
        #expect(titles(.cost, true) == ["a", "c", "b"])
        #expect(titles(.latency, false) == ["b", "c", "a"])
        #expect(titles(.tokens, true) == ["a", "c", "b"])
        #expect(titles(.when, false) == ["a", "b", "c"])
        #expect(titles(.verdict, true) == ["b", "c", "a"], "passed, then unverified, then failed")
    }

    @Test("Equal keys keep their original order (stable sort)")
    func stable() {
        let tied = [result("x", cost: 1, at: 1), result("y", cost: 1, at: 2), result("z", cost: 1, at: 3)]
        #expect(TestResultsTable.sorted(tied, by: .cost, ascending: true).map(\.scenarioTitle) == ["x", "y", "z"])
        #expect(TestResultsTable.sorted(tied, by: .cost, ascending: false).map(\.scenarioTitle) == ["x", "y", "z"])
    }

    @Test("Counts per verdict add up to the total")
    func counts() {
        let c = TestResultsTable.counts(rows)
        #expect(c[.passed] == 1 && c[.unverified] == 1 && c[.failed] == 1)
        #expect(c.values.reduce(0, +) == rows.count)
    }

    @Test("Filtering by verdict and summary line")
    func filtering() {
        #expect(TestResultsTable.filter(rows, verdict: .failed).map(\.scenarioTitle) == ["a"])
        #expect(TestResultsTable.filter(rows, verdict: nil).count == 3)
        #expect(TestResultsTable.summary(rows) == "1 passed · 1 unverified · 1 failed")
        #expect(TestResultsTable.summary([]) == "No results yet")
    }

    @Test("Total cost is a lower bound when any result reported zero cost")
    func lowerBound() {
        let t = TestResultsTable.totalCost(rows)
        #expect(abs(t.amount - 0.03) < 0.0001)
        #expect(t.isLowerBound, "zero-cost rows mean unreported, so the total is a floor")
        let allPriced = [result("a", cost: 0.5), result("b", cost: 0.25)]
        #expect(!TestResultsTable.totalCost(allPriced).isLowerBound)
        #expect(TestResultsTable.totalCost(allPriced).text == "$0.75")
        #expect(t.text.hasPrefix("≥ "))
    }

    @Test("Cost formatting follows the app's small-amount rule")
    func costText() {
        #expect(TestResultsTable.costText(0) == "—")
        #expect(TestResultsTable.costText(0.0042) == "$0.0042")
        #expect(TestResultsTable.costText(1.5) == "$1.50")
    }
}

@MainActor
@Suite("Phase 6: results render", .serialized)
struct TestResultsRenderTests {
    @Test("Legend renders in light and dark")
    func legend() {
        for scheme in [ColorScheme.light, .dark] {
            let r = ImageRenderer(
                content: TestVerdictLegend().environment(\.colorScheme, scheme).background(scheme == .dark ? Color.black : Color.white).frame(width: 520))
            r.scale = 1
            #expect(r.nsImage != nil)
        }
    }
}

@Suite("Results table fits a 960pt window")
struct TestResultsTableFormattingTests {
    @Test("Latency is humanized so long agent runs never split mid-number")
    func latency() {
        #expect(TestResultsTable.latencyText(0) == "—")
        #expect(TestResultsTable.latencyText(845) == "845 ms")
        #expect(TestResultsTable.latencyText(12_340) == "12.3 s")
        #expect(TestResultsTable.latencyText(1_894_556) == "31m 34s")
        #expect(TestResultsTable.latencyText(7_384_000) == "2h 3m")
    }

    @Test("When column stays short: time today, month/day this year, numeric otherwise")
    func when() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US_POSIX")
        let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 7, hour: 20, minute: 30))!
        let today = cal.date(from: DateComponents(year: 2026, month: 10, day: 7, hour: 9, minute: 5))!
        let earlier = cal.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: 9))!
        let lastYear = cal.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 9))!
        #expect(TestResultsTable.whenText(today, now: now, calendar: cal, locale: locale).replacingOccurrences(of: "\u{202F}", with: " ") == "9:05 AM")
        #expect(TestResultsTable.whenText(earlier, now: now, calendar: cal, locale: locale) == "Sep 24")
        #expect(TestResultsTable.whenText(lastYear, now: now, calendar: cal, locale: locale) == "12/31/25")
    }

    @Test("Every column declares a width; only scenario and model flex")
    func columns() {
        let flexible = TestResultsTable.Field.allCases.filter { $0.fixedWidth == nil }
        #expect(Set(flexible) == [.scenario, .model])
        #expect((TestResultsTable.Field.verdict.fixedWidth ?? 0) >= 96)
    }
}

@Suite("Test Suite library and measured comparisons")
struct TestDashboardTests {
    @Test("Search combines words across fields, includes custom tests and respects category")
    func search() {
        let custom = CustomTest(id: "draft", title: "Résumé", category: .apiDesign, userPrompt: "Inspect an envelope", mode: .textResponse)
        let catalog = TestScenarioLibrary(custom: [custom])
        let id = custom.toScenario().id
        #expect(catalog.filtered(category: nil, query: "  ").count == TestCatalog.availableScenarios.count + 1)
        #expect(catalog.filtered(category: .apiDesign, query: "RÉSUMÉ  text envelope").map(\.id) == [id])
        #expect(catalog.filtered(category: .gameDevelopment, query: "Résumé").isEmpty)
        #expect(catalog.filtered(category: nil, query: "custom api résumé").map(\.id) == [id])
    }

    @Test("An incomplete run is not a success or an ungraded answer; a failed assertion is not a partial run")
    func outcomes() {
        let cancelled = result("a", success: false, message: "Cancelled by user")
        let truncated = result("b", success: false, message: "Response truncated or tool budget exhausted.")
        let stopped = result("c", success: false, message: "Stopped at spend ceiling.")
        let failed = result("d", success: false, message: "Incorrect JSON")
        let review = result("e", success: false, message: TestRunner.unverifiedMessage)
        let rows = [cancelled, truncated, stopped, failed, review, result("f")]
        #expect(rows.map(TestRunOutcome.of) == [.cancelled, .partial, .partial, .failed, .unverified, .passed])
        #expect(TestVerdictKind.of(truncated) == .failed)
        #expect(TestRerunPlanner.needsRerun(stopped))
        #expect(TestModelMetrics.grouped(rows).first?.counts[.partial] == 2)
    }

    @Test("Performance medians use independent measured samples, while spend includes stopped attempts")
    func samples() throws {
        var a = result("a", cost: 0.25, latency: 100)
        a.tokensPerSec = 20; a.ttftMs = 0
        var b = result("b", success: false, message: TestRunner.unverifiedMessage, latency: 200)
        b.tokensPerSec = 30; b.ttftMs = 50
        var c = result("c", success: false, message: "Cancelled by user", cost: 0.5, latency: 50)
        c.tokensPerSec = 600
        let d = result("d", latency: 0)
        let metrics = try #require(TestModelMetrics.grouped([a, b, c, d]).first)
        #expect(metrics.runs == 4)
        #expect(metrics.latency.value == 150 && metrics.latency.samples == 2)
        #expect(metrics.firstToken.value == 25 && metrics.firstToken.samples == 2)
        #expect(metrics.throughput.value == 25 && metrics.throughput.samples == 2)
        #expect(metrics.spend.value == 0.75 && metrics.spend.samples == 2)
    }

    @Test("No measured values means no chart values, not zero; models with the same short name remain separate")
    func unavailable() throws {
        var a = result("a", model: "a/same", cost: .nan, latency: -1)
        a.tokensPerSec = .infinity; a.ttftMs = -2
        var b = result("b", model: "a/same", cost: -1, latency: 0)
        b.tokensPerSec = 0
        let models = TestModelMetrics.grouped([result("a", model: "b/same"), a, b])
        #expect(models.map(\.id) == ["a/same", "b/same"])
        let first = try #require(models.first)
        #expect(first.latency.value == nil && first.firstToken.value == nil)
        #expect(first.throughput.value == nil && first.spend.value == nil)
        #expect(TestResultsTable.totalCost([a, b]).text == "—")
        #expect(TestResultsTable.ttftText(-2) == "—")
        #expect(TestResultsTable.costText(0.000001) != "$0.0000")
    }

    @Test("Matrix compares at least two measured passes per metric and ignores superseded attempts")
    func highlights() {
        let a = result("x", model: "a", cost: 1, latency: 500)
        let b = result("x", model: "b", cost: 0, latency: 300)
        let old = result("x", model: "c", cost: 0.1, latency: 10)
        let newest = result("x", model: "c", success: false, cost: 0.2, latency: 20, at: 2)
        let highlights = ScenarioComparison.Highlights(rows: [a, b, old, newest], scenarioID: "x")
        #expect(highlights.cells["c"]?.id == newest.id)
        #expect(highlights.latencyMs == 300)
        #expect(highlights.cost == nil)
        let priced = ScenarioComparison.Highlights(rows: [a, b, old], scenarioID: "x")
        #expect(priced.cost == 0.1)
    }

    @Test("Invalid automatic checks are flagged before paying for a run; blank checks are optional")
    func expectations() {
        var draft = CustomTestDraft()
        draft.title = "Probe"; draft.userPrompt = "Answer"
        draft.expectationKind = .regex; draft.expectationValue = "("
        #expect(!draft.canSave && draft.expectationError != nil)
        draft.expectationValue = "[A-Z]+"
        #expect(draft.canSave)
        draft.expectationKind = .exactJSON
        #expect(!draft.canSave)
        draft.expectationValue = "42"
        #expect(draft.canSave)
        draft.expectationValue = "  "
        #expect(draft.canSave && draft.makeTest().expectation == nil)
    }
}
