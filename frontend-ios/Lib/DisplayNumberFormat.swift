import Foundation

/// Presentation-only rounding to at most two decimals. Never use these
/// strings for calculations or requests. Negative values format safely
/// (e.g. -1.234 -> "-1.23", matching web `Lib.Number`); NaN, non-finite, and
/// unparseable input render as "—".
enum DisplayNumberFormat {
    /// Rounds a `Decimal` to `scale` fractional digits and trims trailing
    /// fractional zeros, using a plain `.` decimal separator.
    static func trimmedDecimal(_ value: Decimal, scale: Int) -> String {
        guard !value.isNaN else { return "—" }
        var source = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, scale, .plain)
        var text = rounded == 0 ? "0" : NSDecimalNumber(decimal: rounded).stringValue
        if scale > 0, text.contains(".") {
            while text.hasSuffix("0") {
                text.removeLast()
            }
            if text.hasSuffix(".") {
                text.removeLast()
            }
        }
        return text
    }

    static func decimal(_ value: Decimal, fixed: Bool = false) -> String {
        var text = trimmedDecimal(value, scale: 2)
        if fixed, !value.isNaN {
            if !text.contains(".") {
                text += "."
            }
            let fractionCount = text.split(separator: ".", omittingEmptySubsequences: false)
                .last?.count ?? 0
            text += String(repeating: "0", count: max(0, 2 - fractionCount))
        }
        return text
    }

    static func decimal(_ raw: String, fixed: Bool = false) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Decimal(string:) silently stops at a second separator ("1.2.3"
        // parses as 1.2), so require the whole trimmed text to be one plain
        // decimal before parsing; anything else is unparseable here.
        guard isPlainDecimalText(trimmed),
              let value = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX"))
        else {
            return "—"
        }
        return decimal(value, fixed: fixed)
    }

    static func decimal(_ value: Double, fixed: Bool = false) -> String {
        guard value.isFinite,
              let parsed = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))
        else { return "—" }
        return decimal(parsed, fixed: fixed)
    }

    private static func isPlainDecimalText(_ text: String) -> Bool {
        var body = text
        if body.hasPrefix("-") || body.hasPrefix("+") {
            body.removeFirst()
        }
        guard !body.isEmpty,
              body.filter({ $0 == "." }).count <= 1,
              body.contains(where: { $0.isASCII && $0.isNumber })
        else { return false }
        return body.allSatisfy { $0 == "." || ($0.isASCII && $0.isNumber) }
    }
}
