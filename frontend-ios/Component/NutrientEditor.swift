import SwiftUI

struct NutrientEditor: View {
    @FocusState private var focusedNutrient: String?
    let title: String
    let help: String?
    let state: NutrientEditorState
    let isDisabled: Bool
    let onAmountChange: (String, String) -> Void
    let onAddOptional: (String) -> Void
    let onRemove: (String) -> Void

    init(
        title: String,
        help: String? = nil,
        state: NutrientEditorState,
        isDisabled: Bool = false,
        onAmountChange: @escaping (String, String) -> Void,
        onAddOptional: @escaping (String) -> Void,
        onRemove: @escaping (String) -> Void,
    ) {
        self.title = title
        self.help = help
        self.state = state
        self.isDisabled = isDisabled
        self.onAmountChange = onAmountChange
        self.onAddOptional = onAddOptional
        self.onRemove = onRemove
    }

    var body: some View {
        Section {
            ForEach(state.rows) { row in
                rowView(row)
            }

            if !state.availableOptionalDefinitions.isEmpty, !isDisabled {
                Menu {
                    ForEach(state.availableOptionalDefinitions) { definition in
                        Button {
                            onAddOptional(definition.code)
                        } label: {
                            Text(
                                String(
                                    format: String(localized: "library.editor.nutrient.optional.label"),
                                    definition.name,
                                    definition.unit,
                                ),
                            )
                        }
                    }
                } label: {
                    Label(
                        String(localized: "library.editor.optionalAdd"),
                        systemImage: "plus.circle",
                    )
                }
                .accessibilityIdentifier("library.nutrient.add")
            }
        } header: {
            Text(title)
        } footer: {
            if let help {
                Text(help)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func rowView(_ row: NutrientEditorRow) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                nutrientLabel(row)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                amountField(row)
                    .frame(width: 96)
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                nutrientLabel(row)
                amountField(row)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !row.isRequired, !isDisabled {
                Button(role: .destructive) {
                    onRemove(row.code)
                } label: {
                    Label(
                        String(format: String(localized: "library.nutrient.remove"), row.name),
                        systemImage: "trash",
                    )
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("library.nutrient.\(row.code).remove")
            }
        }
    }

    private func nutrientLabel(_ row: NutrientEditorRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Text(row.name)
                .fixedSize(horizontal: false, vertical: true)
            if row.isRequired {
                Text(String(localized: "library.common.required"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Spacing.s)
                    .padding(.vertical, Spacing.xxs)
                    .background(.quaternary, in: Capsule())
                    .accessibilityLabel(String(localized: "library.common.required"))
            }
        }
    }

    private func amountField(_ row: NutrientEditorRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            TextField(
                "0",
                text: Binding(
                    get: {
                        guard focusedNutrient != row.code, !row.amount.isEmpty else {
                            return row.amount
                        }
                        let formatted = DisplayNumberFormat.decimal(row.amount)
                        return formatted == "—" ? row.amount : formatted
                    },
                    set: {
                        if FocusAwareAmountText.shouldStore(
                            incoming: $0, current: row.amount,
                            isFocused: focusedNutrient == row.code,
                        ) {
                            onAmountChange($0, row.code)
                        }
                    },
                ),
            )
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .focused($focusedNutrient, equals: row.code)
            .disabled(isDisabled)
            .accessibilityLabel(
                String(
                    format: String(localized: "library.editor.nutrient.accessibility"),
                    row.name,
                    row.unit,
                ),
            )
            .accessibilityIdentifier("library.nutrient.\(row.code).field")

            Text(row.unit)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}
