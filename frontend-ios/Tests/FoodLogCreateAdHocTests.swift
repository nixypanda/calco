@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class FoodLogCreateAdHocTests: XCTestCase {
    private let accountID = "adhoc-account"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let generation: UInt64 = 42
    private let presentationID = UUID(710)
    private let definitions = LibraryTestFixtures.definitions

    private func dec(_ string: String) -> Decimal {
        guard let value = Decimal(
            string: string,
            locale: Locale(identifier: "en_US_POSIX"),
        ) else {
            preconditionFailure("Invalid decimal fixture: \(string)")
        }
        return value
    }

    private func nutrientEditor(
        energy: String = "350",
        protein: String = "10",
        carbs: String = "70",
        fat: String = "3",
    ) -> NutrientEditorState {
        NutrientEditorState(definitions: definitions, initial: [
            NutrientAmountValue(code: "ENERGY_KCAL", amount: energy, unit: "kcal"),
            NutrientAmountValue(code: "PROTEIN_G", amount: protein, unit: "g"),
            NutrientAmountValue(code: "CARBS_G", amount: carbs, unit: "g"),
            NutrientAmountValue(code: "FAT_G", amount: fat, unit: "g"),
        ])
    }

    private func loadedState(
        allowsSavingFood: Bool = true,
        mode: AdHocSaveMode = .logOnly,
        unit: String = "g",
        amount: String = "100",
        portionWeightText: String = "",
        categoriesText: String = "",
        servings: [ServingEditorRow] = [],
        units: [FoodUnit] = [
            FoodUnit(code: "g", name: "Gram", kind: "mass"),
            FoodUnit(code: "cup", name: "Cup", kind: "serving"),
            FoodUnit(code: "slice", name: "Slice", kind: "serving"),
        ],
        energy: String = "350",
        protein: String = "10",
        carbs: String = "70",
        fat: String = "3",
    ) -> FoodLogCreateAdHoc.State {
        var state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
            allowsSavingFood: allowsSavingFood,
        )
        state.loadPhase = .loaded
        state.definitions = definitions
        state.loadedUnits = units
        state.units = units
        state.nutrientEditor = nutrientEditor(
            energy: energy, protein: protein, carbs: carbs, fat: fat,
        )
        state.name = "Millet"
        state.amount = amount
        state.unit = unit
        state.portionWeightText = portionWeightText
        state.categoriesText = categoriesText
        state.servings = servings
        state.mode = mode
        return state
    }

    private func makeStore(
        state: FoodLogCreateAdHoc.State,
        createRequests: LockIsolated<[CustomFoodWriteRequest]>,
        logSubmissions: LockIsolated<[[LogSubmissionDraft]]>,
        createResult: Result<String, CustomFoodServiceError> = .success("food-1"),
        logResult: LogSubmissionServiceResult = .success([]),
        makeID: String = "review-1",
    ) -> TestStore<FoodLogCreateAdHoc.State, FoodLogCreateAdHoc.Action> {
        TestStore(initialState: state) {
            FoodLogCreateAdHoc()
        } withDependencies: {
            $0.adHocLogClient = FoodLogCreateAdHoc.Client(
                definitions: { _ in LibraryTestFixtures.definitions },
                units: { _ in [] },
                create: { _, request in
                    createRequests.withValue { $0.append(request) }
                    switch createResult {
                    case let .success(id):
                        return id
                    case let .failure(error):
                        throw error
                    }
                },
                log: LibraryLogClient(
                    submit: { drafts, _, _, completion in
                        logSubmissions.withValue { $0.append(drafts) }
                        completion(logResult)
                    },
                    isCurrentOwner: { _, _ in true },
                ),
                timeZoneIdentifier: { "Asia/Kolkata" },
                makeID: { makeID },
            )
            $0.uuid = .incrementing
        }
    }

    private func expectedIntent(
        amount: String = "100",
        unit: String = "g",
    ) -> SavedFoodLogIntent {
        SavedFoodLogIntent(
            date: date,
            mealSlot: .lunch,
            amount: amount,
            unit: unit,
            notes: nil,
            timeZone: "Asia/Kolkata",
        )
    }

    private func expectedCustomFood(
        categories: [String] = [],
        defaultQuantity: Decimal = 100,
        defaultUnit: String = "g",
        energy: Decimal = 350,
        protein: Decimal = 10,
        carbs: Decimal = 70,
        fat: Decimal = 3,
        servings: [CustomFoodServingWrite] = [],
    ) -> CustomFoodWriteRequest {
        CustomFoodWriteRequest(
            name: "Millet",
            brand: nil,
            categories: categories,
            defaultQuantity: defaultQuantity,
            defaultUnit: defaultUnit,
            nutrients: [
                CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: energy),
                CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: protein),
                CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: carbs),
                CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: fat),
            ],
            servings: servings,
        )
    }

    private func expectedReview(
        id: String = "review-1",
        mode: AdHocSaveMode,
        amount: String = "100",
        unit: String = "g",
        customFood: CustomFoodWriteRequest?,
        logIntent: SavedFoodLogIntent?,
        draftNutrients: [NutrientAmountValue],
    ) -> AdHocReview {
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil),
            date: date,
            mealSlot: .lunch,
            amount: amount,
            unit: unit,
            notes: nil,
            timeZone: "Asia/Kolkata",
            nutrients: draftNutrients,
        )
        return AdHocReview(
            id: id,
            mode: mode,
            name: "Millet",
            amount: amount,
            unit: unit,
            date: date,
            mealSlot: .lunch,
            draft: draft,
            customFood: customFood,
            logIntent: logIntent,
        )
    }

    private func standardDraftNutrients(
        energy: String = "350",
        protein: String = "10",
        carbs: String = "70",
        fat: String = "3",
    ) -> [NutrientAmountValue] {
        [
            NutrientAmountValue(code: "CARBS_G", amount: carbs, unit: "g"),
            NutrientAmountValue(code: "ENERGY_KCAL", amount: energy, unit: "kcal"),
            NutrientAmountValue(code: "FAT_G", amount: fat, unit: "g"),
            NutrientAmountValue(code: "PROTEIN_G", amount: protein, unit: "g"),
        ]
    }

    func testModeChangedToSaveAndLogAcceptedWhenAllowedAndIgnoredWhenDisallowed() async {
        var allowed = loadedState(allowsSavingFood: true, mode: .logOnly)
        allowed.isDirty = false
        allowed.formError = "Previous error"
        let allowedCreate = LockIsolated<[CustomFoodWriteRequest]>([])
        let allowedLog = LockIsolated<[[LogSubmissionDraft]]>([])
        let allowedStore = makeStore(
            state: allowed, createRequests: allowedCreate, logSubmissions: allowedLog,
        )
        await allowedStore.send(.modeChanged(.saveAndLog)) {
            $0.mode = .saveAndLog
            $0.isDirty = true
            $0.formError = nil
        }
        await allowedStore.send(.modeChanged(.logOnly)) {
            $0.mode = .logOnly
            $0.isDirty = true
        }
        await allowedStore.finish()

        var disallowed = loadedState(allowsSavingFood: false, mode: .logOnly)
        disallowed.isDirty = false
        disallowed.formError = "Previous error"
        let disallowedCreate = LockIsolated<[CustomFoodWriteRequest]>([])
        let disallowedLog = LockIsolated<[[LogSubmissionDraft]]>([])
        let disallowedStore = makeStore(
            state: disallowed, createRequests: disallowedCreate, logSubmissions: disallowedLog,
        )
        let before = disallowedStore.state
        await disallowedStore.send(.modeChanged(.saveAndLog))
        XCTAssertEqual(disallowedStore.state, before)
        XCTAssertEqual(disallowedStore.state.mode, .logOnly)
        await disallowedStore.finish()
    }

    func testTogglingSaveOffAndOnPreservesCategoriesAndServings() async {
        let row = ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")
        let state = loadedState(
            allowsSavingFood: true,
            mode: .saveAndLog,
            categoriesText: "Breakfast, Grain",
            servings: [row],
        )
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        await store.send(.modeChanged(.logOnly)) {
            $0.mode = .logOnly
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.categoriesText, "Breakfast, Grain")
        XCTAssertEqual(store.state.servings, [row])

        await store.send(.modeChanged(.saveAndLog)) {
            $0.mode = .saveAndLog
        }
        XCTAssertEqual(store.state.categoriesText, "Breakfast, Grain")
        XCTAssertEqual(store.state.servings, [row])

        await store.send(.categoriesChanged("Dinner")) {
            $0.categoriesText = "Dinner"
            $0.isDirty = true
            $0.formError = nil
        }
        await store.send(.modeChanged(.logOnly)) {
            $0.mode = .logOnly
            $0.isDirty = true
            $0.formError = nil
        }
        await store.send(.modeChanged(.saveAndLog)) {
            $0.mode = .saveAndLog
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.categoriesText, "Dinner")
        XCTAssertEqual(store.state.servings, [row])
        await store.finish()
    }

    func testCategoriesChangedMarksDirtyClearsErrorAndStoresRawText() async {
        var state = loadedState(categoriesText: "old")
        state.isDirty = false
        state.formError = "Previous error"
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        await store.send(.categoriesChanged(" Breakfast, Grain ")) {
            $0.categoriesText = " Breakfast, Grain "
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.categoriesText, " Breakfast, Grain ")
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testServingAddedAppendsRowWithUUIDAndMarksDirty() async {
        var state = loadedState(servings: [])
        state.isDirty = false
        state.formError = "Previous error"
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        await store.send(.servingAdded) {
            $0.servings = [ServingEditorRow(id: UUID(0).uuidString.lowercased())]
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.servings.first?.unit, "")
        XCTAssertEqual(store.state.servings.first?.gramsPerUnit, "")
        await store.finish()
    }

    func testServingUpdatedAppliesUnitAndSanitizedGramsAndMarksDirty() async {
        let emptyRow = ServingEditorRow(id: "row-1", unit: "", gramsPerUnit: "")
        do {
            var state = loadedState(servings: [emptyRow])
            state.isDirty = false
            state.formError = "Previous error"
            let store = makeStore(
                state: state,
                createRequests: LockIsolated([]),
                logSubmissions: LockIsolated([]),
            )
            await store.send(.servingUpdated(id: "row-1", unit: "cup", gramsPerUnit: nil)) {
                $0.servings[0].unit = "cup"
                $0.isDirty = true
                $0.formError = nil
            }
            await store.finish()
        }
        do {
            var state = loadedState(servings: [emptyRow])
            state.isDirty = false
            state.formError = "Previous error"
            let store = makeStore(
                state: state,
                createRequests: LockIsolated([]),
                logSubmissions: LockIsolated([]),
            )
            await store.send(.servingUpdated(id: "row-1", unit: nil, gramsPerUnit: "50,125")) {
                $0.servings[0].gramsPerUnit = "50,125"
                $0.isDirty = true
                $0.formError = nil
            }
            XCTAssertEqual(store.state.servings[0].gramsPerUnit, "50,125")
            await store.finish()
        }
        do {
            var state = loadedState(servings: [emptyRow])
            state.isDirty = false
            state.formError = "Previous error"
            let store = makeStore(
                state: state,
                createRequests: LockIsolated([]),
                logSubmissions: LockIsolated([]),
            )
            await store.send(.servingUpdated(id: "row-1", unit: nil, gramsPerUnit: "50,1234567")) {
                $0.servings[0].gramsPerUnit = "50,123456"
                $0.isDirty = true
                $0.formError = nil
            }
            XCTAssertEqual(store.state.servings[0].gramsPerUnit, "50,123456")
            await store.finish()
        }
        do {
            var state = loadedState(
                servings: [ServingEditorRow(id: "row-1", unit: "cup", gramsPerUnit: "50")],
            )
            state.isDirty = false
            state.formError = "Previous error"
            let store = makeStore(
                state: state,
                createRequests: LockIsolated([]),
                logSubmissions: LockIsolated([]),
            )
            await store.send(.servingUpdated(id: "row-1", unit: "cup", gramsPerUnit: "50"))
            XCTAssertEqual(store.state, state)
            await store.finish()
        }
    }

    func testServingRemovedDeletesMatchingRowAndMarksDirty() async {
        let rowA = ServingEditorRow(id: "row-a", unit: "slice", gramsPerUnit: "25")
        let rowB = ServingEditorRow(id: "row-b", unit: "cup", gramsPerUnit: "240")
        var state = loadedState(servings: [rowA, rowB])
        state.isDirty = false
        state.formError = "Previous error"
        let store = makeStore(
            state: state,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await store.send(.servingRemoved(id: "row-a")) {
            $0.servings = [rowB]
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.servings, [rowB])
        await store.finish()
    }

    func testCategoriesAndServingActionsIgnoredWhenCannotReview() async {
        let row = ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")
        var states: [FoodLogCreateAdHoc.State] = []
        var loading = loadedState(
            mode: .saveAndLog, categoriesText: "old", servings: [row],
        )
        loading.loadPhase = .loading
        loading.definitions = []
        loading.units = []
        states.append(loading)

        var saving = loadedState(
            mode: .saveAndLog, categoriesText: "old", servings: [row],
        )
        saving.isSavingFood = true
        states.append(saving)

        var saved = loadedState(
            mode: .saveAndLog, categoriesText: "old", servings: [row],
        )
        saved.savedFoodID = "food-1"
        states.append(saved)

        var completed = loadedState(
            mode: .saveAndLog, categoriesText: "old", servings: [row],
        )
        completed.submissionState = .completed(logID: "log-1")
        states.append(completed)

        for state in states {
            let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
            let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
            let store = makeStore(
                state: state, createRequests: createRequests, logSubmissions: logSubmissions,
            )
            let before = store.state
            await store.send(.categoriesChanged("new"))
            await store.send(.servingAdded)
            await store.send(.servingUpdated(id: "row-1", unit: "cup", gramsPerUnit: "99"))
            await store.send(.servingRemoved(id: "row-1"))
            XCTAssertEqual(store.state, before)
            XCTAssertTrue(createRequests.value.isEmpty)
            XCTAssertTrue(logSubmissions.value.isEmpty)
            await store.finish()
        }
    }

    func testServingUpdatedIgnoresUnchangedInvalidAndUnknownRows() async {
        var state = loadedState(
            servings: [ServingEditorRow(id: "row-1", unit: "cup", gramsPerUnit: "50")],
        )
        state.isDirty = false
        state.formError = "Keep me"
        let store = makeStore(
            state: state,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        let before = store.state
        await store.send(.servingUpdated(id: "row-1", unit: "cup", gramsPerUnit: "50"))
        for invalid in ["abc", "1.2.3", "-12", "12e3", "1 2"] {
            await store.send(.servingUpdated(id: "row-1", unit: nil, gramsPerUnit: invalid))
        }
        await store.send(.servingUpdated(id: "missing", unit: "cup", gramsPerUnit: "10"))
        XCTAssertEqual(store.state, before)
        XCTAssertEqual(store.state.formError, "Keep me")
        XCTAssertFalse(store.state.isDirty)
        await store.finish()
    }

    func testReviewSaveAndLogNoSuppliedServingsGramUnitBuildsRequestWithCategoriesOnly() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            portionWeightText: "",
            categoriesText: " Grain, grain, ,Dairy , GRAIN ",
            servings: [],
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood(categories: ["grain", "dairy"]),
            logIntent: expectedIntent(),
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview, expectedReview)
        XCTAssertTrue(store.state.isReviewAlertPresented)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testReviewSaveAndLogNoSuppliedServingsNonGramUnitDerivesServing() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "cup",
            amount: "2",
            portionWeightText: "300",
            categoriesText: "Grain",
            servings: [],
            energy: "300",
            protein: "30",
            carbs: "60",
            fat: "6",
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            amount: "2",
            unit: "cup",
            customFood: expectedCustomFood(
                categories: ["grain"],
                defaultQuantity: 2,
                defaultUnit: "cup",
                energy: 100,
                protein: 10,
                carbs: 20,
                fat: 2,
                servings: [CustomFoodServingWrite(unit: "cup", gramsPerUnit: 150)],
            ),
            logIntent: expectedIntent(amount: "2", unit: "cup"),
            draftNutrients: standardDraftNutrients(
                energy: "300", protein: "30", carbs: "60", fat: "6",
            ),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview, expectedReview)
        XCTAssertEqual(store.state.pendingReview?.customFood?.servings.count, 1)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testReviewSaveAndLogSuppliedServingsWithGramUnitSkipsBlankRows() async {
        let servings = [
            ServingEditorRow(id: "row-1", unit: " slice ", gramsPerUnit: "25.1234564"),
            ServingEditorRow(id: "row-2", unit: " ", gramsPerUnit: " "),
            ServingEditorRow(id: "row-3", unit: "cup", gramsPerUnit: "240"),
            ServingEditorRow(id: "row-4", unit: "", gramsPerUnit: ""),
        ]
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "",
            servings: servings,
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood(
                categories: [],
                servings: [
                    CustomFoodServingWrite(unit: "slice", gramsPerUnit: dec("25.123456")),
                    CustomFoodServingWrite(unit: "cup", gramsPerUnit: 240),
                ],
            ),
            logIntent: expectedIntent(),
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(
            store.state.pendingReview?.customFood?.servings.map(\.unit),
            ["slice", "cup"],
        )
        XCTAssertEqual(
            store.state.pendingReview?.customFood?.servings.map(\.gramsPerUnit),
            [dec("25.123456"), 240],
        )
        XCTAssertEqual(store.state.pendingReview?.customFood?.categories, [])
        await store.finish()
    }

    func testReviewSaveAndLogSuppliedServingsWithoutLoggedUnitAppendsDerivedServing() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "cup",
            amount: "2",
            portionWeightText: "300",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
            energy: "300",
            protein: "30",
            carbs: "60",
            fat: "6",
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            amount: "2",
            unit: "cup",
            customFood: expectedCustomFood(
                defaultQuantity: 2,
                defaultUnit: "cup",
                energy: 100,
                protein: 10,
                carbs: 20,
                fat: 2,
                servings: [
                    CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25),
                    CustomFoodServingWrite(unit: "cup", gramsPerUnit: 150),
                ],
            ),
            logIntent: expectedIntent(amount: "2", unit: "cup"),
            draftNutrients: standardDraftNutrients(
                energy: "300", protein: "30", carbs: "60", fat: "6",
            ),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(
            store.state.pendingReview?.customFood?.servings,
            [
                CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25),
                CustomFoodServingWrite(unit: "cup", gramsPerUnit: 150),
            ],
        )
        await store.finish()
    }

    func testReviewSaveAndLogSuppliedServingWithLoggedUnitWinsWithoutDuplicate() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "cup",
            amount: "2",
            portionWeightText: "300",
            servings: [ServingEditorRow(id: "row-1", unit: "cup", gramsPerUnit: "120")],
            energy: "300",
            protein: "30",
            carbs: "60",
            fat: "6",
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            amount: "2",
            unit: "cup",
            customFood: expectedCustomFood(
                defaultQuantity: 2,
                defaultUnit: "cup",
                energy: 100,
                protein: 10,
                carbs: 20,
                fat: 2,
                servings: [CustomFoodServingWrite(unit: "cup", gramsPerUnit: 120)],
            ),
            logIntent: expectedIntent(amount: "2", unit: "cup"),
            draftNutrients: standardDraftNutrients(
                energy: "300", protein: "30", carbs: "60", fat: "6",
            ),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        let customFood = try? XCTUnwrap(store.state.pendingReview?.customFood)
        XCTAssertEqual(customFood?.servings.count, 1)
        XCTAssertEqual(customFood?.servings.first?.gramsPerUnit, 120)
        await store.finish()
    }

    func testReviewSaveAndLogServingValidationErrors() async {
        let cases: [([ServingEditorRow], AdHocLogFormError, String)] = [
            (
                [ServingEditorRow(id: "row-1", unit: " ", gramsPerUnit: "50")],
                .servingUnitRequired,
                String(localized: "library.editor.error.servingUnit"),
            ),
            (
                [
                    ServingEditorRow(id: "row-1", unit: "cup", gramsPerUnit: "50"),
                    ServingEditorRow(id: "row-2", unit: " cup ", gramsPerUnit: "60"),
                ],
                .servingUnitDuplicate(unit: "cup"),
                String(
                    format: String(localized: "library.editor.error.servingDuplicate"),
                    "cup",
                ),
            ),
            (
                [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "abc")],
                .servingGramsInvalid(unit: "slice"),
                String(
                    format: String(localized: "library.editor.error.servingGrams"),
                    "slice",
                ),
            ),
            (
                [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "")],
                .servingGramsInvalid(unit: "slice"),
                String(
                    format: String(localized: "library.editor.error.servingGrams"),
                    "slice",
                ),
            ),
            (
                [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "0")],
                .servingGramsInvalid(unit: "slice"),
                String(
                    format: String(localized: "library.editor.error.servingGrams"),
                    "slice",
                ),
            ),
            (
                [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "-1")],
                .servingGramsInvalid(unit: "slice"),
                String(
                    format: String(localized: "library.editor.error.servingGrams"),
                    "slice",
                ),
            ),
        ]
        XCTAssertEqual(
            String(localized: "library.editor.error.servingUnit"),
            "Choose a serving unit.",
        )
        XCTAssertEqual(
            String(format: String(localized: "library.editor.error.servingDuplicate"), "cup"),
            "The serving unit \"cup\" is already in use.",
        )
        XCTAssertEqual(
            String(format: String(localized: "library.editor.error.servingGrams"), "slice"),
            "Enter a valid gram weight for slice.",
        )

        for (servings, expectedError, expectedMessage) in cases {
            var state = loadedState(
                mode: .saveAndLog,
                unit: "cup",
                amount: "2",
                portionWeightText: "300",
                servings: servings,
                energy: "300",
                protein: "30",
                carbs: "60",
                fat: "6",
            )
            state.isDirty = true
            state.formError = "Previous error"
            let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
            let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
            let store = makeStore(
                state: state, createRequests: createRequests, logSubmissions: logSubmissions,
            )
            await store.send(.reviewRequested) {
                $0.hasAttemptedReview = true
                $0.formError = expectedMessage
                $0.pendingReview = nil
                $0.isReviewAlertPresented = false
            }
            XCTAssertEqual(store.state.pendingReview, nil)
            XCTAssertEqual(store.state.latestIssuedReviewID, nil)
            XCTAssertFalse(store.state.isReviewAlertPresented)
            XCTAssertEqual(store.state.formError, expectedMessage)
            XCTAssertTrue(createRequests.value.isEmpty)
            XCTAssertTrue(logSubmissions.value.isEmpty)
            // The expected error is exercised by the message assertion above;
            // ensure the case remains the exact case under test.
            XCTAssertEqual(expectedError.message(definitions: definitions), expectedMessage)
            await store.finish()
        }

        var missingWeight = loadedState(
            mode: .saveAndLog,
            unit: "cup",
            amount: "2",
            portionWeightText: "",
            servings: [],
            energy: "300",
            protein: "30",
            carbs: "60",
            fat: "6",
        )
        missingWeight.isDirty = true
        let missingStore = makeStore(
            state: missingWeight,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await missingStore.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = String(localized: "library.adHoc.error.portionWeightRequired")
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
        }
        XCTAssertEqual(
            missingStore.state.formError,
            String(localized: "library.adHoc.error.portionWeightRequired"),
        )
        XCTAssertNil(missingStore.state.pendingReview)
        await missingStore.finish()
    }

    func testLogOnlyReviewIgnoresCategoriesAndServingsAndWireDraftIsUnchanged() async {
        var state = loadedState(
            allowsSavingFood: true,
            mode: .logOnly,
            unit: "g",
            amount: "100",
            categoriesText: "Grain, Dairy",
            servings: [ServingEditorRow(id: "row-1", unit: "", gramsPerUnit: "abc")],
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .logOnly,
            customFood: nil,
            logIntent: nil,
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview, expectedReview)
        XCTAssertEqual(store.state.pendingReview?.mode, .logOnly)
        XCTAssertNil(store.state.pendingReview?.customFood)
        XCTAssertNil(store.state.pendingReview?.logIntent)
        XCTAssertEqual(store.state.pendingReview?.draft, expectedReview.draft)
        XCTAssertTrue(store.state.isReviewAlertPresented)
        XCTAssertNil(store.state.formError)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testDisallowedSavingForcesLogOnlyReviewEvenIfModeWasSaveAndLog() async {
        var state = loadedState(
            allowsSavingFood: false,
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "Grain",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        let expectedReview = expectedReview(
            mode: .logOnly,
            customFood: nil,
            logIntent: nil,
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview?.mode, .logOnly)
        XCTAssertNil(store.state.pendingReview?.customFood)
        XCTAssertNil(store.state.pendingReview?.logIntent)
        XCTAssertEqual(store.state.pendingReview?.draft, expectedReview.draft)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testSaveAndLogSuccessFlowCreatesFoodLogsProductAndEmitsLogged() async throws {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "Grain",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        state.isDirty = true
        let context = state.requestContext
        let log = FoodLog(
            id: "server-log",
            logDate: date,
            mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Millet")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [],
        )
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            logResult: .success([log]),
        )
        let expectedCustomFood = expectedCustomFood(
            categories: ["grain"],
            servings: [CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25)],
        )
        let expectedIntent = expectedIntent()
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood,
            logIntent: expectedIntent,
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview, expectedReview)
        XCTAssertTrue(store.state.isReviewAlertPresented)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)

        let review = try XCTUnwrap(store.state.pendingReview)
        let reviewContext = try XCTUnwrap(store.state.latestIssuedReviewContext)
        await store.send(.reviewConfirmed(review: review, context: reviewContext)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = review.id
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.isSavingFood = true
        }
        await store.receive(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: review.id, name: "Millet", intent: expectedIntent,
            result: .success("food-1"),
        )) {
            $0.activeWriteRequestID = UUID(1)
            $0.isSavingFood = false
            $0.savedFoodID = "food-1"
            $0.savedFoodName = "Millet"
            $0.savedLogIntent = expectedIntent
            $0.savedFoodIntentID = review.id
            $0.isDirty = false
            $0.savedFoodLogState = .logging
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
        }
        let productDraft = expectedIntent.logSubmissionDraft(productID: "food-1")
        await store.receive(.savedLogCompleted(
            requestID: UUID(1), context: context, generation: generation,
            intentID: review.id, intent: expectedIntent, drafts: [productDraft],
            result: .success([log]),
        )) {
            $0.activeWriteRequestID = nil
            $0.savedFoodLogState = .logged(logID: "server-log")
            $0.submissionState = .completed(logID: "server-log")
            $0.isDirty = false
        }
        let event = LibraryLoggedEvent(
            intentID: review.id, drafts: [productDraft], logs: [log],
            accountID: accountID, generation: generation, date: date, slot: .lunch,
            presentationID: presentationID,
        )
        await store.receive(.delegate(.logged(event: event)))
        XCTAssertEqual(createRequests.value, [expectedCustomFood])
        XCTAssertEqual(logSubmissions.value, [[productDraft]])
        XCTAssertEqual(store.state.submissionState, .completed(logID: "server-log"))
        XCTAssertEqual(store.state.savedFoodLogState, .logged(logID: "server-log"))
        XCTAssertEqual(store.state.savedFoodName, "Millet")
        XCTAssertEqual(store.state.savedFoodID, "food-1")
        XCTAssertEqual(store.state.savedFoodIntentID, "review-1")
        XCTAssertFalse(store.state.hasUnsavedChanges)
        await store.finish()
    }

    func testLogFailureAfterFoodCreatedRetriesExistingFoodWithoutSecondCreate() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "Grain",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        state.isDirty = true
        let context = state.requestContext
        let log = FoodLog(
            id: "server-log",
            logDate: date,
            mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Millet")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [],
        )
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            logResult: .failure(.failed("Offline")),
        )
        let expectedCustomFood = expectedCustomFood(
            categories: ["grain"],
            servings: [CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25)],
        )
        let expectedIntent = expectedIntent()
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood,
            logIntent: expectedIntent,
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        await store.send(.reviewConfirmed(review: expectedReview, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = "review-1"
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.isSavingFood = true
        }
        await store.receive(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", name: "Millet", intent: expectedIntent,
            result: .success("food-1"),
        )) {
            $0.activeWriteRequestID = UUID(1)
            $0.isSavingFood = false
            $0.savedFoodID = "food-1"
            $0.savedFoodName = "Millet"
            $0.savedLogIntent = expectedIntent
            $0.savedFoodIntentID = "review-1"
            $0.savedFoodLogState = .logging
            $0.isDirty = false
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
        }
        let productDraft = expectedIntent.logSubmissionDraft(productID: "food-1")
        await store.receive(.savedLogCompleted(
            requestID: UUID(1), context: context, generation: generation,
            intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
            result: .failure(.failed("Offline")),
        )) {
            $0.activeWriteRequestID = nil
            $0.savedFoodLogState = .failed(message: "Offline")
        }
        XCTAssertEqual(store.state.savedFoodID, "food-1")
        XCTAssertEqual(createRequests.value.count, 1)
        XCTAssertEqual(store.state.savedFoodLogState, .failed(message: "Offline"))
        await waitForLogSubmissions(logSubmissions, count: 1)
        XCTAssertEqual(logSubmissions.value.count, 1)

        store.dependencies.adHocLogClient.log.submit = { drafts, _, _, completion in
            logSubmissions.withValue { $0.append(drafts) }
            completion(.success([log]))
        }
        await store.send(.retrySavedFoodLog) {
            $0.savedFoodLogState = .logging
            $0.activeWriteRequestID = UUID(2)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
        }
        XCTAssertEqual(createRequests.value.count, 1)
        await store.receive(.savedLogCompleted(
            requestID: UUID(2), context: context, generation: generation,
            intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
            result: .success([log]),
        )) {
            $0.activeWriteRequestID = nil
            $0.savedFoodLogState = .logged(logID: "server-log")
            $0.submissionState = .completed(logID: "server-log")
            $0.isDirty = false
        }
        let event = LibraryLoggedEvent(
            intentID: "review-1", drafts: [productDraft], logs: [log],
            accountID: accountID, generation: generation, date: date, slot: .lunch,
            presentationID: presentationID,
        )
        await store.receive(.delegate(.logged(event: event)))
        XCTAssertEqual(createRequests.value.count, 1)
        XCTAssertEqual(logSubmissions.value, [[productDraft], [productDraft]])
        await store.finish()
    }

    private func waitForLogSubmissions(
        _ submissions: LockIsolated<[[LogSubmissionDraft]]>,
        count: Int,
    ) async {
        for _ in 0 ..< 1000 where submissions.value.count < count {
            await Task.yield()
        }
    }

    func testFoodCreatedFailedShowsFailureMessageAndKeepsFormReviewable() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "Grain",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            createResult: .failure(.failed("Offline")),
        )
        let expectedCustomFood = expectedCustomFood(
            categories: ["grain"],
            servings: [CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25)],
        )
        let expectedIntent = expectedIntent()
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood,
            logIntent: expectedIntent,
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        await store.send(.reviewConfirmed(review: expectedReview, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = "review-1"
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.isSavingFood = true
        }
        await store.receive(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", name: "Millet", intent: expectedIntent,
            result: .failure(.failed("Offline")),
        )) {
            $0.activeWriteRequestID = nil
            $0.isSavingFood = false
            $0.formError = "Offline"
        }
        XCTAssertNil(store.state.savedFoodID)
        XCTAssertEqual(store.state.savedFoodLogState, .none)
        XCTAssertEqual(store.state.submissionState, .idle)
        XCTAssertTrue(store.state.canReview)
        XCTAssertEqual(createRequests.value.count, 1)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testFoodCreatedUncertainShowsUncertainMessage() async {
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "Grain",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        state.isDirty = true
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            createResult: .failure(.uncertain("timed out")),
        )
        let expectedCustomFood = expectedCustomFood(
            categories: ["grain"],
            servings: [CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25)],
        )
        let expectedIntent = expectedIntent()
        let expectedReview = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood,
            logIntent: expectedIntent,
            draftNutrients: standardDraftNutrients(),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "review-1"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        await store.send(.reviewConfirmed(review: expectedReview, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = "review-1"
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.isSavingFood = true
        }
        let uncertainMessage = String(
            localized: "library.editor.create.uncertain",
            defaultValue: "CalCo couldn't confirm whether this food was saved. Check the library before trying again.",
        )
        await store.receive(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", name: "Millet", intent: expectedIntent,
            result: .failure(.uncertain("timed out")),
        )) {
            $0.activeWriteRequestID = nil
            $0.isSavingFood = false
            $0.formError = uncertainMessage
        }
        XCTAssertEqual(
            store.state.formError,
            "CalCo couldn't confirm whether this food was saved. Check the library before trying again.",
        )
        XCTAssertNil(store.state.savedFoodID)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        XCTAssertEqual(createRequests.value.count, 1)
        await store.finish()
    }

    func testSaveAndLogConfirmWithoutCustomFoodSetsSaveSetupError() async {
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil),
            date: date,
            mealSlot: .lunch,
            amount: "100",
            unit: "g",
            notes: nil,
            timeZone: "Asia/Kolkata",
        )
        let review = AdHocReview(
            id: "review-1",
            mode: .saveAndLog,
            name: "Millet",
            amount: "100",
            unit: "g",
            date: date,
            mealSlot: .lunch,
            draft: draft,
            customFood: nil,
            logIntent: nil,
        )
        var state = loadedState(allowsSavingFood: true, mode: .saveAndLog, unit: "g", amount: "100")
        let context = state.requestContext
        state.latestIssuedReviewID = review.id
        state.latestIssuedReview = review
        state.latestIssuedReviewContext = context
        state.pendingReview = review
        state.isReviewAlertPresented = true
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state, createRequests: createRequests, logSubmissions: logSubmissions,
        )
        await store.send(.reviewConfirmed(review: review, context: context)) {
            $0.formError = String(localized: "library.adHoc.error.saveSetup")
        }
        XCTAssertEqual(store.state.formError, "The saved food setup is incomplete.")
        XCTAssertEqual(store.state.pendingReview, review)
        XCTAssertNil(store.state.confirmedReviewID)
        XCTAssertFalse(store.state.isSavingFood)
        XCTAssertEqual(store.state.submissionState, .idle)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testStaleWriteCompletionsAreIgnored() async throws {
        let expectedCustomFood = expectedCustomFood(
            categories: ["grain"],
            servings: [CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25)],
        )
        let expectedIntent = expectedIntent()
        let review = expectedReview(
            mode: .saveAndLog,
            customFood: expectedCustomFood,
            logIntent: expectedIntent,
            draftNutrients: standardDraftNutrients(),
        )
        var state = loadedState(
            mode: .saveAndLog,
            unit: "g",
            amount: "100",
            categoriesText: "Grain",
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        state.pendingReview = nil
        state.isReviewAlertPresented = false
        state.confirmedReviewID = "review-1"
        state.activeWriteRequestID = UUID(0)
        state.activeWriteGeneration = generation
        state.activeWriteAccountID = accountID
        state.isSavingFood = true
        state.latestIssuedReviewID = "review-1"
        state.latestIssuedReview = review
        let context = state.requestContext
        let log = FoodLog(
            id: "server-log",
            logDate: date,
            mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Millet")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [],
        )
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let pendingCompletions = LockIsolated<[(LogSubmissionServiceResult) -> Void]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            logResult: .success([log]),
        )
        store.dependencies.adHocLogClient.log.submit = { drafts, _, _, completion in
            logSubmissions.withValue { $0.append(drafts) }
            pendingCompletions.withValue { $0.append(completion) }
        }
        let before = store.state
        let staleFoodCreated: [FoodLogCreateAdHoc.Action] = [
            .foodCreated(
                requestID: UUID(9), context: context, generation: generation,
                intentID: "review-1", name: "Millet", intent: expectedIntent,
                result: .success("food-1"),
            ),
            .foodCreated(
                requestID: UUID(0), context: context, generation: generation + 1,
                intentID: "review-1", name: "Millet", intent: expectedIntent,
                result: .success("food-1"),
            ),
            .foodCreated(
                requestID: UUID(0), context: RequestContext(
                    accountID: accountID, generation: generation,
                    presentationID: UUID(999),
                ), generation: generation,
                intentID: "review-1", name: "Millet", intent: expectedIntent,
                result: .success("food-1"),
            ),
            .foodCreated(
                requestID: UUID(0), context: RequestContext(
                    accountID: "other-account", generation: generation,
                    presentationID: presentationID,
                ), generation: generation,
                intentID: "review-1", name: "Millet", intent: expectedIntent,
                result: .success("food-1"),
            ),
        ]
        for action in staleFoodCreated {
            await store.send(action)
            XCTAssertEqual(store.state, before)
        }
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)

        await store.send(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", name: "Millet", intent: expectedIntent,
            result: .success("food-1"),
        )) {
            $0.activeWriteRequestID = UUID(0)
            $0.isSavingFood = false
            $0.savedFoodID = "food-1"
            $0.savedFoodName = "Millet"
            $0.savedLogIntent = expectedIntent
            $0.savedFoodIntentID = "review-1"
            $0.savedFoodLogState = .logging
            $0.isDirty = false
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
        }
        let loggingState = store.state
        await waitForLogSubmissions(logSubmissions, count: 1)
        let productDraft = expectedIntent.logSubmissionDraft(productID: "food-1")

        let staleCompleted: [FoodLogCreateAdHoc.Action] = [
            .savedLogCompleted(
                requestID: UUID(0), context: context, generation: generation + 1,
                intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
                result: .success([log]),
            ),
            .savedLogCompleted(
                requestID: UUID(0), context: RequestContext(
                    accountID: accountID, generation: generation,
                    presentationID: UUID(999),
                ), generation: generation,
                intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
                result: .success([log]),
            ),
            .savedLogCompleted(
                requestID: UUID(9), context: context, generation: generation,
                intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
                result: .success([log]),
            ),
            .savedLogCompleted(
                requestID: UUID(0), context: RequestContext(
                    accountID: "other-account", generation: generation,
                    presentationID: presentationID,
                ), generation: generation,
                intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
                result: .success([log]),
            ),
        ]
        for action in staleCompleted {
            await store.send(action)
            XCTAssertEqual(store.state, loggingState)
        }
        XCTAssertEqual(logSubmissions.value.count, 1)

        let completion = try XCTUnwrap(pendingCompletions.value.first)
        completion(.success([log]))
        await store.receive(.savedLogCompleted(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
            result: .success([log]),
        )) {
            $0.activeWriteRequestID = nil
            $0.savedFoodLogState = .logged(logID: "server-log")
            $0.submissionState = .completed(logID: "server-log")
            $0.isDirty = false
        }
        let event = LibraryLoggedEvent(
            intentID: "review-1", drafts: [productDraft], logs: [log],
            accountID: accountID, generation: generation, date: date, slot: .lunch,
            presentationID: presentationID,
        )
        await store.receive(.delegate(.logged(event: event)))
        await store.send(.savedLogCompleted(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
            result: .success([log]),
        ))
        await store.finish()
    }

    func testAssistantDraftPrefillsCategoriesAndServingRows() async throws {
        let draft = try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "Review",
            draft: AssistantFoodDraftPayload(
                name: "Millet",
                categories: ["Breakfast", "Grain"],
                nutrients: [
                    .init(code: "ENERGY_KCAL", amountPer100g: "350"),
                    .init(code: "PROTEIN_G", amountPer100g: "10"),
                    .init(code: "CARBS_G", amountPer100g: "70"),
                    .init(code: "FAT_G", amountPer100g: "3"),
                ],
                servings: [
                    .init(unit: "portion", gramsPerUnit: "100"),
                    .init(unit: "cup", gramsPerUnit: "50.5"),
                ],
            ),
            suggestedLog: AssistantSuggestedLog(
                amount: "300", unit: "g", totalWeightGrams: "300",
            ),
            warnings: [],
        )
        let state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
            assistantDraft: draft,
            allowsSavingFood: true,
        )
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            makeID: "ai-review",
        )
        await store.send(.load) {
            $0.loadRequestID = UUID(0)
            $0.loadPhase = .loading
            $0.formError = nil
            $0.assistantServingGrams = [:]
            $0.assistantPortionWeightGrams = nil
            $0.assistantQuantityNeedsReview = false
        }
        await store.receive(.loadCompleted(
            requestID: UUID(0),
            context: context,
            result: .success(.init(definitions: definitions, units: [])),
        )) {
            $0.loadRequestID = nil
            $0.loadPhase = .loaded
            $0.definitions = self.definitions
            $0.loadedUnits = [FoodUnit(code: "g", name: "Gram")]
            $0.units = [
                FoodUnit(code: "g", name: "Gram"),
                FoodUnit(code: "portion", name: "Portion", kind: "serving"),
                FoodUnit(code: "cup", name: "Cup", kind: "serving"),
            ]
            $0.name = "Millet"
            $0.brand = ""
            $0.amount = "300"
            $0.unit = "g"
            $0.portionWeightText = "300"
            $0.assistantServingGrams = ["portion": 100, "cup": self.dec("50.5")]
            $0.assistantPortionWeightGrams = 300
            $0.categoriesText = "breakfast, grain"
            $0.servings = [
                ServingEditorRow(
                    id: UUID(1).uuidString.lowercased(),
                    unit: "portion",
                    gramsPerUnit: "100",
                ),
                ServingEditorRow(
                    id: UUID(2).uuidString.lowercased(),
                    unit: "cup",
                    gramsPerUnit: "50.5",
                ),
            ]
            $0.isDirty = true
            $0.nutrientEditor = .init(definitions: self.definitions, initial: [
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "1050", unit: "kcal"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "30", unit: "g"),
                NutrientAmountValue(code: "CARBS_G", amount: "210", unit: "g"),
                NutrientAmountValue(code: "FAT_G", amount: "9", unit: "g"),
            ])
        }
        XCTAssertEqual(store.state.categoriesText, "breakfast, grain")
        XCTAssertEqual(store.state.servings.map(\.unit), ["portion", "cup"])
        XCTAssertEqual(store.state.servings.map(\.gramsPerUnit), ["100", "50.5"])
        XCTAssertEqual(
            store.state.servings.map(\.id),
            [UUID(1).uuidString.lowercased(), UUID(2).uuidString.lowercased()],
        )
        XCTAssertEqual(
            store.state.assistantServingGrams,
            ["portion": 100, "cup": dec("50.5")],
        )

        await store.send(.modeChanged(.saveAndLog)) {
            $0.mode = .saveAndLog
            $0.isDirty = true
            $0.formError = nil
        }
        let expectedCustomFood = CustomFoodWriteRequest(
            name: "Millet",
            brand: nil,
            categories: ["breakfast", "grain"],
            defaultQuantity: 300,
            defaultUnit: "g",
            nutrients: [
                CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 350),
                CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 10),
                CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 70),
                CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 3),
            ],
            servings: [
                CustomFoodServingWrite(unit: "portion", gramsPerUnit: 100),
                CustomFoodServingWrite(unit: "cup", gramsPerUnit: dec("50.5")),
            ],
        )
        let expectedReview = expectedReview(
            id: "ai-review",
            mode: .saveAndLog,
            amount: "300",
            unit: "g",
            customFood: expectedCustomFood,
            logIntent: expectedIntent(amount: "300", unit: "g"),
            draftNutrients: standardDraftNutrients(
                energy: "1050", protein: "30", carbs: "210", fat: "9",
            ),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "ai-review"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview?.customFood, expectedCustomFood)
        XCTAssertEqual(
            store.state.pendingReview?.customFood?.servings.map(\.unit),
            ["portion", "cup"],
        )
        XCTAssertEqual(store.state.pendingReview?.customFood?.servings.count, 2)
        await store.finish()
    }

    func testAssistantServingRowEditUpdatesPortionWeightAndSaveAndLogReview() async throws {
        let draft = try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "Review",
            draft: AssistantFoodDraftPayload(
                name: "Millet",
                nutrients: [
                    .init(code: "ENERGY_KCAL", amountPer100g: "100"),
                    .init(code: "PROTEIN_G", amountPer100g: "4"),
                    .init(code: "CARBS_G", amountPer100g: "10"),
                    .init(code: "FAT_G", amountPer100g: "2"),
                ],
                servings: [.init(unit: "bowl", gramsPerUnit: "40")],
            ),
            suggestedLog: AssistantSuggestedLog(
                amount: "1", unit: "bowl", totalWeightGrams: "40",
            ),
            warnings: [],
        )
        let state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
            assistantDraft: draft,
            allowsSavingFood: true,
        )
        let context = state.requestContext
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(
            state: state,
            createRequests: createRequests,
            logSubmissions: logSubmissions,
            makeID: "ai-review",
        )
        await store.send(.load) {
            $0.loadRequestID = UUID(0)
            $0.loadPhase = .loading
            $0.formError = nil
            $0.assistantServingGrams = [:]
            $0.assistantPortionWeightGrams = nil
            $0.assistantQuantityNeedsReview = false
        }
        await store.receive(.loadCompleted(
            requestID: UUID(0),
            context: context,
            result: .success(.init(definitions: definitions, units: [])),
        )) {
            $0.loadRequestID = nil
            $0.loadPhase = .loaded
            $0.definitions = self.definitions
            $0.loadedUnits = [FoodUnit(code: "g", name: "Gram")]
            $0.units = [
                FoodUnit(code: "g", name: "Gram"),
                FoodUnit(code: "bowl", name: "Bowl", kind: "serving"),
            ]
            $0.name = "Millet"
            $0.brand = ""
            $0.amount = "1"
            $0.unit = "bowl"
            $0.portionWeightText = "40"
            $0.assistantServingGrams = ["bowl": 40]
            $0.assistantPortionWeightGrams = 40
            $0.categoriesText = ""
            $0.servings = [
                ServingEditorRow(
                    id: UUID(1).uuidString.lowercased(),
                    unit: "bowl",
                    gramsPerUnit: "40",
                ),
            ]
            $0.isDirty = true
            $0.nutrientEditor = .init(definitions: self.definitions, initial: [
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "40", unit: "kcal"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "1.6", unit: "g"),
                NutrientAmountValue(code: "CARBS_G", amount: "4", unit: "g"),
                NutrientAmountValue(code: "FAT_G", amount: "0.8", unit: "g"),
            ])
        }

        await store.send(.modeChanged(.saveAndLog)) {
            $0.mode = .saveAndLog
            $0.isDirty = true
            $0.formError = nil
        }
        await store.send(.servingUpdated(
            id: UUID(1).uuidString.lowercased(), unit: nil, gramsPerUnit: "50",
        )) {
            $0.servings[0].gramsPerUnit = "50"
            $0.portionWeightText = "50"
            $0.assistantPortionWeightGrams = 50
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.portionWeightText, "50")
        XCTAssertEqual(store.state.amount, "1")
        XCTAssertEqual(store.state.unit, "bowl")

        let expectedCustomFood = CustomFoodWriteRequest(
            name: "Millet",
            brand: nil,
            categories: [],
            defaultQuantity: 1,
            defaultUnit: "bowl",
            nutrients: [
                CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 80),
                CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: dec("3.2")),
                CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 8),
                CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: dec("1.6")),
            ],
            servings: [CustomFoodServingWrite(unit: "bowl", gramsPerUnit: 50)],
        )
        let expectedIntent = SavedFoodLogIntent(
            date: date, mealSlot: .lunch, amount: "1", unit: "bowl",
            notes: nil, timeZone: "Asia/Kolkata",
        )
        let expected = expectedReview(
            id: "ai-review",
            mode: .saveAndLog,
            amount: "1",
            unit: "bowl",
            customFood: expectedCustomFood,
            logIntent: expectedIntent,
            draftNutrients: standardDraftNutrients(
                energy: "40", protein: "1.6", carbs: "4", fat: "0.8",
            ),
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.pendingReview = expected
            $0.latestIssuedReview = expected
            $0.latestIssuedReviewID = "ai-review"
            $0.latestIssuedReviewContext = context
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        XCTAssertEqual(store.state.pendingReview?.customFood, expectedCustomFood)
        XCTAssertEqual(store.state.pendingReview?.logIntent, expectedIntent)
        XCTAssertTrue(createRequests.value.isEmpty)
        XCTAssertTrue(logSubmissions.value.isEmpty)
        await store.finish()
    }

    func testAssistantServingRowRenameRebuildsUnitsAndFallsBackToGrams() async {
        var state = loadedState(
            allowsSavingFood: true,
            mode: .saveAndLog,
            unit: "bowl",
            amount: "1",
            portionWeightText: "40",
            servings: [ServingEditorRow(id: "row-1", unit: "bowl", gramsPerUnit: "40")],
            units: [FoodUnit(code: "g", name: "Gram", kind: "mass")],
        )
        state.assistantServingGrams = ["bowl": 40]
        state.assistantPortionWeightGrams = 40
        let store = makeStore(
            state: state,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await store.send(.servingUpdated(id: "row-1", unit: "cup", gramsPerUnit: nil)) {
            $0.servings[0].unit = "cup"
            $0.units = [
                FoodUnit(code: "g", name: "Gram", kind: "mass"),
                FoodUnit(code: "cup", name: "Cup", kind: "serving"),
            ]
            $0.assistantServingGrams = [:]
            $0.unit = "g"
            $0.amount = "40"
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.units.map(\.code), ["g", "cup"])
        XCTAssertFalse(store.state.units.contains(where: { $0.code == "bowl" }))
        XCTAssertEqual(store.state.unit, "g")
        XCTAssertEqual(store.state.amount, "40")
        XCTAssertFalse(store.state.assistantQuantityNeedsReview)
        await store.finish()
    }

    func testAssistantServingRowRemovalFallsBackToGramsOrRequiresReview() async {
        let withWeight = loadedState(
            allowsSavingFood: true,
            mode: .saveAndLog,
            unit: "bowl",
            amount: "1",
            portionWeightText: "40",
            servings: [ServingEditorRow(id: "row-1", unit: "bowl", gramsPerUnit: "40")],
            units: [FoodUnit(code: "g", name: "Gram", kind: "mass")],
        )
        var weighted = withWeight
        weighted.assistantServingGrams = ["bowl": 40]
        weighted.assistantPortionWeightGrams = 40
        let weightedStore = makeStore(
            state: weighted,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await weightedStore.send(.servingRemoved(id: "row-1")) {
            $0.servings = []
            $0.units = [FoodUnit(code: "g", name: "Gram", kind: "mass")]
            $0.assistantServingGrams = [:]
            $0.unit = "g"
            $0.amount = "40"
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(weightedStore.state.unit, "g")
        XCTAssertEqual(weightedStore.state.amount, "40")
        XCTAssertFalse(weightedStore.state.assistantQuantityNeedsReview)
        await weightedStore.finish()

        var withoutWeight = withWeight
        withoutWeight.portionWeightText = ""
        withoutWeight.assistantServingGrams = ["bowl": 40]
        let conversionError = String(localized: "library.adHoc.error.unitConversion")
        let unweightedStore = makeStore(
            state: withoutWeight,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await unweightedStore.send(.servingRemoved(id: "row-1")) {
            $0.servings = []
            $0.units = [FoodUnit(code: "g", name: "Gram", kind: "mass")]
            $0.assistantServingGrams = [:]
            $0.unit = "g"
            $0.assistantQuantityNeedsReview = true
            $0.formError = conversionError
            $0.isDirty = true
        }
        XCTAssertEqual(unweightedStore.state.amount, "1", "Amount stays without a known portion weight.")
        XCTAssertTrue(unweightedStore.state.assistantQuantityNeedsReview)
        XCTAssertEqual(unweightedStore.state.formError, conversionError)
        await unweightedStore.finish()
    }

    func testReviewMessageTextIncludesSaveNoteOnlyInSaveAndLogMode() {
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil),
            date: date,
            mealSlot: .lunch,
            amount: "350",
            unit: "g",
            notes: nil,
            timeZone: "Asia/Kolkata",
        )
        let logOnlyReview = AdHocReview(
            id: "review-1", mode: .logOnly, name: "Millet", amount: "350", unit: "g",
            date: date, mealSlot: .lunch, draft: draft, customFood: nil, logIntent: nil,
        )
        let saveReview = AdHocReview(
            id: "review-1", mode: .saveAndLog, name: "Millet", amount: "350", unit: "g",
            date: date, mealSlot: .lunch, draft: draft, customFood: nil, logIntent: nil,
        )
        let base = String(
            format: String(localized: "library.adHoc.review.message"),
            "Millet", DisplayNumberFormat.decimal("350"), "g",
        )
        let saveNote = String(localized: "library.adHoc.review.saveNote")
        XCTAssertEqual(FoodLogCreateAdHoc.Content.reviewMessageText(for: logOnlyReview), base)
        XCTAssertFalse(
            FoodLogCreateAdHoc.Content.reviewMessageText(for: logOnlyReview).contains(saveNote),
        )
        XCTAssertEqual(
            FoodLogCreateAdHoc.Content.reviewMessageText(for: saveReview),
            base + "\n" + saveNote,
        )
        XCTAssertEqual(saveNote, "Also saves it to My Foods.")
    }

    func testSavedFoodTextUsesFoodNameNotID() {
        var state = loadedState()
        state.savedFoodID = "food-123"
        state.savedFoodName = "Millet"
        let text = FoodLogCreateAdHoc.Content.savedFoodText(for: state)
        XCTAssertEqual(
            text,
            String(format: String(localized: "library.adHoc.savedFood"), "Millet"),
        )
        XCTAssertEqual(text, "Saved “Millet” to My Foods")
        XCTAssertTrue(text.contains("Millet"))
        XCTAssertFalse(text.contains("food-123"))

        state.savedFoodName = nil
        let emptyText = FoodLogCreateAdHoc.Content.savedFoodText(for: state)
        XCTAssertEqual(
            emptyText,
            String(format: String(localized: "library.adHoc.savedFood"), ""),
        )
        XCTAssertFalse(emptyText.contains("food-123"))
    }

    func testDirtyCategoriesOrServingsBlockSheetDismissal() async {
        var sheetState = CustomFoodCreate.State(
            entry: .adHocLog,
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
        )
        let baseAdHoc = loadedState(allowsSavingFood: true, mode: .saveAndLog)
        sheetState.adHoc = baseAdHoc
        XCTAssertFalse(sheetState.hasUnsavedWork)
        XCTAssertFalse(sheetState.isSheetDismissalLocked)

        let categoryStore = makeStore(
            state: baseAdHoc,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await categoryStore.send(.categoriesChanged("Grain")) {
            $0.categoriesText = "Grain"
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertTrue(categoryStore.state.hasUnsavedChanges)
        var categorySheet = sheetState
        categorySheet.adHoc = categoryStore.state
        XCTAssertTrue(categorySheet.hasUnsavedWork)
        XCTAssertTrue(categorySheet.isSheetDismissalLocked)
        await categoryStore.finish()

        let addedBase = loadedState(allowsSavingFood: true, mode: .saveAndLog)
        let addedStore = makeStore(
            state: addedBase,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await addedStore.send(.servingAdded) {
            $0.servings = [ServingEditorRow(id: UUID(0).uuidString.lowercased())]
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertTrue(addedStore.state.hasUnsavedChanges)
        var addedSheet = sheetState
        addedSheet.adHoc = addedStore.state
        XCTAssertTrue(addedSheet.hasUnsavedWork)
        XCTAssertTrue(addedSheet.isSheetDismissalLocked)
        await addedStore.finish()

        let removedBase = loadedState(
            allowsSavingFood: true,
            mode: .saveAndLog,
            servings: [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")],
        )
        let removedStore = makeStore(
            state: removedBase,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await removedStore.send(.servingRemoved(id: "row-1")) {
            $0.servings = []
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertTrue(removedStore.state.hasUnsavedChanges)
        var removedSheet = sheetState
        removedSheet.adHoc = removedStore.state
        XCTAssertTrue(removedSheet.hasUnsavedWork)
        XCTAssertTrue(removedSheet.isSheetDismissalLocked)
        await removedStore.finish()

        let updatedBase = loadedState(
            allowsSavingFood: true,
            mode: .saveAndLog,
            servings: [ServingEditorRow(id: "row-1", unit: "", gramsPerUnit: "")],
        )
        let updatedStore = makeStore(
            state: updatedBase,
            createRequests: LockIsolated([]),
            logSubmissions: LockIsolated([]),
        )
        await updatedStore.send(.servingUpdated(id: "row-1", unit: "slice", gramsPerUnit: "25")) {
            $0.servings[0].unit = "slice"
            $0.servings[0].gramsPerUnit = "25"
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertTrue(updatedStore.state.hasUnsavedChanges)
        var updatedSheet = sheetState
        updatedSheet.adHoc = updatedStore.state
        XCTAssertTrue(updatedSheet.hasUnsavedWork)
        XCTAssertTrue(updatedSheet.isSheetDismissalLocked)
        await updatedStore.finish()
    }
}
