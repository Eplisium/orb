import Foundation
import Testing

@testable import ORB

// Per-row and per-frame formatting that is now cached: the strings must be
// exactly what the uncached code produced.

@Suite("UI fix: results table dates")
struct UIFixResultsWhenTextTests {
    /// The formatting `whenText` did before it reused formatters.
    private func reference(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = locale
        if calendar.isDate(date, inSameDayAs: now) {
            f.dateFormat = DateFormatter.dateFormat(fromTemplate: "jmm", options: 0, locale: locale)
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            f.dateFormat = DateFormatter.dateFormat(fromTemplate: "MMMd", options: 0, locale: locale)
        } else {
            f.dateStyle = .short; f.timeStyle = .none
        }
        return f.string(from: date)
    }

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    @Test("cached formatters give the same strings in every style, locale and time zone")
    func sameStrings() {
        for zone in ["UTC", "Asia/Tokyo", "America/Los_Angeles"] {
            let cal = calendar(zone)
            let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 7, hour: 20, minute: 30))!
            let dates = [
                cal.date(from: DateComponents(year: 2026, month: 10, day: 7, hour: 9, minute: 5))!,
                cal.date(from: DateComponents(year: 2026, month: 10, day: 7, hour: 0, minute: 0))!,
                cal.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: 9))!,
                cal.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 23, minute: 59))!,
                cal.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 9))!,
            ]
            for identifier in ["en_US_POSIX", "en_US", "en_GB", "de_DE", "ja_JP", "fr_CA"] {
                let locale = Locale(identifier: identifier)
                for date in dates {
                    let expected = reference(date, now: now, calendar: cal, locale: locale)
                    // Twice: the first call may build the formatter, the second reuses it.
                    #expect(TestResultsTable.whenText(date, now: now, calendar: cal, locale: locale) == expected, "\(zone) \(identifier)")
                    #expect(TestResultsTable.whenText(date, now: now, calendar: cal, locale: locale) == expected, "\(zone) \(identifier)")
                }
            }
        }
    }

    @Test("a formatter is built once per style, calendar and locale")
    func formatterIsReused() {
        // A combination no other test formats with.
        let cal = calendar("Pacific/Chatham")
        let locale = Locale(identifier: "en_NZ")
        let time = TestResultsTable.whenFormatter(.time, calendar: cal, locale: locale)
        #expect(TestResultsTable.whenFormatter(.time, calendar: cal, locale: locale) === time)
        #expect(TestResultsTable.whenFormatter(.monthDay, calendar: cal, locale: locale) !== time)
        #expect(TestResultsTable.whenFormatter(.time, calendar: cal, locale: Locale(identifier: "mi_NZ")) !== time)
        #expect(TestResultsTable.whenFormatter(.time, calendar: calendar("Pacific/Auckland"), locale: locale) !== time)
        #expect(time.timeZone == cal.timeZone && time.locale == locale)
    }
}

@Suite("UI fix: reasoning display memo")
@MainActor
struct UIFixReasoningMemoTests {
    private static let structured =
        "First paragraph.\n\nSecond paragraph.\n\n## Checks\n- Read files\n- Run tests\n\n```swift\nlet x = 1\n\nprint(x)\n```"

    @Test("the memo returns exactly what the formatter returns")
    func sameOutput() {
        let cache = ReasoningDisplayCache()
        for text in [ReasoningPresentationTests.fragmented, Self.structured, "", "Read the\nproject first.", "caf\u{E9} \u{2014}\n\u{1F600}"] {
            #expect(cache.display(text) == ReasoningTextFormatter.display(text))
            #expect(cache.display(text) == ReasoningTextFormatter.display(text))
        }
    }

    @Test("each distinct text is formatted once, however often the view re-renders")
    func formatsOncePerText() {
        let cache = ReasoningDisplayCache()
        var streamed = ""
        var frames = 0
        for piece in ReasoningPresentationTests.fragmented.split(separator: " ", omittingEmptySubsequences: false) {
            streamed += (streamed.isEmpty ? "" : " ") + piece
            frames += 1
            // A frame can render the panel several times (animation, parent updates).
            for _ in 0..<3 { #expect(cache.display(streamed) == ReasoningTextFormatter.display(streamed)) }
        }
        #expect(streamed == ReasoningPresentationTests.fragmented)
        #expect(cache.formatCount == frames)
        // Going back to an earlier text is a new format, never a stale answer.
        #expect(cache.display("Earlier") == "Earlier")
        #expect(cache.formatCount == frames + 1)
    }
}
