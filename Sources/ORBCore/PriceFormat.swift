import Foundation

/// Compact price text: at least two decimals, trailing zeros trimmed
/// beyond that ("$2.00", "$2.50", "$0.15", "$0.0375") so columns read evenly.
enum PriceFormat {
    static func perMillion(_ value: Double) -> String {
        var text = String(format: "%.4f", value)
        while text.hasSuffix("0"), let dot = text.firstIndex(of: "."),
            text.distance(from: dot, to: text.endIndex) > 3
        {
            text.removeLast()
        }
        return "$" + text
    }
}

// MARK: Formatting

package enum BrowserFormat {
    /// "$3" for whole dollars, otherwise the shared two-to-four decimal form.
    package static func price(_ perMillion: Double) -> String {
        if perMillion == perMillion.rounded() { return "$" + String(format: "%.0f", perMillion) }
        return PriceFormat.perMillion(perMillion)
    }

    package static func context(_ tokens: Int) -> String {
        if tokens >= 1_000_000 { return String(format: "%.1fM", Double(tokens) / 1_000_000) }
        if tokens >= 1000 { return "\(tokens / 1000)K" }
        return "\(tokens)"
    }
}
