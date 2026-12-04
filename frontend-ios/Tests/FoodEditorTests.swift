@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class FoodEditorTests: XCTestCase {
    private let accountID = "account-a"
    private let generation: UInt64 = 42
    private let presentationID = UUID(100)

    private static var servingFood: CustomFood {
        CustomFood(
            id: "food-1", name: "Oats", defaultQuantity: "100", defaultUnit: "g",
            nutrients: LibraryTestFixtures.food(id: "food-1").nutrients,
            servings: [.init(unit: "portion", gramsPerUnit: "50")],
        )
    }

    private func makeStore(mode: CustomFoodEditorMode = .edit(id: "food-1"))
        -> TestStore<FoodEditor.State, FoodEditor.Action>
    {
        let food = Self.servingFood
        return TestStore(initialState: FoodEditor.State(
            mode: mode, accountID: accountID, generation: generation, presentationID: presentationID,
        )) { FoodEditor() } withDependencies: {
            $0.uuid = .incrementing
            $0.customFoodEditorClient = .init(
                definitions: { _ in LibraryTestFixtures.definitions },
                customFood: { _, _ in food },
                create: { _, _ in XCTFail("Unexpected POST"); return "unexpected" },
                update: { _, _, _ in XCTFail("Unexpected PUT"); return "unexpected" },
            )
        }
    }

    private func load(
        _ store: TestStore<FoodEditor.State, FoodEditor.Action>,
        requestID: UUID = UUID(0), servingStart: Int = 1,
    ) async {
        let food = store.state.mode.isCreate ? nil : Self.servingFood
        await store.send(.load) {
            $0.loadRequestID = requestID
            $0.loadPhase = .loading
        }
        await store.receive(.loadCompleted(
            requestID: requestID, context: store.state.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: food)),
        )) {
            $0.loadRequestID = nil
            $0.loadPhase = .loaded
            if let food {
                $0.name = food.name
                $0.brand = food.brand ?? ""
                $0.categoriesText = food.categories.joined(separator: ", ")
                $0.defaultQuantity = food.defaultQuantity ?? ""
                $0.defaultUnit = food.defaultUnit ?? ""
                $0.servings = food.servings.enumerated().map {
                    .init(id: UUID($0.offset + servingStart).uuidString.lowercased(), unit: $0.element.unit,
                          gramsPerUnit: $0.element.gramsPerUnit)
                }
            }
            $0.nutrientEditor = NutrientEditorState(
                definitions: LibraryTestFixtures.definitions, initial: food?.nutrientsPer100g ?? [],
            )
        }
    }

    func testBlankRequiredNutrientsBlockCreateThenEnteredValuesPostOnce() async throws {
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
            XCTAssertEqual(store.state.nutrientEditor.amount(for: code), "",
                           "The old blank create form must not invent a nutrient value.")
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
            XCTFail("Blank required nutrients must not validate.")
            return
        }
        await store.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.submitError = blankError
        }
        XCTAssertEqual(createCount.value, 0, "A blank create form must not issue a POST.")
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
        XCTAssertEqual(createCount.value, 1)
        let request = try XCTUnwrap(capturedRequest.value)
        XCTAssertEqual(request.name, "Manual QA Food")
        let amounts = Dictionary(uniqueKeysWithValues: request.nutrients.map { ($0.code, $0.amountPer100g) })
        XCTAssertEqual(amounts.count, 4)
        XCTAssertEqual(amounts["ENERGY_KCAL"], Decimal(100))
        XCTAssertEqual(amounts["PROTEIN_G"], Decimal(4))
        XCTAssertEqual(amounts["CARBS_G"], Decimal(10))
        XCTAssertEqual(amounts["FAT_G"], Decimal(2))
    }

    func testServingAddMarksDraftDirtyAndDiscardDelegates() async {
        let store = makeStore()
        await load(store)
        XCTAssertFalse(store.state.hasUnsavedChanges)
        let count = store.state.servings.count
        await store.send(.servingAdded) {
            $0.servings.append(.init(id: UUID(count + 1).uuidString.lowercased()))
            $0.isDirty = true
        }
        XCTAssertTrue(store.state.isLeaveGuarded)
        await store.send(.discardTapped)
        await store.receive(.delegate(.discarded))
    }

    func testServingRemoveMarksDraftDirtyBeforeLeaving() async throws {
        let store = makeStore()
        await load(store)
        let id = try XCTUnwrap(store.state.servings.first).id
        await store.send(.servingRemoved(id: id)) {
            $0.servings.removeAll { $0.id == id }
            $0.isDirty = true
        }
        XCTAssertTrue(store.state.hasUnsavedChanges)
        await store.send(.discardTapped)
        await store.receive(.delegate(.discarded))
    }

    func testServingUpdateMarksDraftDirtyAndSavesUpdatedPortionOnce() async throws {
        for unitOnly in [true, false] {
            let store = makeStore()
            let requests = LockIsolated<[CustomFoodWriteRequest]>([])
            store.dependencies.customFoodEditorClient.update = { _, id, request in
                requests.withValue { $0.append(request) }
                return id
            }
            await load(store)
            let row = try XCTUnwrap(store.state.servings.first)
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
            XCTAssertTrue(store.state.hasUnsavedChanges)
            let requestID = UUID(store.state.servings.count + 1)
            await store.send(.submit) {
                $0.hasAttemptedSubmit = true
                $0.isSaving = true
                $0.saveRequestID = requestID
            }
            await store.receive(.saveCompleted(
                requestID: requestID, context: store.state.requestContext, generation: generation,
                result: .success("food-1"),
            )) {
                $0.isSaving = false
                $0.saveRequestID = nil
                $0.savedFoodID = "food-1"
                $0.isDirty = false
            }
            await store.receive(.delegate(.saved(
                id: "food-1", generation: generation, presentationID: presentationID,
            )))
            let request = try XCTUnwrap(requests.value.first)
            XCTAssertEqual(requests.value.count, 1)
            XCTAssertEqual(request.servings.first?.unit, unitOnly ? "pack" : row.unit)
            XCTAssertEqual(request.servings.first?.gramsPerUnit, Decimal(string: unitOnly ? row.gramsPerUnit : "80"))
        }
    }

    private var edits: [FoodEditor.Action] {
        [.nameChanged("late"), .brandChanged("late"), .categoriesChanged("late"),
         .defaultQuantityChanged("42"), .defaultUnitChanged("late"), .servingAdded,
         .servingRemoved(id: UUID(1).uuidString.lowercased()),
         .servingUpdated(id: UUID(1).uuidString.lowercased(), unit: "late", gramsPerUnit: "42"),
         .nutrientAmountChanged(code: "ENERGY_KCAL", amount: "42"),
         .nutrientAdded(code: "FIBER_G"), .nutrientRemoved(code: "FIBER_G")]
    }

    func testEditsCannotMutateLoadingSavingOrAlreadySavedForms() async {
        let store = makeStore()
        let (gate, release) = AsyncStream<Void>.makeStream()
        store.dependencies.customFoodEditorClient.definitions = { _ in
            for await _ in gate {
                break
            }
            return LibraryTestFixtures.definitions
        }
        let loadTask = await store.send(.load) { $0.loadRequestID = UUID(0) }
        for edit in edits {
            await store.send(edit)
        }
        release.finish()
        await store.receive(.loadCompleted(
            requestID: UUID(0), context: store.state.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions,
                                   food: Self.servingFood)),
        )) {
            let food = Self.servingFood
            $0.loadRequestID = nil
            $0.loadPhase = .loaded
            $0.name = food.name
            $0.brand = food.brand ?? ""
            $0.categoriesText = food.categories.joined(separator: ", ")
            $0.defaultQuantity = food.defaultQuantity ?? ""
            $0.defaultUnit = food.defaultUnit ?? ""
            $0.servings = food.servings.enumerated().map {
                .init(id: UUID($0.offset + 1).uuidString.lowercased(),
                      unit: $0.element.unit, gramsPerUnit: $0.element.gramsPerUnit)
            }
            $0.nutrientEditor = .init(definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g)
        }
        await loadTask.finish()
        await store.send(.nameChanged("Editable")) { $0.name = "Editable"; $0.isDirty = true }
        await store.send(.brandChanged("Brand")) { $0.brand = "Brand" }
        await store.send(.categoriesChanged("grain")) { $0.categoriesText = "grain" }
        await store.send(.defaultQuantityChanged("80")) { $0.defaultQuantity = "80" }
        await store.send(.defaultUnitChanged("portion")) { $0.defaultUnit = "portion" }
        await store.send(.nutrientAmountChanged(code: "ENERGY_KCAL", amount: "200")) {
            $0.nutrientEditor.setAmount("200", for: "ENERGY_KCAL")
        }
        await store.send(.nutrientAdded(code: "FIBER_G")) { $0.nutrientEditor.addOptional(code: "FIBER_G") }
        await store.send(.nutrientRemoved(code: "FIBER_G")) { $0.nutrientEditor.remove(code: "FIBER_G") }
        let (saveGate, saveRelease) = AsyncStream<Void>.makeStream()
        let calls = LockIsolated(0)
        store.dependencies.customFoodEditorClient.update = { _, id, _ in
            calls.withValue { $0 += 1 }
            for await _ in saveGate {
                break
            }
            return id
        }
        let requestID = UUID(store.state.servings.count + 1)
        await store.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.isSaving = true
            $0.saveRequestID = requestID
        }
        for edit in edits + [.submit, .discardTapped, .load] {
            await store.send(edit)
        }
        saveRelease.finish()
        await store.receive(.saveCompleted(
            requestID: requestID, context: store.state.requestContext, generation: generation,
            result: .success("food-1"),
        )) {
            $0.isSaving = false
            $0.saveRequestID = nil
            $0.savedFoodID = "food-1"
            $0.isDirty = false
        }
        await store.receive(.delegate(.saved(
            id: "food-1", generation: generation, presentationID: presentationID,
        )))
        for edit in edits + [.submit, .discardTapped, .load] {
            await store.send(edit)
        }
        XCTAssertEqual(calls.value, 1)

        let failed = makeStore()
        failed.dependencies.customFoodEditorClient.definitions = { _ in throw CustomFoodServiceError.failed("offline") }
        await failed.send(.load) { $0.loadRequestID = UUID(0) }
        await failed.receive(.loadCompleted(
            requestID: UUID(0), context: failed.state.requestContext, result: .failure(.failed("offline")),
        )) {
            $0.loadRequestID = nil
            $0.loadPhase = .failed("offline")
        }
        for edit in edits {
            await failed.send(edit)
        }
        failed.dependencies.customFoodEditorClient.definitions = { _ in LibraryTestFixtures.definitions }
        await load(failed, requestID: UUID(1), servingStart: 2)
        await failed.send(.nameChanged("Recovered")) {
            $0.name = "Recovered"
            $0.isDirty = true
        }
        XCTAssertTrue(failed.state.isLeaveGuarded)
    }

    func testDiscardTappedEmitsDiscardedWithoutSaving() async {
        for mode in [CustomFoodEditorMode.create, .edit(id: "food-1")] {
            let store = makeStore(mode: mode)
            await load(store)
            await store.send(.nameChanged("Discard this")) { $0.name = "Discard this"; $0.isDirty = true }
            await store.send(.discardTapped)
            await store.receive(.delegate(.discarded))
            XCTAssertNil(store.state.savedFoodID)
        }
    }

    func testSavedResultKeepsLeaveGuardUntilParentConsumesDelegate() async {
        for mode in [CustomFoodEditorMode.create, .edit(id: "food-1")] {
            var state = FoodEditor.State(
                mode: mode, accountID: accountID, generation: generation, presentationID: presentationID,
            )
            let food = LibraryTestFixtures.food(id: "food-1")
            state.loadPhase = .loaded
            state.name = food.name
            state.nutrientEditor = .init(definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g)
            let mailbox = LockIsolated<FoodEditor.Action?>(nil)
            let store = TestStore(initialState: state) {
                DeliveryMailbox(feature: FoodEditor(), mailbox: mailbox) {
                    if case .delegate(.saved) = $0 {
                        true
                    } else {
                        false
                    }
                }
            } withDependencies: {
                $0.uuid = .incrementing
                $0.customFoodEditorClient.create = { _, _ in "food-1" }
                $0.customFoodEditorClient.update = { _, id, _ in id }
            }
            await store.send(.feature(.submit)) {
                $0.isSaving = true
                $0.hasAttemptedSubmit = true
                $0.saveRequestID = UUID(0)
            }
            await store.receive(\.feature, .saveCompleted(
                requestID: UUID(0), context: state.requestContext, generation: generation, result: .success("food-1"),
            )) {
                $0.isSaving = false
                $0.saveRequestID = nil
                $0.savedFoodID = "food-1"
            }
            await store.receive(\.mailbox)
            XCTAssertTrue(store.state.isLeaveGuarded)
            XCTAssertFalse(store.state.canSubmit)
            for edit in edits + [.discardTapped, .submit] {
                await store.send(.feature(edit))
            }
            await store.send(.replay)
            XCTAssertTrue(store.state.isLeaveGuarded, "Only the parent can consume the saved form.")
            if !mode.isCreate {
                await assertLibraryConsumesSavedDelivery(editor: state)
            }
        }
    }

    private func assertLibraryConsumesSavedDelivery(editor: FoodEditor.State) async {
        let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
        let food = LibraryTestFixtures.food(id: "food-1")
        var state = Library.State(
            accountID: accountID, generation: generation, logContext: .init(date: date),
            today: date, presentationID: UUID(200),
        )
        state.phase = .loaded
        state.foods = [food]
        state.detail = CustomFoodShow.State(foodID: food.id, accountID: accountID, generation: generation)
        state.detail?.phase = .loaded(food)
        state.editor = editor
        let mailbox = LockIsolated<Library.Action?>(nil)
        let writes = LockIsolated(0)
        let refreshes = LockIsolated(0)
        let store = TestStore(initialState: state) {
            DeliveryMailbox(feature: Library(), mailbox: mailbox) {
                if case .editor(.delegate(.saved)) = $0 {
                    true
                } else {
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.customFoodEditorClient.update = { _, id, _ in writes.withValue { $0 += 1 }; return id }
            $0.libraryClient.list = { _ in refreshes.withValue { $0 += 1 }; return [food] }
        }
        await store.send(.feature(.editor(.submit))) {
            $0.editor?.isSaving = true
            $0.editor?.hasAttemptedSubmit = true
            $0.editor?.saveRequestID = UUID(0)
        }
        await store.receive(\.feature, .editor(.saveCompleted(
            requestID: UUID(0), context: editor.requestContext, generation: generation,
            result: .success(food.id),
        ))) {
            $0.editor?.isSaving = false
            $0.editor?.saveRequestID = nil
            $0.editor?.savedFoodID = food.id
        }
        await store.receive(\.mailbox)
        XCTAssertTrue(store.state.editor!.isLeaveGuarded)
        await store.send(.feature(.editorDismissed))
        await store.send(.feature(.detailDismissed))
        await store.send(.feature(.editor(.discardTapped)))
        await store.send(.feature(.editor(.nameChanged("late"))))
        await store.send(.feature(.editor(.submit)))
        await store.send(.replay) { $0.editor = nil }
        await store.receive(\.feature, .foodSaved(id: food.id)) { $0.detail = nil }
        await store.receive(\.feature, .refresh) { $0.loadRequestID = UUID(1) }
        await store.receive(\.feature, .loadCompleted(
            requestID: UUID(1), context: state.requestContext, result: .success([food]),
        ))
        await store.send(.replay)
        XCTAssertEqual(writes.value, 1)
        XCTAssertEqual(refreshes.value, 1)
    }
}
