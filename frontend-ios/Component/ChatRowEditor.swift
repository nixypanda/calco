import ComposableArchitecture
import Foundation
import SwiftUI

/// Edits one row of the chat card. Nothing is written to the server here.
@Reducer
public struct ChatRowEditor {
    public struct NutrientField: Equatable, Identifiable, Sendable {
        public let code: String
        public let unit: String
        /// Exact value behind the rounded text, so repeated amount changes don't drift.
        var value: Decimal?
        public var text: String

        public var id: String {
            code
        }

        init(code: String, unit: String, value: Decimal?) {
            self.code = code
            self.unit = unit
            self.value = value
            text = value.map { DisplayNumberFormat.decimal($0) } ?? ""
        }
    }

    public struct ServingField: Equatable, Identifiable, Sendable {
        public let unit: String
        public var grams: String

        public var id: String {
            unit
        }
    }

    public enum Subject: Equatable, Sendable {
        case food(ChatCardFood)
        case log(id: Int, ChatCardLog)
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        let subject: Subject
        let today: LocalDiaryDate
        public var name: String
        public var brand: String
        public var nutrients: [NutrientField]
        public var servings: [ServingField] = []
        public var amount = ""
        public var date: LocalDiaryDate
        public var mealSlot: MealSlot?
        public var error: String?
        var scaledAmount: Decimal?

        init(food: ChatCardFood, today: LocalDiaryDate) {
            subject = .food(food)
            self.today = today
            date = today
            name = food.draft.name
            brand = food.draft.brand ?? ""
            let known = food.draft.nutrients.map(\.code)
            let missing = CustomFoodNutrientCodes.required.filter { !known.contains($0) }
            nutrients = food.draft.nutrients.map {
                NutrientField(
                    code: $0.code,
                    unit: ChatNutrientUnit.unit(for: $0.code),
                    value: CatalogDecimal.parseNonNegative($0.amountPer100g),
                )
            } + missing.map { NutrientField(code: $0, unit: ChatNutrientUnit.unit(for: $0), value: nil) }
            servings = food.draft.servings.map { ServingField(unit: $0.unit, grams: $0.gramsPerUnit) }
        }

        init(logID: Int, log: ChatCardLog, today: LocalDiaryDate) {
            subject = .log(id: logID, log)
            self.today = today
            date = log.logDate
            mealSlot = log.mealSlot
            name = log.name
            brand = log.brand ?? ""
            amount = log.quantity.amount
            scaledAmount = CatalogDecimal.parseNonNegative(log.quantity.amount).flatMap { $0 > 0 ? $0 : nil }
            nutrients = log.nutrients.map {
                NutrientField(code: $0.code, unit: $0.unit, value: CatalogDecimal.parseNonNegative($0.amount))
            }
        }

        var isFood: Bool {
            if case .food = subject {
                true
            } else {
                false
            }
        }

        /// Only a one-off log stores its own name and nutrients; the others take them from the food.
        var canEditValues: Bool {
            switch subject {
            case .food: true
            case let .log(_, log): log.item == .oneOff
            }
        }

        var quantityUnit: String {
            guard case let .log(_, log) = subject else { return "" }
            return log.quantity.unit
        }
    }

    public enum Action: Equatable, Sendable {
        case nameChanged(String)
        case brandChanged(String)
        case amountChanged(String)
        case nutrientChanged(code: String, String)
        case servingChanged(unit: String, String)
        case dateChanged(LocalDiaryDate)
        case mealSlotChanged(MealSlot)
        case doneTapped
        case cancelTapped
        case removeTapped
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case foodEdited(ChatCardFood)
        case logEdited(id: Int, ChatCardLog)
        case removed(AssistantChat.RowID)
    }

    @Dependency(\.dismiss) private var dismiss

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            state.error = nil
            switch action {
            case let .nameChanged(name):
                state.name = name
            case let .brandChanged(brand):
                state.brand = brand
            case let .amountChanged(amount):
                state.amount = amount
                scaleNutrients(&state)
            case let .nutrientChanged(code, text):
                guard let index = state.nutrients.firstIndex(where: { $0.code == code }),
                      state.nutrients[index].text != text else { return .none }
                state.nutrients[index].text = text
                state.nutrients[index].value = CatalogDecimal.parseNonNegative(text)
            case let .servingChanged(unit, grams):
                guard let index = state.servings.firstIndex(where: { $0.unit == unit }) else { return .none }
                state.servings[index].grams = grams
            case let .dateChanged(date):
                state.date = date
            case let .mealSlotChanged(slot):
                state.mealSlot = slot
            case .cancelTapped:
                return .run { _ in await dismiss() }
            case .removeTapped:
                let row: AssistantChat.RowID = switch state.subject {
                case let .food(food): .food(food.id)
                case let .log(id, _): .log(id)
                }
                return .concatenate(.send(.delegate(.removed(row))), .run { _ in await dismiss() })
            case .doneTapped:
                switch Self.edited(state) {
                case let .success(delegate):
                    return .concatenate(.send(.delegate(delegate)), .run { _ in await dismiss() })
                case let .failure(error):
                    state.error = error.message
                }
            case .delegate:
                break
            }
            return .none
        }
    }

    private func scaleNutrients(_ state: inout State) {
        guard let amount = parsePositiveLogAmount(state.amount), let previous = state.scaledAmount else { return }
        state.scaledAmount = amount
        state.nutrients = state.nutrients.map {
            NutrientField(code: $0.code, unit: $0.unit, value: $0.value.map { $0 * amount / previous })
        }
    }

    struct ValidationError: Error {
        let message: String
    }

    private static func edited(_ state: State) -> Result<Delegate, ValidationError> {
        let name = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return .failure(ValidationError(message: String(localized: "library.editor.error.name")))
        }
        for field in state.nutrients {
            let isBlank = field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let isRequired = CustomFoodNutrientCodes.required.contains(field.code) && state.isFood
            if field.value == nil, !isBlank || isRequired {
                return .failure(ValidationError(message: String(
                    format: String(localized: "chat.editor.error.nutrient"), logNutritionLabel(for: field.code),
                )))
            }
        }
        let trimmedBrand = state.brand.trimmingCharacters(in: .whitespacesAndNewlines)
        let brand = trimmedBrand.isEmpty ? nil : trimmedBrand

        switch state.subject {
        case let .food(food):
            var servings: [AssistantDraftServing] = []
            for serving in state.servings {
                guard let grams = parsePositiveLogAmount(serving.grams) else {
                    return .failure(ValidationError(message: String(
                        format: String(localized: "library.editor.error.servingGrams"), serving.unit,
                    )))
                }
                servings.append(AssistantDraftServing(
                    unit: serving.unit, gramsPerUnit: CatalogDecimal.canonical(grams),
                ))
            }
            var edited = food
            edited.draft = AssistantFoodDraftPayload(
                name: name,
                brand: brand,
                categories: food.draft.categories,
                defaultQuantity: food.draft.defaultQuantity,
                defaultUnit: food.draft.defaultUnit,
                nutrients: state.nutrients.compactMap { field in
                    field.value.map {
                        AssistantDraftNutrient(code: field.code, amountPer100g: CatalogDecimal.canonical($0))
                    }
                },
                servings: servings,
            )
            return .success(.foodEdited(edited))

        case let .log(id, log):
            if let error = validateLogAmount(state.amount) {
                return .failure(ValidationError(message: error.message))
            }
            var edited = log
            edited.logDate = state.date
            edited.mealSlot = state.mealSlot
            edited.quantity = NutritionQuantity(amount: wireLogAmount(state.amount), unit: log.quantity.unit)
            edited.nutrients = state.nutrients.compactMap { field in
                field.value.map {
                    NutrientAmountValue(code: field.code, amount: CatalogDecimal.canonical($0), unit: field.unit)
                }
            }
            if state.canEditValues {
                edited.name = name
                edited.brand = brand
            }
            return .success(.logEdited(id: id, edited))
        }
    }
}

enum ChatNutrientUnit {
    /// Drafts carry codes only, and every code ends in its unit: `SODIUM_MG`, `ENERGY_KCAL`.
    static func unit(for code: String) -> String {
        switch code.split(separator: "_").last {
        case "KCAL": "kcal"
        case "G": "g"
        case "MG": "mg"
        case "UG": "ug"
        default: ""
        }
    }
}

public extension ChatRowEditor {
    struct Content: View {
        @Bindable private var store: StoreOf<ChatRowEditor>

        public init(store: StoreOf<ChatRowEditor>) {
            self.store = store
        }

        public var body: some View {
            NavigationStack {
                Form {
                    if let error = store.error {
                        Section {
                            Notice(message: error, tone: .error, messageIdentifier: "chat.editor.error")
                        }
                    }
                    identity
                    if !store.isFood {
                        portion
                    }
                    if !store.servings.isEmpty {
                        servings
                    }
                    nutrients
                    Section {
                        Button(String(localized: "chat.editor.remove"), role: .destructive) {
                            store.send(.removeTapped)
                        }
                        .accessibilityIdentifier("chat.editor.remove")
                    }
                    .listRowBackground(FamilyPalette.card)
                }
                .scrollContentBackground(.hidden)
                .background(FamilyPalette.paper)
                .navigationTitle(
                    store
                        .isFood ? String(localized: "chat.editor.food.title") :
                        String(localized: "chat.editor.log.title"),
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) { store.send(.cancelTapped) }
                            .accessibilityIdentifier("chat.editor.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "chat.editor.done")) { store.send(.doneTapped) }
                            .accessibilityIdentifier("chat.editor.done")
                    }
                }
            }
        }

        private var identity: some View {
            Section {
                if store.canEditValues {
                    TextField(
                        String(localized: "assistant.draft.name"),
                        text: Binding(get: { store.name }, set: { store.send(.nameChanged($0)) }),
                    )
                    .accessibilityIdentifier("chat.editor.name")
                    TextField(
                        String(localized: "assistant.draft.brand"),
                        text: Binding(get: { store.brand }, set: { store.send(.brandChanged($0)) }),
                    )
                    .accessibilityIdentifier("chat.editor.brand")
                } else {
                    Text(verbatim: store.name)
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
                            text: Binding(get: { store.amount }, set: { store.send(.amountChanged($0)) }),
                        )
                        .accessibilityIdentifier("chat.editor.amount")
                        Text(verbatim: store.quantityUnit)
                            .foregroundStyle(.secondary)
                    }
                }
                Picker(String(localized: "library.adHoc.slot"), selection: Binding(
                    get: { store.mealSlot },
                    set: { slot in
                        if let slot {
                            store.send(.mealSlotChanged(slot))
                        }
                    },
                )) {
                    if store.mealSlot == nil {
                        Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
                    }
                    ForEach(MealSlot.allCases, id: \.self) { slot in
                        Text(DiaryLabels.mealSlotName(slot)).tag(MealSlot?.some(slot))
                    }
                }
                .accessibilityIdentifier("chat.editor.slot")
                DatePicker(
                    String(localized: "library.adHoc.date"),
                    selection: Binding(
                        get: { DiaryDateConversion.date(from: store.date) ?? Date() },
                        set: {
                            if let day = DiaryDateConversion.day(from: $0) {
                                store.send(.dateChanged(day))
                            }
                        },
                    ),
                    displayedComponents: .date,
                )
                .accessibilityIdentifier("chat.editor.date")
            }
            .listRowBackground(FamilyPalette.card)
        }

        private var servings: some View {
            Section(String(localized: "assistant.draft.servings")) {
                ForEach(store.servings) { serving in
                    LabeledContent {
                        HStack(spacing: Spacing.s) {
                            numberField(serving.unit, text: Binding(
                                get: { serving.grams },
                                set: { store.send(.servingChanged(unit: serving.unit, $0)) },
                            ))
                            Text(verbatim: "g").foregroundStyle(.secondary)
                        }
                    } label: {
                        Text(verbatim: "1 \(serving.unit)")
                    }
                }
            }
            .listRowBackground(FamilyPalette.card)
        }

        private var nutrients: some View {
            Section(
                store.isFood ? String(localized: "assistant.draft.per100g") : String(localized: "chat.editor.total"),
            ) {
                ForEach(store.nutrients) { nutrient in
                    LabeledContent(logNutritionLabel(for: nutrient.code)) {
                        HStack(spacing: Spacing.s) {
                            if store.canEditValues {
                                numberField(logNutritionLabel(for: nutrient.code), text: Binding(
                                    get: { nutrient.text },
                                    set: { store.send(.nutrientChanged(code: nutrient.code, $0)) },
                                ))
                                .accessibilityIdentifier("chat.editor.nutrient.\(nutrient.code)")
                            } else {
                                Text(verbatim: nutrient.text).numeral(.body)
                            }
                            Text(verbatim: nutrient.unit).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listRowBackground(FamilyPalette.card)
        }

        private func numberField(_ label: String, text: Binding<String>) -> some View {
            TextField(label, text: text, prompt: Text(verbatim: "0"))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .accessibilityLabel(label)
        }
    }
}
