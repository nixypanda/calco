import CalCoCore
import SwiftUI

enum LogFormField {
    case amount
    case notes
}

struct FoodLogForm: View {
    let form: FormView
    let send: (FormEvent) -> Void

    var focusedField: FocusState<LogFormField?>.Binding
    /// Read from the owning parent's `@FocusState` in its body and passed
    /// by value: reading `focusedField.wrappedValue` through the binding
    /// alone does not re-render this field when focus changes, so the
    /// raw-when-focused display would never appear.
    var amountFocused = false
    var mealSlotIdentifier = "foodDetail.mealSlot.picker"
    var amountIdentifier = "foodDetail.amount.field"
    var unitIdentifier = "foodDetail.unit.picker"
    var validationIdentifier = "foodDetail.amount.error"
    var notesIdentifier = "foodDetail.notes.field"

    @State private var amountSelection: TextSelection?
    @State private var typedAmount: String?
    @State private var focusTapDeadline: Date?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Focused editing shows the raw stored string; unfocused shows the
    /// two-decimal display formatting. The stored value is never mutated
    /// by display formatting.
    private var amountBinding: Binding<String> {
        Binding(
            get: {
                FocusAwareAmountText.display(form.amount, isFocused: amountFocused)
            },
            set: {
                if FocusAwareAmountText.shouldStore(
                    incoming: $0, current: form.amount, isFocused: amountFocused,
                ) {
                    typedAmount = $0
                    send(.amount($0))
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
                    if !form.quick.isEmpty {
                        quickAmountRow
                    }
                }
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                notesRow
            }
            .frame(minHeight: 44)
            .listRowInsets(.vertical, 0)
        } footer: {
            if let error = form.amountError {
                Notice(
                    message: error,
                    tone: .error,
                    font: .caption,
                    messageIdentifier: validationIdentifier,
                )
            }
        }
    }

    private var mealRow: some View {
        Picker(
            String(localized: "foodDetail.mealSlot"),
            selection: Binding(get: { form.slot }, set: { send(.slot($0)) }),
        ) {
            Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
            ForEach(form.slots, id: \.code) { slot in
                Text(slot.label).tag(MealSlot(code: slot.code))
            }
        }
        .disabled(form.busy)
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
            .disabled(form.busy)
            .labelsHidden()
            .accessibilityLabel(String(localized: "foodDetail.amount"))
            .accessibilityIdentifier(amountIdentifier)
            Picker(
                String(localized: "foodDetail.unit"),
                selection: Binding(get: { form.unit }, set: { send(.unit($0)) }),
            ) {
                ForEach(form.units, id: \.code) { unit in
                    Text(unit.name).tag(unit.code)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .disabled(form.busy)
            .accessibilityIdentifier(unitIdentifier)
        }
        // An amount that was filled in rather than typed is replaced by the
        // next keystroke; a caret after "100" would turn "5" into "1005".
        .onChange(of: amountFocused) { _, isFocused in
            if isFocused, typedAmount != form.amount {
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
                  amountFocused, typedAmount != form.amount, selection?.isInsertion == true
            else { return }
            selectAmount()
        }
        .onChange(of: form.amount) { _, newAmount in
            if amountFocused, typedAmount != newAmount {
                selectAmount()
            }
        }
    }

    private func selectAmount() {
        guard !form.amount.isEmpty else { return }
        amountSelection = TextSelection(range: form.amount.startIndex ..< form.amount.endIndex)
    }

    private var quickAmountRow: some View {
        HStack(spacing: Spacing.s) {
            ForEach(form.quick, id: \.label) { quick in
                Button {
                    typedAmount = nil
                    send(.quantity(quick.quantity))
                } label: {
                    Text(quick.label)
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
                .disabled(form.busy)
                .accessibilityIdentifier("foodLog.shortcut.\(quick.quantity.amount).\(quick.quantity.unit)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var notesRow: some View {
        TextField(
            String(localized: "foodDetail.notes"),
            text: Binding(get: { form.notes }, set: { send(.notes($0)) }),
            prompt: Text(String(localized: "foodDetail.notes.placeholder")),
            axis: .vertical,
        )
        .lineLimit(1 ... 4)
        .focused(focusedField, equals: .notes)
        .disabled(form.busy)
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
