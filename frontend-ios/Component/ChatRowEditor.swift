import CalCoCore
import SwiftUI

struct ChatRowEditor: View {
    let view: ChatEditorView
    let send: (ChatEditorEvent) -> Void

    var body: some View {
        NavigationStack {
            Form {
                if let error = view.error {
                    Section {
                        Notice(message: error, tone: .error, messageIdentifier: "chat.editor.error")
                    }
                }
                identity
                if !view.isFood {
                    portion
                }
                if view.isFood {
                    servings
                    defaultPortion
                }
                nutrients
                Section {
                    Button(String(localized: "chat.editor.remove"), role: .destructive) {
                        send(.remove)
                    }
                    .accessibilityIdentifier("chat.editor.remove")
                }
                .listRowBackground(FamilyPalette.card)
            }
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
            .navigationTitle(
                view.isFood ? String(localized: "chat.editor.food.title") :
                    String(localized: "chat.editor.log.title"),
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "diary.common.cancel")) { send(.cancel) }
                        .accessibilityIdentifier("chat.editor.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "chat.editor.done")) { send(.done) }
                        .accessibilityIdentifier("chat.editor.done")
                }
            }
        }
    }

    private var identity: some View {
        Section {
            if view.canEditValues {
                TextField(
                    String(localized: "assistant.draft.name"),
                    text: text(view.name) { .name($0) },
                )
                .accessibilityIdentifier("chat.editor.name")
                TextField(
                    String(localized: "assistant.draft.brand"),
                    text: text(view.brand) { .brand($0) },
                )
                .accessibilityIdentifier("chat.editor.brand")
                if view.isFood {
                    TextField(
                        String(localized: "library.editor.categories"),
                        text: text(view.categories) { .categories($0) },
                    )
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("chat.editor.categories")
                    TextField(
                        String(localized: "chat.food.barcode"),
                        text: text(view.barcode) { .barcode($0) },
                    )
                    .keyboardType(.numberPad)
                    .monospacedDigit()
                    .accessibilityIdentifier("chat.editor.barcode")
                }
            } else {
                Text(verbatim: view.name)
            }
        }
        .listRowBackground(FamilyPalette.card)
    }

    private var portion: some View {
        Section {
            LabeledContent(String(localized: "chat.editor.amount")) {
                HStack(spacing: Spacing.s) {
                    numberField(
                        String(localized: "chat.editor.amount"),
                        text: text(view.amount) { .amount($0) },
                    )
                    .accessibilityIdentifier("chat.editor.amount")
                    Text(verbatim: view.amountUnit)
                        .foregroundStyle(.secondary)
                }
            }
            Picker(String(localized: "library.adHoc.slot"), selection: Binding(
                get: { view.slot },
                set: { slot in
                    if let slot {
                        send(.slot(slot))
                    }
                },
            )) {
                if view.slot == nil {
                    Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
                }
                ForEach(view.slots, id: \.code) { slot in
                    Text(slot.label).tag(MealSlot(code: slot.code))
                }
            }
            .accessibilityIdentifier("chat.editor.slot")
            DatePicker(
                String(localized: "library.adHoc.date"),
                selection: Binding(
                    get: { DiaryDayText.date(view.date) ?? Date() },
                    set: { send(.date(DiaryDayText.day($0))) },
                ),
                displayedComponents: .date,
            )
            .environment(\.calendar, .gregorianInCurrentTimeZone)
            .accessibilityIdentifier("chat.editor.date")
        }
        .listRowBackground(FamilyPalette.card)
    }

    private var servings: some View {
        Section(String(localized: "assistant.draft.servings")) {
            ForEach(Array(view.servings.enumerated()), id: \.offset) { index, serving in
                HStack(spacing: Spacing.s) {
                    TextField(String(localized: "library.editor.serving.unit"), text: Binding(
                        get: { serving.code },
                        set: { send(.servingUnit(index: UInt32(index), unit: $0)) },
                    ))
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("chat.editor.serving.\(index).unit")
                    numberField(String(localized: "library.editor.serving.grams"), text: Binding(
                        get: { serving.label },
                        set: { send(.servingGrams(index: UInt32(index), grams: $0)) },
                    ))
                    .accessibilityIdentifier("chat.editor.serving.\(index).grams")
                    Text(verbatim: "g").foregroundStyle(.secondary)
                    Button {
                        send(.removeServing(UInt32(index)))
                    } label: {
                        Image(systemName: "minus.circle")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(String(localized: "library.editor.serving.remove"))
                }
            }
            Button(String(localized: "library.editor.serving.add")) { send(.addServing) }
                .accessibilityIdentifier("chat.editor.serving.add")
        }
        .listRowBackground(FamilyPalette.card)
    }

    private var defaultPortion: some View {
        Section(String(localized: "assistant.draft.defaultPortion")) {
            HStack(spacing: Spacing.s) {
                TextField(
                    String(localized: "library.editor.quantity"),
                    text: text(view.defaultQuantity) { .defaultQuantity($0) },
                )
                .keyboardType(.decimalPad)
                .monospacedDigit()
                .accessibilityIdentifier("chat.editor.defaultQuantity")
                Picker(String(localized: "library.editor.unit"), selection: Binding(
                    get: { view.defaultUnit },
                    set: { send(.defaultUnit($0)) },
                )) {
                    ForEach(view.portionUnits, id: \.self) { unit in
                        Text(verbatim: unit).tag(unit)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("chat.editor.defaultUnit")
            }
        }
        .listRowBackground(FamilyPalette.card)
    }

    private var nutrients: some View {
        Section(
            view.isFood ? String(localized: "assistant.draft.per100g") : String(localized: "chat.editor.total"),
        ) {
            ForEach(view.nutrients, id: \.code) { nutrient in
                LabeledContent(nutrient.label) {
                    HStack(spacing: Spacing.s) {
                        if view.canEditValues {
                            numberField(nutrient.label, text: Binding(
                                get: { nutrient.text },
                                set: { send(.nutrient(code: nutrient.code, text: $0)) },
                            ))
                            .accessibilityIdentifier("chat.editor.nutrient.\(nutrient.code)")
                        } else {
                            Text(verbatim: nutrient.text).numeral(.body)
                        }
                        Text(verbatim: nutrient.unit).foregroundStyle(.secondary)
                    }
                }
            }
            if view.canEditValues, !view.nutrientChoices.isEmpty {
                Menu(String(localized: "chat.editor.addNutrient")) {
                    ForEach(view.nutrientChoices, id: \.code) { nutrient in
                        Button(nutrient.label) { send(.addNutrient(nutrient.code)) }
                    }
                }
                .accessibilityIdentifier("chat.editor.addNutrient")
            }
        }
        .listRowBackground(FamilyPalette.card)
    }

    /// A field writes its text once more as it goes away, after the editor's state is gone.
    private func text(
        _ value: String, changed: @escaping (String) -> ChatEditorEvent,
    ) -> Binding<String> {
        Binding(
            get: { value },
            set: {
                if $0 != value {
                    send(changed($0))
                }
            },
        )
    }

    private func numberField(_ label: String, text: Binding<String>) -> some View {
        TextField(label, text: text, prompt: Text(verbatim: "0"))
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .accessibilityLabel(label)
    }
}
