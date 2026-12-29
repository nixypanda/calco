import CalCoCore
import SwiftUI

struct NutrientEditor: View {
    let title: String
    let rows: [FoodEditorRowView]
    let choices: [Choice]
    let isDisabled: Bool
    let send: (FoodEditorEvent) -> Void

    var body: some View {
        Section {
            ForEach(Array(rows.enumerated()), id: \.element.key) { index, row in
                rowView(row, at: UInt32(index))
            }

            if !choices.isEmpty, !isDisabled {
                Menu {
                    ForEach(choices, id: \.code) { choice in
                        Button {
                            send(.addNutrient)
                            send(.nutrientCode(index: UInt32(rows.count), code: choice.code))
                        } label: {
                            Text(choice.label)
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
        }
    }

    private func rowView(_ row: FoodEditorRowView, at index: UInt32) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                nutrientLabel(row)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                amountField(row, at: index)
                    .frame(width: 96)
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                nutrientLabel(row)
                amountField(row, at: index)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !row.required, !isDisabled {
                Button(role: .destructive) {
                    send(.removeNutrient(index))
                } label: {
                    Label(
                        String(format: String(localized: "library.nutrient.remove"), row.label),
                        systemImage: "trash",
                    )
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("library.nutrient.\(row.key).remove")
            }
        }
    }

    private func nutrientLabel(_ row: FoodEditorRowView) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Text(row.label)
                .fixedSize(horizontal: false, vertical: true)
            if row.required {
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

    private func amountField(_ row: FoodEditorRowView, at index: UInt32) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            AmountField(
                label: String(
                    format: String(localized: "library.editor.nutrient.accessibility"),
                    row.label,
                    row.unit,
                ),
                prompt: "0",
                value: row.amount,
                alignment: .trailing,
            ) { send(.nutrientAmount(index: index, amount: $0)) }
                .disabled(isDisabled)
                .accessibilityIdentifier("library.nutrient.\(row.key).field")

            Text(row.unit)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}
