import SwiftUI

/// Shared focus-aware amount-field text. State always stores the raw wire
/// string: while focused the field shows it verbatim, while unfocused it
/// shows the two-decimal `DisplayNumberFormat` rendering. Unparseable text
/// (where `DisplayNumberFormat` yields "—") and empty text pass through raw
/// so validation can flag exactly what was typed. Negative values format
/// safely (e.g. "-1.234" -> "-1.23"), as on the web.
enum FocusAwareAmountText {
    static func display(_ raw: String, isFocused: Bool) -> String {
        guard !isFocused, !raw.isEmpty else { return raw }
        let formatted = DisplayNumberFormat.decimal(raw)
        return formatted == "—" ? raw : formatted
    }

    /// Whether a field-supplied value should replace stored state.
    /// SwiftUI re-syncs the displayed (formatted) text through the setter
    /// when editing ends (blur) even if the user changed nothing; storing
    /// that unfocused artifact would overwrite the raw wire value with its
    /// 2dp rendering, so it is ignored. While focused, every differing
    /// value is a genuine edit — including ones that land exactly on the
    /// formatted form (backspacing `33.333` to `33.33`, pasting `33.33`
    /// over `33.333333`) — and must be stored.
    static func shouldStore(incoming: String, current: String, isFocused: Bool) -> Bool {
        if incoming == current {
            return false
        }
        if !isFocused, incoming == display(current, isFocused: false) {
            return false
        }
        return true
    }
}

/// A decimal field that shows a short amount until it is edited.
struct AmountField: View {
    let label: String
    var prompt: String?
    let value: String
    var alignment: TextAlignment = .leading
    let change: (String) -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(label, text: Binding(
            get: { FocusAwareAmountText.display(value, isFocused: isFocused) },
            set: {
                if FocusAwareAmountText.shouldStore(incoming: $0, current: value, isFocused: isFocused) {
                    change($0)
                }
            },
        ), prompt: prompt.map { Text($0) })
            .keyboardType(.decimalPad)
            .multilineTextAlignment(alignment)
            .focused($isFocused)
    }
}

extension UIApplication {
    /// Decimal pads have no Return key, and an inline search field resigns too late for a sheet.
    func hideKeyboard() {
        sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
