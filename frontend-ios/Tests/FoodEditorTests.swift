@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class FoodEditorTests {
    private let accountID = "account-a"
    private let generation: UInt64 = 42
    private let presentationID = UUID(100)

    private static func food(servings: [CustomFoodServing]) -> CustomFood {
        CustomFood(
            id: "food-1", name: "Oats", defaultQuantity: "100", defaultUnit: "g",
            nutrients: LibraryTestFixtures.food(id: "food-1").nutrients,
            servings: servings,
        )
    }

    private static var servingFood: CustomFood {
        food(servings: [.init(unit: "portion", gramsPerUnit: "50")])
    }

    private func makeStore(
        mode: CustomFoodEditorMode = .edit(id: "food-1"),
        food: CustomFood? = nil,
    ) -> TestStore<FoodEditor.State, FoodEditor.Action> {
        let fixture = food ?? Self.servingFood
        return TestStore(initialState: FoodEditor.State(
            mode: mode, accountID: accountID, generation: generation, presentationID: presentationID,
        )) { FoodEditor() } withDependencies: {
            $0.uuid = .incrementing
            $0.customFoodEditorClient = .init(
                definitions: { _ in LibraryTestFixtures.definitions },
                customFood: { _, _ in fixture },
                create: { _, _ in Issue.record("Unexpected POST"); return "unexpected" },
                update: { _, _, _ in Issue.record("Unexpected PUT"); return "unexpected" },
            )
        }
    }

    private func load(
        _ store: TestStore<FoodEditor.State, FoodEditor.Action>,
        requestID: UUID = UUID(0), servingStart: Int = 1, food: CustomFood? = nil,
    ) async {
        let fixture = food ?? Self.servingFood
        let loadedFood = store.state.mode.isCreate ? nil : fixture
        await store.send(.load) {
            $0.loadRequestID = requestID
            $0.loadPhase = .loading
        }
        await store.receive(.loadCompleted(
            requestID: requestID, context: store.state.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: loadedFood)),
        )) {
            $0.loadRequestID = nil
            $0.loadPhase = .loaded
            if let loadedFood {
                $0.name = loadedFood.name
                $0.brand = loadedFood.brand ?? ""
                $0.categoriesText = loadedFood.categories.joined(separator: ", ")
                $0.defaultQuantity = loadedFood.defaultQuantity ?? ""
                $0.defaultUnit = loadedFood.defaultUnit ?? ""
                $0.sourceURL = loadedFood.sourceURL
                $0.servings = loadedFood.servings.enumerated().map {
                    .init(
                        id: UUID($0.offset + servingStart).uuidString.lowercased(),
                        unit: $0.element.unit,
                        gramsPerUnit: ServingAmountText.preservedLoaded($0.element.gramsPerUnit),
                    )
                }
            }
            $0.nutrientEditor = NutrientEditorState(
                definitions: LibraryTestFixtures.definitions, initial: loadedFood?.nutrientsPer100g ?? [],
            )
            if loadedFood != nil {
                let saved = $0.formValues()
                $0.savedValues = saved
            }
        }
    }

    private func submit(
        _ store: TestStore<FoodEditor.State, FoodEditor.Action>,
        requestID: UUID, savedID: String = "food-1",
    ) async {
        await store.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.isSaving = true
            $0.saveRequestID = requestID
        }
        await store.receive(.saveCompleted(
            requestID: requestID, context: store.state.requestContext, generation: generation,
            result: .success(savedID),
        )) {
            $0.saveRequestID = nil
            $0.isSaving = false
            $0.savedFoodID = savedID
            $0.isDirty = false
        }
        await store.receive(.delegate(.saved(
            id: savedID, generation: generation, presentationID: presentationID,
        )))
    }

    @Test func validationBlocksSaveWithoutCallingWrite() async throws {
        let createCount = LockIsolated(0)
        let capturedRequest = LockIsolated<CustomFoodWriteRequest?>(nil)
        let store = makeStore(mode: .create)
        store.dependencies.customFoodEditorClient.create = { _, request in
            createCount.withValue { $0 += 1 }
            capturedRequest.setValue(request)
            return "food-created"
        }
        await load(store)
        for code in CustomFoodNutrientCodes.required {
            #expect(store.state.nutrientEditor.rows.first { $0.code == code }?.amount == "")
        }
        await store.send(.nameChanged("Manual QA Food")) {
            $0.isDirty = true
            $0.name = "Manual QA Food"
        }
        let blankForm = store.state.formValues()
        let blankError: String
        switch blankForm.validate() {
        case let .failure(error):
            blankError = blankForm.errorMessage(error, definitions: LibraryTestFixtures.definitions)
        case .success:
            Issue.record("Blank required nutrients must not validate.")
            return
        }
        await store.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.submitError = blankError
        }
        #expect(createCount.value == 0, "A blank create form must not issue a POST.")

        for (code, amount) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"), ("CARBS_G", "10"), ("FAT_G", "2")] {
            await store.send(.nutrientAmountChanged(code: code, amount: amount)) {
                $0.nutrientEditor.setAmount(amount, for: code)
                $0.isDirty = true
                $0.submitError = nil
            }
        }
        await store.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.isSaving = true
            $0.saveRequestID = UUID(1)
        }
        await store.receive(.saveCompleted(
            requestID: UUID(1), context: store.state.requestContext, generation: generation,
            result: .success("food-created"),
        )) {
            $0.saveRequestID = nil
            $0.isSaving = false
            $0.savedFoodID = "food-created"
            $0.isDirty = false
        }
        await store.receive(.delegate(.saved(
            id: "food-created", generation: generation, presentationID: presentationID,
        )))
        #expect(createCount.value == 1)
        let request = try #require(capturedRequest.value)
        #expect(request.name == "Manual QA Food")
        let amounts = Dictionary(uniqueKeysWithValues: request.nutrients.map { ($0.code, $0.amountPer100g) })
        #expect(amounts.count == 4)
        #expect(amounts["ENERGY_KCAL"] == Decimal(100))
        #expect(amounts["PROTEIN_G"] == Decimal(4))
        #expect(amounts["CARBS_G"] == Decimal(10))
        #expect(amounts["FAT_G"] == Decimal(2))

        let legacyFood = Self.food(servings: [.init(unit: "slice", gramsPerUnit: "abc")])
        let legacy = makeStore(food: legacyFood)
        await load(legacy, food: legacyFood)
        let updates = LockIsolated(0)
        legacy.dependencies.customFoodEditorClient.update = { _, id, _ in
            updates.withValue { $0 += 1 }
            return id
        }
        let form = legacy.state.formValues()
        let error: CustomFoodFormError
        switch form.validate() {
        case let .failure(value):
            error = value
        case .success:
            Issue.record("Invalid legacy serving grams must not validate.")
            return
        }
        guard case let .servingGramsInvalid(unit) = error else {
            Issue.record("Expected servingGramsInvalid, got \(error).")
            return
        }
        #expect(unit == "slice")
        let expectedMessage = form.errorMessage(error, definitions: legacy.state.nutrientEditor.definitions)
        await legacy.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.submitError = expectedMessage
        }
        #expect(!legacy.state.isSaving)
        #expect(legacy.state.submitError == expectedMessage)
        #expect(updates.value == 0)
    }

    @Test func servingUpdateAndEmptyListSaveExpectedPayload() async throws {
        for unitOnly in [true, false] {
            let store = makeStore()
            let requests = LockIsolated<[CustomFoodWriteRequest]>([])
            store.dependencies.customFoodEditorClient.update = { _, id, request in
                requests.withValue { $0.append(request) }
                return id
            }
            await load(store)
            let row = try #require(store.state.servings.first)
            await store.send(.servingUpdated(
                id: row.id, unit: unitOnly ? "pack" : nil, gramsPerUnit: unitOnly ? nil : "80",
            )) {
                if unitOnly {
                    $0.servings[0].unit = "pack"
                } else {
                    $0.servings[0].gramsPerUnit = "80"
                }
                $0.isDirty = true
            }
            let requestID = UUID(store.state.servings.count + 1)
            await submit(store, requestID: requestID)
            let request = try #require(requests.value.first)
            #expect(requests.value.count == 1)
            #expect(request.servings.first?.unit == (unitOnly ? "pack" : row.unit))
            #expect(request.servings.first?.gramsPerUnit == Decimal(string: unitOnly ? row.gramsPerUnit : "80"))
        }

        let empty = makeStore()
        let requests = LockIsolated<[CustomFoodWriteRequest]>([])
        empty.dependencies.customFoodEditorClient.update = { _, id, request in
            requests.withValue { $0.append(request) }
            return id
        }
        await load(empty)
        let id = try #require(empty.state.servings.first).id
        await empty.send(.servingRemoved(id: id)) {
            $0.servings.removeAll { $0.id == id }
            $0.isDirty = true
        }
        await submit(empty, requestID: UUID(2))
        #expect(try #require(requests.value.first).servings.isEmpty)
    }

    @Test func servingAmountTextPreservationAndSanitization() {
        let preserved: [(String, String)] = [
            (" 50.125 ", "50.125"),
            ("50.124", "50.124"),
            ("50.50", "50.5"),
            ("50.00", "50"),
            (".5", "0.5"),
            ("1.", "1"),
            ("50,125", "50.125"),
            ("abc", "abc"),
            ("-1.234", "-1.234"),
            ("1.2.3", "1.2.3"),
            ("1.005", "1.005"),
            ("28.349523", "28.349523"),
            ("0.000001", "0.000001"),
            ("33.3333333", "33.333333"),
            ("", ""),
        ]
        for (raw, expected) in preserved {
            #expect(
                ServingAmountText.preservedLoaded(raw) == expected,
                "preservedLoaded(\(raw.debugDescription))",
            )
            #expect(
                DisplayNumberFormat.decimal(ServingAmountText.preservedLoaded(raw)) ==
                    DisplayNumberFormat.decimal(expected),
                "display formatting must round preservedLoaded(\(raw.debugDescription)) to 2dp",
            )
        }
        #expect(DisplayNumberFormat.decimal("28.349523") == "28.35")
        #expect(DisplayNumberFormat.decimal("33.333333") == "33.33")

        let sanitized: [(String, String?)] = [
            ("", ""),
            ("12", "12"),
            ("12.", "12."),
            ("12,3", "12,3"),
            ("12.345", "12.345"),
            ("12.345678", "12.345678"),
            ("12.3456789", "12.345678"),
            (".5", ".5"),
            (" 12.34 ", "12.34"),
            ("12.3.4", nil),
            ("12,3.4", nil),
            ("abc", nil),
            ("-12", nil),
            ("12e3", nil),
            ("1 2", nil),
        ]
        for (raw, expected) in sanitized {
            #expect(
                ServingAmountText.sanitizedInput(raw) == expected,
                "sanitizedInput(\(raw.debugDescription))",
            )
        }
    }

    @Test func servingEditSanitizesLocalizedSeparatorAndRejectsInvalidText() async throws {
        let food = Self.food(servings: [.init(unit: "portion", gramsPerUnit: "50")])
        var state = FoodEditor.State(
            mode: .edit(id: "food-1"), accountID: accountID, generation: generation,
            presentationID: presentationID,
        )
        state.loadPhase = .loaded
        state.name = food.name
        state.defaultQuantity = food.defaultQuantity ?? ""
        state.defaultUnit = food.defaultUnit ?? ""
        state.servings = [.init(id: "row-1", unit: "portion", gramsPerUnit: "50")]
        state.nutrientEditor = .init(
            definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g,
        )
        state.submitError = "Previous failure"
        let requests = LockIsolated<[CustomFoodWriteRequest]>([])
        let store = TestStore(initialState: state) {
            FoodEditor()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.customFoodEditorClient.update = { _, id, request in
                requests.withValue { $0.append(request) }
                return id
            }
        }
        await store.send(.servingUpdated(id: "row-1", unit: nil, gramsPerUnit: "50,125")) {
            $0.servings[0].gramsPerUnit = "50,125"
            $0.isDirty = true
            $0.submitError = nil
        }
        // Typing a 7th fraction digit truncates it (the sanitized cap), it
        // does not reject the whole edit.
        await store.send(.servingUpdated(id: "row-1", unit: nil, gramsPerUnit: "50,1234567")) {
            $0.servings[0].gramsPerUnit = "50,123456"
        }
        let edited = store.state
        for invalid in ["abc", "1.2.3", "-1", "50.123456.7", "50,12x"] {
            await store.send(.servingUpdated(id: "row-1", unit: nil, gramsPerUnit: invalid))
            #expect(store.state == edited)
        }
        await submit(store, requestID: UUID(0))
        let request = try #require(requests.value.last)
        let grams = try #require(Decimal(string: "50.123456", locale: Locale(identifier: "en_US_POSIX")))
        #expect(request.servings.map(\.gramsPerUnit) == [grams])
    }

    @Test func untouchedSaveKeepsSixDecimalsAndTheSourcePage() async throws {
        let preciseFood = CustomFood(
            id: "food-1", name: "Oats", defaultQuantity: "1.234567", defaultUnit: "oz",
            nutrients: [
                CustomFoodNutrient(code: "ENERGY_KCAL", amountPer100g: "100", unit: "kcal"),
                CustomFoodNutrient(code: "PROTEIN_G", amountPer100g: "12.345678", unit: "g"),
                CustomFoodNutrient(code: "CARBS_G", amountPer100g: "10", unit: "g"),
                CustomFoodNutrient(code: "FAT_G", amountPer100g: "2", unit: "g"),
            ],
            servings: [.init(unit: "oz", gramsPerUnit: "28.349523")],
            sourceURL: "https://foods.example/oats",
        )
        let store = makeStore(food: preciseFood)
        let requests = LockIsolated<[CustomFoodWriteRequest]>([])
        store.dependencies.customFoodEditorClient.update = { _, id, request in
            requests.withValue { $0.append(request) }
            return id
        }
        await load(store, food: preciseFood)
        #expect(store.state.servings.map(\.gramsPerUnit) == ["28.349523"])
        #expect(store.state.nutrientEditor.rows.first { $0.code == "PROTEIN_G" }?.amount == "12.345678")
        #expect(store.state.defaultQuantity == "1.234567")

        await submit(store, requestID: UUID(2))
        let request = try #require(requests.value.first)
        let locale = Locale(identifier: "en_US_POSIX")
        #expect(
            try request.servings.map(\.gramsPerUnit) ==
                [#require(Decimal(string: "28.349523", locale: locale))],
        )
        #expect(request.defaultQuantity == Decimal(string: "1.234567", locale: locale))
        let nutrients = Dictionary(uniqueKeysWithValues: request.nutrients.map { ($0.code, $0.amountPer100g) })
        #expect(nutrients["PROTEIN_G"] == Decimal(string: "12.345678", locale: locale))
        #expect(request.sourceURL == "https://foods.example/oats")
    }

    @Test func defaultQuantityTypingPreservesRawSixDecimals() async throws {
        let preciseFood = CustomFood(
            id: "food-1", name: "Oats", defaultQuantity: "1.234567", defaultUnit: "oz",
            nutrients: LibraryTestFixtures.food(id: "food-1").nutrients,
            servings: [.init(unit: "oz", gramsPerUnit: "28.349523")],
        )
        let store = makeStore(food: preciseFood)
        let requests = LockIsolated<[CustomFoodWriteRequest]>([])
        store.dependencies.customFoodEditorClient.update = { _, id, request in
            requests.withValue { $0.append(request) }
            return id
        }
        await load(store, food: preciseFood)
        await store.send(.defaultQuantityChanged("33.333333")) {
            $0.defaultQuantity = "33.333333"
            $0.isDirty = true
            $0.submitError = nil
        }
        #expect(store.state.defaultQuantity == "33.333333")

        await submit(store, requestID: UUID(2))
        let request = try #require(requests.value.first)
        #expect(
            request.defaultQuantity ==
                Decimal(string: "33.333333", locale: Locale(identifier: "en_US_POSIX")),
        )
    }

    @Test func fieldServingAndNutrientEditsApplyWhenLoadedAndLoadFailureBlocksEdits() async {
        var editor = NutrientEditorState(definitions: LibraryTestFixtures.definitions)
        let added = editor.addOptional(code: "FIBER_G")
        #expect(added)
        #expect(editor.rows.contains { $0.code == "FIBER_G" && !$0.isRequired && $0.amount.isEmpty })
        let addedAgain = editor.addOptional(code: "FIBER_G")
        #expect(!addedAgain, "Duplicate optional nutrients must be rejected.")
        let addedUnknown = editor.addOptional(code: "UNKNOWN_G")
        #expect(!addedUnknown)
        editor.remove(code: "FIBER_G")
        #expect(!editor.rows.contains { $0.code == "FIBER_G" })
        editor.remove(code: "ENERGY_KCAL")
        #expect(editor.rows.contains { $0.code == "ENERGY_KCAL" }, "Required nutrients cannot be removed.")
        #expect(
            CustomFoodFormValues.parseCategories(" Grain, grain, ,Dairy , GRAIN") ==
                ["grain", "dairy"],
        )

        let store = makeStore()
        await load(store)
        await store.send(.nameChanged("Editable")) { $0.name = "Editable"; $0.isDirty = true }
        await store.send(.brandChanged("Brand")) { $0.brand = "Brand" }
        await store.send(.categoriesChanged("grain")) { $0.categoriesText = "grain" }
        await store.send(.defaultQuantityChanged("80")) { $0.defaultQuantity = "80" }
        await store.send(.defaultUnitChanged("portion")) { $0.defaultUnit = "portion" }
        await store.send(.servingAdded) {
            $0.servings.append(.init(id: UUID(2).uuidString.lowercased()))
        }
        await store.send(.nutrientAdded(code: "FIBER_G")) { $0.nutrientEditor.addOptional(code: "FIBER_G") }
        #expect(store.state.nutrientEditor.rows.contains { $0.code == "FIBER_G" })
        #expect(store.state.servings.count == 2)
        await store.send(.nutrientRemoved(code: "FIBER_G")) { $0.nutrientEditor.remove(code: "FIBER_G") }
        #expect(store.state.brand == "Brand")
        #expect(store.state.categoriesText == "grain")
        #expect(store.state.defaultQuantity == "80")
        #expect(store.state.defaultUnit == "portion")
        #expect(!store.state.nutrientEditor.rows.contains { $0.code == "FIBER_G" })
        #expect(store.state.isDirty)

        let failed = makeStore()
        failed.dependencies.customFoodEditorClient.definitions = { _ in
            throw CustomFoodServiceError.failed("offline")
        }
        await failed.send(.load) { $0.loadRequestID = UUID(0) }
        await failed.receive(.loadCompleted(
            requestID: UUID(0), context: failed.state.requestContext,
            result: .failure(.failed("offline")),
        )) {
            $0.loadRequestID = nil
            $0.loadPhase = .failed("offline", pose: .serverError)
        }
        #expect(!failed.state.isFormEditable)
        let before = failed.state
        for edit in [
            FoodEditor.Action.nameChanged("late"),
            .brandChanged("late"),
            .categoriesChanged("late"),
            .defaultQuantityChanged("42"),
            .defaultUnitChanged("late"),
            .servingAdded,
            .nutrientAdded(code: "FIBER_G"),
            .nutrientRemoved(code: "ENERGY_KCAL"),
        ] {
            await failed.send(edit)
        }
        #expect(failed.state == before, "Edits must not mutate a failed-load form.")
    }

    @Test func discardTappedEmitsDiscardedWithoutSaving() async {
        for mode in [CustomFoodEditorMode.create, .edit(id: "food-1")] {
            let store = makeStore(mode: mode)
            await load(store)
            await store.send(.nameChanged("Discard this")) { $0.name = "Discard this"; $0.isDirty = true }
            await store.send(.discardTapped)
            await store.receive(.delegate(.discarded))
            #expect(store.state.savedFoodID == nil)
        }
    }

    @Test func aFoodChangedElsewhereKeepsTheDraftUntilReloaded() async {
        let fixture = CustomFood(
            id: "food-1", name: "Oats", nutrients: LibraryTestFixtures.food(id: "food-1").nutrients,
            updatedAt: "v1",
        )
        let store = makeStore(food: fixture)
        store.exhaustivity = .off
        let sent = LockIsolated<[String?]>([])
        store.dependencies.customFoodEditorClient.update = { _, _, request in
            sent.withValue { $0.append(request.expectedUpdatedAt) }
            throw CustomFoodServiceError.conflict("changed")
        }

        await store.send(.load)
        await store.receive(\.loadCompleted)
        await store.send(.nameChanged("Mine"))
        await store.send(.submit)
        await store.receive(\.saveCompleted)
        #expect(store.state.isChangedElsewhere)
        #expect(store.state.name == "Mine")
        #expect(sent.value == ["v1"])

        await store.send(.load)
        await store.receive(\.loadCompleted)
        #expect(!store.state.isChangedElsewhere)
        #expect(store.state.name == "Oats")
    }
}
