import Foundation
import SwiftUI

enum LogFormValidationError: Equatable, Sendable {
    case amountRequired
    case amountInvalid
    case amountTooLarge
}

/// Strictly bounded positive decimal input shared by the log form, builders,
/// and validation. It accepts one comma or dot decimal separator for
/// keypad locale compatibility, but rejects exponent/hex/leading-sign forms and
/// amounts above the catalog's sane UI bound.
func parsePositiveLogAmount(_ raw: String) -> Decimal? {
    guard let value = CatalogDecimal.parseNonNegative(raw),
          value > 0,
          value <= CatalogDecimal.maximumQuantity,
          !hasMoreThanSixFractionDigits(value)
    else {
        return nil
    }
    return value
}

func exceedsMaximumQuantity(_ raw: String) -> Bool {
    guard let value = CatalogDecimal.parseNonNegative(raw) else { return false }
    return value > CatalogDecimal.maximumQuantity
}

/// The server only reads a decimal point; some keypads type a comma.
func wireLogAmount(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
}

/// Log amounts carry at most six fraction digits (the wire precision);
/// longer inputs are rejected so a save never silently rounds typed input.
func hasMoreThanSixFractionDigits(_ value: Decimal) -> Bool {
    var scaled = value * 1_000_000
    var integral = Decimal()
    NSDecimalRound(&integral, &scaled, 0, .plain)
    return scaled != integral
}

func hasMoreThanSixFractionDigits(_ raw: String) -> Bool {
    guard let value = CatalogDecimal.parseNonNegative(raw) else { return false }
    return hasMoreThanSixFractionDigits(value)
}

/// Shared focus-aware amount-field text. State always stores the raw wire
/// string: while focused the field shows it verbatim, while unfocused it
/// shows the two-decimal `DisplayNumberFormat` rendering. Unparseable text
/// (where `DisplayNumberFormat` yields "—") and empty text pass through raw
/// so validation can flag exactly what was typed. Negative values format
/// safely (e.g. "-1.234" -> "-1.23"), matching the web `Lib.Number` contract.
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

extension LogFormValidationError {
    var message: String {
        switch self {
        case .amountRequired: String(localized: "foodDetail.error.amountRequired")
        case .amountInvalid: String(localized: "foodDetail.error.amountInvalid")
        case .amountTooLarge: String(localized: "amount.error.tooLarge")
        }
    }
}

func validateLogAmount(_ amount: String) -> LogFormValidationError? {
    let trimmed = amount.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        return .amountRequired
    }
    if exceedsMaximumQuantity(trimmed) {
        return .amountTooLarge
    }
    guard parsePositiveLogAmount(trimmed) != nil else {
        return .amountInvalid
    }
    return nil
}

enum LogFormField: Hashable, Sendable {
    case amount
    case notes
}

struct FoodLogForm: View {
    @Binding var amount: String
    @Binding var unit: String
    let units: [FoodUnit]
    @Binding var mealSlot: MealSlot?
    @Binding var notes: String

    var focusedField: FocusState<LogFormField?>.Binding
    /// Read from the owning parent's `@FocusState` in its body and passed
    /// by value: reading `focusedField.wrappedValue` through the binding
    /// alone does not re-render this field when focus changes, so the
    /// raw-when-focused display would never appear.
    var amountFocused = false
    var quickAmounts: [NutritionQuantity] = []
    var onQuickAmount: (NutritionQuantity) -> Void = { _ in }
    var validationMessage: String?
    var isSubmitting = false
    var mealSlotIdentifier = "foodDetail.mealSlot.picker"
    var amountIdentifier = "foodDetail.amount.field"
    var unitIdentifier = "foodDetail.unit.picker"
    var validationIdentifier = "foodDetail.amount.error"
    var notesIdentifier = "foodDetail.notes.field"

    @SwiftUI.State private var amountSelection: TextSelection?
    @SwiftUI.State private var typedAmount: String?
    @SwiftUI.State private var focusTapDeadline: Date?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Focused editing shows the raw stored string; unfocused shows the
    /// two-decimal display formatting. The stored value is never mutated
    /// by display formatting.
    private var amountBinding: Binding<String> {
        Binding(
            get: {
                FocusAwareAmountText.display(amount, isFocused: amountFocused)
            },
            set: {
                if FocusAwareAmountText.shouldStore(
                    incoming: $0, current: amount, isFocused: amountFocused,
                ) {
                    typedAmount = $0
                    amount = $0
                }
            },
        )
    }

    var body: some View {
        Section {
            Group {
                mealRow
                VStack(alignment: .leading, spacing: 0) {
                    amountRow
                        .frame(minHeight: 44)
                    if !quickAmounts.isEmpty {
                        quickAmountRow
                    }
                }
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                notesRow
            }
            .frame(minHeight: 44)
            .listRowInsets(.vertical, 0)
        } footer: {
            if let validationMessage {
                Notice(
                    message: validationMessage,
                    tone: .error,
                    font: .caption,
                    messageIdentifier: validationIdentifier,
                )
            }
        }
    }

    private var mealRow: some View {
        Picker(String(localized: "foodDetail.mealSlot"), selection: $mealSlot) {
            Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
            ForEach(MealSlot.allCases, id: \.self) { slot in
                Text(DiaryLabels.mealSlotName(slot)).tag(MealSlot?.some(slot))
            }
        }
        .disabled(isSubmitting)
        .accessibilityIdentifier(mealSlotIdentifier)
    }

    @ViewBuilder
    private var amountRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xs))
            : AnyLayout(HStackLayout(spacing: Spacing.s))
        layout {
            Text(String(localized: "foodDetail.amount"))
                .accessibilityHidden(true)
            TextField(
                String(localized: "foodDetail.amount"),
                text: amountBinding,
                selection: $amountSelection,
            )
            .numeral(.title3, weight: .semibold)
            .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
            .keyboardType(.decimalPad)
            // A decimal pad has no Return key; when a keyboard variant
            // does offer one, finishing only clears focus. No binding
            // or store/domain state is changed here.
            .submitLabel(.done)
            .onSubmit { focusedField.wrappedValue = nil }
            .focused(focusedField, equals: .amount)
            .disabled(isSubmitting)
            .labelsHidden()
            .accessibilityLabel(String(localized: "foodDetail.amount"))
            .accessibilityIdentifier(amountIdentifier)
            Picker(String(localized: "foodDetail.unit"), selection: $unit) {
                ForEach(units, id: \.code) { unit in
                    Text(unit.name).tag(unit.code)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .disabled(isSubmitting)
            .accessibilityIdentifier(unitIdentifier)
        }
        // An amount that was filled in rather than typed is replaced by the
        // next keystroke; a caret after "100" would turn "5" into "1005".
        .onChange(of: amountFocused) { _, isFocused in
            if isFocused, typedAmount != amount {
                selectAmount()
                // iPhone focuses the field by itself, so an early tap there
                // is a deliberate caret. An iPad sheet has a compact size
                // class, so that can't tell them apart.
                if UIDevice.current.userInterfaceIdiom == .pad {
                    focusTapDeadline = Date.now.addingTimeInterval(1.5)
                }
            }
        }
        // On iPad, a tap beside the digits focuses the field and then moves
        // the caret almost a second later, dropping the selection. A caret
        // placed after the deadline is the user's own.
        .onChange(of: amountSelection) { _, selection in
            guard let focusTapDeadline, Date.now < focusTapDeadline,
                  amountFocused, typedAmount != amount, selection?.isInsertion == true
            else { return }
            selectAmount()
        }
        .onChange(of: amount) { _, newAmount in
            if amountFocused, typedAmount != newAmount {
                selectAmount()
            }
        }
    }

    private func selectAmount() {
        guard !amount.isEmpty else { return }
        amountSelection = TextSelection(range: amount.startIndex ..< amount.endIndex)
    }

    private var quickAmountRow: some View {
        HStack(spacing: Spacing.s) {
            ForEach(quickAmounts, id: \.self) { quantity in
                Button {
                    typedAmount = nil
                    onQuickAmount(quantity)
                } label: {
                    Text(quantity.described)
                        .numeral(.subheadline, weight: .semibold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(FamilyPalette.accentInk)
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, Spacing.s)
                        .background(FamilyPalette.accentSoft, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                // Without a style of its own, a tap anywhere in the row fires every button.
                .buttonStyle(.borderless)
                .disabled(isSubmitting)
                .accessibilityIdentifier("foodLog.shortcut.\(quantity.amount).\(quantity.unit)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var notesRow: some View {
        TextField(
            String(localized: "foodDetail.notes"),
            text: $notes,
            prompt: Text(String(localized: "foodDetail.notes.placeholder")),
            axis: .vertical,
        )
        .lineLimit(1 ... 4)
        .focused(focusedField, equals: .notes)
        .disabled(isSubmitting)
        .accessibilityLabel(String(localized: "foodDetail.notes"))
        .accessibilityIdentifier(notesIdentifier)
    }
}

/// The food and day a log form is about, directly under the title.
struct FoodLogHeader: View {
    let name: String
    let details: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(name)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(details.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
