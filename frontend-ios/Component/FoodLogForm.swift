import Foundation
import SwiftUI

enum LogFormValidationError: Equatable, Sendable {
    case amountRequired
    case amountInvalid
}

/// Strictly bounded positive decimal input shared by the log form, builders,
/// and validation. It accepts one comma or dot decimal separator for
/// keypad locale compatibility, but rejects exponent/hex/leading-sign forms and
/// amounts above the catalog's sane UI bound.
func parsePositiveLogAmount(_ raw: String) -> Decimal? {
    guard let value = CatalogDecimal.parseNonNegative(raw),
          value > 0,
          value <= Decimal(1_000_000),
          !hasMoreThanTwoFractionDigits(value)
    else {
        return nil
    }
    return value
}

/// Log amounts carry at most two fraction digits; longer inputs are shown
/// rounded to two places, never submitted at full precision.
func hasMoreThanTwoFractionDigits(_ value: Decimal) -> Bool {
    var scaled = value * 100
    var integral = Decimal()
    NSDecimalRound(&integral, &scaled, 0, .plain)
    return scaled != integral
}

func hasMoreThanTwoFractionDigits(_ raw: String) -> Bool {
    guard let value = CatalogDecimal.parseNonNegative(raw) else { return false }
    return hasMoreThanTwoFractionDigits(value)
}

/// Rounds a positive, parseable amount to at most two fraction digits for
/// prefill/display; unparseable text passes through so validation can flag it.
func normalizedLogAmountText(_ raw: String) -> String {
    guard let value = CatalogDecimal.parseNonNegative(raw), value > 0 else { return raw }
    return DisplayNumberFormat.decimal(value)
}

extension LogFormValidationError {
    var message: String {
        switch self {
        case .amountRequired: String(localized: "foodDetail.error.amountRequired")
        case .amountInvalid: String(localized: "foodDetail.error.amountInvalid")
        }
    }
}

func validateLogAmount(_ amount: String) -> LogFormValidationError? {
    let trimmed = amount.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        return .amountRequired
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
    var validationMessage: String?
    var isSubmitting = false
    var mealSlotIdentifier = "foodDetail.mealSlot.picker"
    var amountIdentifier = "foodDetail.amount.field"
    var unitIdentifier = "foodDetail.unit.picker"
    var validationIdentifier = "foodDetail.amount.error"
    var notesIdentifier = "foodDetail.notes.field"

    var body: some View {
        mealSection
        amountSection
        notesSection
    }

    private var mealSection: some View {
        Section {
            Picker(String(localized: "foodDetail.mealSlot"), selection: $mealSlot) {
                Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
                ForEach(MealSlot.allCases, id: \.self) { slot in
                    Text(DiaryLabels.mealSlotName(slot)).tag(MealSlot?.some(slot))
                }
            }
            .disabled(isSubmitting)
            .accessibilityIdentifier(mealSlotIdentifier)
        }
    }

    private var amountSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "foodDetail.amount"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(String(localized: "foodDetail.amount"), text: $amount)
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
            }

            Picker(String(localized: "foodDetail.unit"), selection: $unit) {
                ForEach(units, id: \.code) { unit in
                    Text(unit.name).tag(unit.code)
                }
            }
            .pickerStyle(.menu)
            .disabled(isSubmitting)
            .accessibilityIdentifier(unitIdentifier)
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

    private var notesSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "foodDetail.notes"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(String(localized: "foodDetail.notes"), text: $notes, axis: .vertical)
                    .lineLimit(3 ... 6)
                    .focused(focusedField, equals: .notes)
                    .disabled(isSubmitting)
                    .labelsHidden()
                    .accessibilityLabel(String(localized: "foodDetail.notes"))
                    .accessibilityIdentifier(notesIdentifier)
            }
        }
    }
}
