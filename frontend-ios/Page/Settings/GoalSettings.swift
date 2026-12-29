import CalCoCore
import SwiftUI

struct GoalSettings: View {
    let view: GoalsView
    let page: PageContext
    let send: @MainActor (GoalsEvent) -> Void
    @FocusState private var focusedField: GoalField?

    private static let stepButtonSize: CGFloat = 44

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Fits "9999" so the steppers line up whatever each row's value is.
    @ScaledMetric(relativeTo: .title3) private var gramsWidth: CGFloat = 52

    var body: some View {
        Form {
            LoadedSections(
                status: view.status, identifier: "settings.goals", loading: String(localized: "settings.loading"),
            ) {
                Section { calorieEditor }
                    .listRowBackground(FamilyPalette.card)
                Section {
                    macroRows
                    if let error = view.error {
                        Notice(message: error, tone: .error, messageIdentifier: "settings.goals.validationError")
                    }
                } footer: {
                    Text(String(localized: "settings.goals.historicalNote"))
                }
                .listRowBackground(FamilyPalette.card)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .accessibilityIdentifier("settings.goals")
        .navigationTitle(String(localized: "settings.goals.title"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "settings.goals.back", isBusy: view.busy)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button { send(.submit) } label: {
                    SaveButtonLabel(title: String(localized: "settings.goals.save"), isBusy: view.busy)
                }
                .disabled(!view.canSave)
                .accessibilityIdentifier("settings.goals.save")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(String(localized: "diary.editor.keyboardDone")) {
                    focusedField = nil
                }
                .accessibilityIdentifier("settings.keyboard.done")
            }
        }
    }

    private func goalBinding(_ field: GoalField) -> Binding<String> {
        Binding(
            get: {
                switch field {
                case .calories: view.calories
                case .protein: view.protein
                case .fat: view.fat
                }
            },
            set: { send(.set(field: field, value: $0)) },
        )
    }

    private var calorieEditor: some View {
        VStack(spacing: Spacing.xs) {
            Text(String(localized: "settings.goals.caloriesPerDay"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            HStack(spacing: Spacing.s) {
                stepButton(.calories, isUp: false)
                goalTextField(.calories)
                    .heroNumeral()
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.5)
                stepButton(.calories, isUp: true)
            }
            Text(String(localized: "settings.goals.caloriesHint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var macroRows: some View {
        MacroSplitBar(shares: view.macroShares)
            .listRowSeparator(.hidden)
        macroRow(.protein, field: .protein, share: 0)
        macroRow(.carbs, field: nil, share: 1)
        macroRow(.fat, field: .fat, share: 2)
    }

    @ViewBuilder
    private func macroRow(_ macro: WidgetMacro, field: GoalField?, share: Int) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.s))
            : AnyLayout(HStackLayout(spacing: Spacing.s))
        layout {
            HStack(spacing: Spacing.s) {
                MacroDot(color: MacroPalette.color(macro))
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(macro.name)
                        .font(.body.weight(.semibold))
                    if view.shares.indices.contains(share) {
                        Text(view.shares[share])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let field {
                HStack(spacing: Spacing.s) {
                    stepButton(field, isUp: false)
                    gramsLabel {
                        goalTextField(field)
                            .multilineTextAlignment(.trailing)
                            .frame(width: gramsWidth)
                    }
                    stepButton(field, isUp: true)
                }
            } else {
                gramsLabel {
                    Text(view.carbs)
                        .accessibilityLabel(String(localized: "settings.goals.carbs"))
                        .accessibilityValue(view.carbs)
                        .accessibilityIdentifier("settings.goals.carbs")
                }
                .padding(.trailing, Self.stepButtonSize + Spacing.s)
            }
        }
        .frame(minHeight: 44)
    }

    private func gramsLabel(@ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
            value()
                .numeral(.title3, weight: .bold)
            Text(verbatim: "g")
                .font(.subheadline)
                .fixedSize()
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func goalTextField(_ field: GoalField) -> some View {
        TextField(field.accessibilityTitle, text: goalBinding(field))
            .keyboardType(.decimalPad)
            .focused($focusedField, equals: field)
            .disabled(view.busy)
            .labelsHidden()
            .accessibilityLabel(field.accessibilityTitle)
            .accessibilityIdentifier(field.identifier)
    }

    private func stepButton(
        _ field: GoalField,
        isUp: Bool,
    ) -> some View {
        Button {
            send(.step(field: field, up: isUp))
        } label: {
            Image(systemName: isUp ? "plus" : "minus")
                .font(.body.weight(.semibold))
                .foregroundStyle(FamilyPalette.accentInk)
                .frame(width: Self.stepButtonSize, height: Self.stepButtonSize)
                .background(FamilyPalette.accentSoft, in: Circle())
        }
        // Without a style of its own, a tap anywhere in the row fires both buttons.
        .buttonStyle(.borderless)
        .buttonRepeatBehavior(.enabled)
        .disabled(view.busy)
        .accessibilityLabel(String(
            format: isUp
                ? String(localized: "settings.goals.increase")
                : String(localized: "settings.goals.decrease"),
            field.shortName,
        ))
        .accessibilityIdentifier("\(field.identifier).\(isUp ? "increase" : "decrease")")
    }
}

private extension GoalField {
    var identifier: String {
        switch self {
        case .calories: "settings.goals.calories"
        case .protein: "settings.goals.protein"
        case .fat: "settings.goals.fat"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .calories: String(localized: "settings.goals.calories")
        case .protein: String(localized: "settings.goals.protein")
        case .fat: String(localized: "settings.goals.fat")
        }
    }

    var shortName: String {
        switch self {
        case .calories: String(localized: "meals.nutrient.energy")
        case .protein: WidgetMacro.protein.name
        case .fat: WidgetMacro.fat.name
        }
    }
}
