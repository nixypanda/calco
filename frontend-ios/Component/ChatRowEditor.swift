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
        public let id: Int
        public var unit: String
        public var grams: String
    }

    public enum Subject: Equatable, Sendable {
        case food(ChatCardFood)
        case log(ChatCardLog)
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        let subject: Subject
        let today: LocalDiaryDate
        let requestContext: RequestContext
        public var name: String
        public var brand: String
        public var nutrients: [NutrientField]
        public var servings: [ServingField] = []
        public var categories = ""
        public var defaultQuantity = ""
        public var defaultUnit = "g"
        public var barcode = ""
        /// Every nutrient CalCo stores, for adding one the food doesn't have yet.
        public var definitions: [NutrientDefinition] = []
        public var amount = ""
        public var date: LocalDiaryDate
        public var mealSlot: MealSlot?
        public var error: String?
        var scaledAmount: Decimal?

        init(food: ChatCardFood, today: LocalDiaryDate, requestContext: RequestContext) {
            subject = .food(food)
            self.today = today
            self.requestContext = requestContext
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
            servings = food.draft.servings.enumerated().map {
                ServingField(id: $0.offset, unit: $0.element.unit, grams: $0.element.gramsPerUnit)
            }
            categories = food.draft.categories.joined(separator: ", ")
            defaultQuantity = food.draft.defaultQuantity ?? ""
            defaultUnit = food.draft.defaultUnit ?? "g"
            barcode = food.draft.barcode ?? ""
        }

        init(log: ChatCardLog, today: LocalDiaryDate, requestContext: RequestContext) {
            subject = .log(log)
            self.today = today
            self.requestContext = requestContext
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
            case let .log(log): log.item == .oneOff
            }
        }

        var missingNutrients: [NutrientDefinition] {
            let shown = Set(nutrients.map(\.code))
            return definitions.filter { !shown.contains($0.code) }
        }

        /// What the default portion can be measured in.
        var portionUnits: [String] {
            var units = ["g"]
            for unit in servings.map({ $0.unit.trimmingCharacters(in: .whitespacesAndNewlines) })
                where !unit.isEmpty && !units.contains(unit)
            {
                units.append(unit)
            }
            return units
        }

        var quantityUnit: String {
            guard case let .log(log) = subject else { return "" }
            return log.quantity.unit
        }
    }

    public enum Action: Equatable, Sendable {
        case appeared
        case definitionsLoaded([NutrientDefinition])
        case nameChanged(String)
        case brandChanged(String)
        case amountChanged(String)
        case nutrientChanged(code: String, String)
        case nutrientAdded(NutrientDefinition)
        case categoriesChanged(String)
        case defaultQuantityChanged(String)
        case defaultUnitChanged(String)
        case barcodeChanged(String)
        case servingAdded
        case servingUnitChanged(id: Int, String)
        case servingChanged(id: Int, String)
        case servingRemoved(id: Int)
        case dateChanged(LocalDiaryDate)
        case mealSlotChanged(MealSlot)
        case doneTapped
        case cancelTapped
        case removeTapped
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case foodEdited(ChatCardFood)
        case logEdited(ChatCardLog)
        case removed(AssistantChat.RowID)
    }

    @Dependency(\.dismiss) private var dismiss
    @Dependency(\.customFoodEditorClient) private var foodClient

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .appeared, .definitionsLoaded: break
            default: state.error = nil
            }
            switch action {
            case .appeared:
                guard state.canEditValues, state.definitions.isEmpty else { return .none }
                return .run { [context = state.requestContext] send in
                    // Without the list only adding a nutrient is unavailable.
                    guard let definitions = try? await foodClient.definitions(context) else { return }
                    await send(.definitionsLoaded(definitions))
                }
            case let .definitionsLoaded(definitions):
                state.definitions = definitions
            case let .nutrientAdded(definition):
                guard !state.nutrients.contains(where: { $0.code == definition.code }) else { return .none }
                state.nutrients.append(NutrientField(code: definition.code, unit: definition.unit, value: nil))
            case let .categoriesChanged(text):
                state.categories = text
            case let .defaultQuantityChanged(text):
                state.defaultQuantity = text
            case let .defaultUnitChanged(unit):
                state.defaultUnit = unit
            case let .barcodeChanged(text):
                state.barcode = text
            case .servingAdded:
                state.servings.append(ServingField(
                    id: (state.servings.map(\.id).max() ?? -1) + 1, unit: "", grams: "",
                ))
            case let .servingUnitChanged(id, unit):
                guard let index = state.servings.firstIndex(where: { $0.id == id }) else { return .none }
                if state.defaultUnit == state.servings[index].unit {
                    state.defaultUnit = unit
                }
                state.servings[index].unit = unit
            case let .servingRemoved(id):
                state.servings.removeAll { $0.id == id }
                if !state.portionUnits.contains(state.defaultUnit) {
                    state.defaultUnit = "g"
                    state.defaultQuantity = ""
                }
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
            case let .servingChanged(id, grams):
                guard let index = state.servings.firstIndex(where: { $0.id == id }) else { return .none }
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
                case let .log(log): .log(log.id)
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
        guard !isTooLong(state) else {
            return .failure(ValidationError(message: String(localized: "chat.editor.error.tooLong")))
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
        if state.canEditValues,
           let field = state.nutrients.first(where: { ($0.value ?? 0) > CatalogDecimal.maximumNutrientAmount })
        {
            return .failure(ValidationError(message: String(
                format: String(localized: "library.nutrient.tooLarge"), logNutritionLabel(for: field.code),
            )))
        }
        let trimmedBrand = state.brand.trimmingCharacters(in: .whitespacesAndNewlines)
        let brand = trimmedBrand.isEmpty ? nil : trimmedBrand

        switch state.subject {
        case let .food(food):
            return editedFood(food, name: name, brand: brand, state).map(Delegate.foodEdited)

        case let .log(log):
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
            return .success(.logEdited(edited))
        }
    }

    /// The chat API refuses a card over these limits, so one long row would fail every later message.
    private static func isTooLong(_ state: State) -> Bool {
        let categories = CustomFoodFormValues.parseCategories(state.categories)
        return max(state.name.count, state.brand.count) > 500
            || categories.count > 50 || categories.contains { $0.count > 200 }
            || state.servings.count > 50 || state.servings.contains { $0.unit.count > 100 }
    }

    private static func editedFood(
        _ food: ChatCardFood, name: String, brand: String?, _ state: State,
    ) -> Result<ChatCardFood, ValidationError> {
        var servings: [AssistantDraftServing] = []
        for serving in state.servings {
            let unit = serving.unit.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !unit.isEmpty else {
                return .failure(ValidationError(message: String(localized: "library.editor.error.servingUnit")))
            }
            guard unit != "g", !servings.contains(where: { $0.unit == unit }) else {
                return .failure(ValidationError(message: String(
                    format: String(localized: "library.editor.error.servingDuplicate"), unit,
                )))
            }
            guard let grams = parsePositiveLogAmount(serving.grams), grams <= 100_000 else {
                return .failure(ValidationError(message: String(
                    format: String(localized: "library.editor.error.servingGrams"), unit,
                )))
            }
            servings.append(AssistantDraftServing(unit: unit, gramsPerUnit: CatalogDecimal.canonical(grams)))
        }

        var portion: String?
        if !state.defaultQuantity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard !exceedsMaximumQuantity(state.defaultQuantity) else {
                return .failure(ValidationError(
                    message: String(localized: "library.editor.error.defaultAmountTooLarge"),
                ))
            }
            guard let amount = parsePositiveLogAmount(state.defaultQuantity) else {
                return .failure(ValidationError(message: String(localized: "library.editor.error.defaultAmount")))
            }
            portion = CatalogDecimal.canonical(amount)
        }

        let barcode = state.barcode.filter { !$0.isWhitespace && $0 != "-" }
        guard barcode.isEmpty || ((4 ... 24).contains(barcode.count) && barcode.allSatisfy(\.isASCIIDigit)) else {
            return .failure(ValidationError(message: String(localized: "chat.editor.error.barcode")))
        }

        var edited = food
        edited.draft = AssistantFoodDraftPayload(
            name: name,
            brand: brand,
            categories: CustomFoodFormValues.parseCategories(state.categories),
            defaultQuantity: portion,
            defaultUnit: portion.map { _ in state.defaultUnit.trimmingCharacters(in: .whitespacesAndNewlines) },
            barcode: barcode.isEmpty ? nil : barcode,
            nutrients: state.nutrients.compactMap { field in
                field.value.map {
                    AssistantDraftNutrient(code: field.code, amountPer100g: CatalogDecimal.canonical($0))
                }
            },
            servings: servings,
        )
        let old = Dictionary(
            food.draft.nutrients.map { ($0.code, CatalogDecimal.parseNonNegative($0.amountPer100g)) },
            uniquingKeysWith: { first, _ in first },
        )
        for field in state.nutrients
            where old[field.code] ?? nil != field.value && !edited.changedCodes.contains(field.code)
        {
            edited.changedCodes.append(field.code)
        }
        return .success(edited)
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        ("0" ... "9").contains(self)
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
                    if store.isFood {
                        servings
                        defaultPortion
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
                .task { store.send(.appeared) }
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
                        text: text(\.name) { .nameChanged($0) },
                    )
                    .accessibilityIdentifier("chat.editor.name")
                    TextField(
                        String(localized: "assistant.draft.brand"),
                        text: text(\.brand) { .brandChanged($0) },
                    )
                    .accessibilityIdentifier("chat.editor.brand")
                    if store.isFood {
                        TextField(
                            String(localized: "library.editor.categories"),
                            text: text(\.categories) { .categoriesChanged($0) },
                        )
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("chat.editor.categories")
                        TextField(
                            String(localized: "chat.food.barcode"),
                            text: text(\.barcode) { .barcodeChanged($0) },
                        )
                        .keyboardType(.numberPad)
                        .monospacedDigit()
                        .accessibilityIdentifier("chat.editor.barcode")
                    }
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
                            text: text(\.amount) { .amountChanged($0) },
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
                .environment(\.calendar, .gregorianInCurrentTimeZone)
                .accessibilityIdentifier("chat.editor.date")
            }
            .listRowBackground(FamilyPalette.card)
        }

        private var servings: some View {
            Section(String(localized: "assistant.draft.servings")) {
                ForEach(store.servings) { serving in
                    HStack(spacing: Spacing.s) {
                        TextField(String(localized: "library.editor.serving.unit"), text: Binding(
                            get: { serving.unit },
                            set: { store.send(.servingUnitChanged(id: serving.id, $0)) },
                        ))
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("chat.editor.serving.\(serving.id).unit")
                        numberField(String(localized: "library.editor.serving.grams"), text: Binding(
                            get: { serving.grams },
                            set: { store.send(.servingChanged(id: serving.id, $0)) },
                        ))
                        .accessibilityIdentifier("chat.editor.serving.\(serving.id).grams")
                        Text(verbatim: "g").foregroundStyle(.secondary)
                        Button {
                            store.send(.servingRemoved(id: serving.id))
                        } label: {
                            Image(systemName: "minus.circle")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(String(localized: "library.editor.serving.remove"))
                    }
                }
                Button(String(localized: "library.editor.serving.add")) { store.send(.servingAdded) }
                    .accessibilityIdentifier("chat.editor.serving.add")
            }
            .listRowBackground(FamilyPalette.card)
        }

        private var defaultPortion: some View {
            Section(String(localized: "assistant.draft.defaultPortion")) {
                HStack(spacing: Spacing.s) {
                    TextField(
                        String(localized: "library.editor.quantity"),
                        text: text(\.defaultQuantity) { .defaultQuantityChanged($0) },
                    )
                    .keyboardType(.decimalPad)
                    .monospacedDigit()
                    .accessibilityIdentifier("chat.editor.defaultQuantity")
                    Picker(String(localized: "library.editor.unit"), selection: Binding(
                        get: { store.defaultUnit },
                        set: { store.send(.defaultUnitChanged($0)) },
                    )) {
                        ForEach(store.portionUnits, id: \.self) { unit in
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
                if store.canEditValues, !store.missingNutrients.isEmpty {
                    Menu(String(localized: "chat.editor.addNutrient")) {
                        ForEach(store.missingNutrients) { definition in
                            Button(definition.name) { store.send(.nutrientAdded(definition)) }
                        }
                    }
                    .accessibilityIdentifier("chat.editor.addNutrient")
                }
            }
            .listRowBackground(FamilyPalette.card)
        }

        /// A field writes its text once more as it goes away, after the editor's state is gone.
        private func text(
            _ value: KeyPath<ChatRowEditor.State, String>,
            changed: @escaping (String) -> ChatRowEditor.Action,
        ) -> Binding<String> {
            Binding(
                get: { store.state[keyPath: value] },
                set: {
                    if $0 != store.state[keyPath: value] {
                        store.send(changed($0))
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
}
