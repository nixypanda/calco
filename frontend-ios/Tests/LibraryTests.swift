@testable import CalCo
import ComposableArchitecture
import XCTest

private actor LibraryDeleteGate {
    private var didEnter = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func markEntered() {
        didEnter = true
        let pending = enteredWaiters
        enteredWaiters = []
        for waiter in pending {
            waiter.resume()
        }
    }

    func entered() async {
        if didEnter {
            return
        }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func wait() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume()
        }
    }
}

@MainActor
final class LibraryTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let generation: UInt64 = 42
    private let accountID = "account-a"
    private let presentationID = UUID(100)

    private var context: LibraryLogContext {
        LibraryLogContext(date: date, mealSlot: .lunch)
    }

    private func makeStore(
        client: Library.Client,
    ) -> TestStore<Library.State, Library.Action> {
        TestStore(
            initialState: Library.State(
                accountID: accountID,
                generation: generation,
                logContext: context,
                today: date,
                presentationID: presentationID,
            ),
        ) {
            Library()
        } withDependencies: {
            $0.libraryClient = client
            $0.uuid = .incrementing
        }
    }

    private func load(
        _ store: TestStore<Library.State, Library.Action>,
        requestID: UUID = UUID(0),
    ) async {
        await store.send(.load) {
            $0.phase = .loading
            $0.loadRequestID = requestID
            $0.refreshError = nil
        }
    }

    private func receiveLoad(
        _ store: TestStore<Library.State, Library.Action>,
        requestID: UUID,
        foods: [CustomFood],
        sortedFoods: [CustomFood],
    ) async {
        await store.receive(.loadCompleted(
            requestID: requestID,
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .success(foods),
        )) {
            $0.foods = sortedFoods
            $0.phase = .loaded
            $0.loadRequestID = requestID
        }
    }

    private func openAndLoadDetail(
        _ store: TestStore<Library.State, Library.Action>,
        food: CustomFood,
        detailPresentationID: UUID = UUID(0),
        loadRequestID: UUID = UUID(1),
    ) async throws {
        let detailContext = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: detailPresentationID,
        )
        await store.send(.openDetail(id: food.id)) {
            $0.detail = CustomFoodShow.State(
                foodID: food.id,
                accountID: self.accountID,
                generation: self.generation,
                presentationID: detailPresentationID,
            )
        }
        await store.receive(.delegate(.openDetail(
            id: food.id,
            date: date,
            generation: generation,
            presentationID: detailPresentationID,
        )))
        await store.send(.detail(.load)) {
            $0.detail?.phase = .loading
            $0.detail?.loadRequestID = loadRequestID
        }
        await store.receive(.detail(.loadCompleted(
            requestID: loadRequestID,
            context: detailContext,
            result: .success(food),
        ))) {
            $0.detail?.loadRequestID = nil
            $0.detail?.phase = .loaded(food)
        }
    }

    func testLoadSortsFiltersAndIgnoresStaleCompletion() async {
        let foods = [
            LibraryTestFixtures.food(id: "z", name: "Zucchini"),
            LibraryTestFixtures.food(id: "a", name: "Almonds"),
        ]
        let sortedFoods = [foods[1], foods[0]]
        let client = Library.Client(
            list: { _ in foods },
            customFood: { _, id in foods.first { $0.id == id } ?? foods[0] },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)

        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: foods, sortedFoods: sortedFoods)
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "z"])

        await store.send(.searchChanged("alm")) {
            $0.searchText = "alm"
        }
        XCTAssertEqual(store.state.filteredFoods.map(\.id), ["a"])

        // The first request's retained completion cannot rewrite rows after a
        // distinct refresh request has taken ownership.
        await store.send(.refresh) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }.finish()
        // The refresh returns the already-loaded rows, so the accepted
        // completion has no observable state mutation to assert.
        await store.receive(.loadCompleted(
            requestID: UUID(1),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .success(foods),
        ))
        await store.send(.loadCompleted(
            requestID: UUID(0),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .success([]),
        ))
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "z"])
        XCTAssertEqual(store.state.loadRequestID, UUID(1))
    }

    func testRefreshFailureKeepsExistingRowsAndShowsRefreshError() async {
        let first = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let attempts = LockIsolated(0)
        let client = Library.Client(
            list: { _ in
                let attempt = attempts.withValue { $0 += 1; return $0 }
                if attempt == 1 {
                    return [first]
                }
                throw CustomFoodServiceError.failed("offline")
            },
            customFood: { _, _ in first },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)

        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [first], sortedFoods: [first])
        await store.send(.refresh) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }
        await store.receive(.loadCompleted(
            requestID: UUID(1),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .failure(.failed("offline")),
        )) {
            $0.foods = [first]
            $0.phase = .loaded
            $0.refreshError = "offline"
            $0.loadRequestID = UUID(1)
        }
        XCTAssertEqual(store.state.foods.map(\.id), ["a"])
        XCTAssertEqual(store.state.refreshError, "offline")
    }

    func testUnauthorizedListLoadExpiresSession() async {
        let client = Library.Client(
            list: { _ in throw CustomFoodServiceError.unauthorized },
            customFood: { _, _ in throw CustomFoodServiceError.notFound("x") },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await store.receive(.loadCompleted(
            requestID: UUID(0),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .failure(.unauthorized),
        ))
        await store.receive(.delegate(.sessionExpired(generation: generation)))
        XCTAssertEqual(store.state.phase, .loading)
        XCTAssertEqual(store.state.loadRequestID, UUID(0))
    }

    func testUncertainDeleteConsultsAuthoritativeListBeforeSuccess() async throws {
        let food = LibraryTestFixtures.food(id: "food-x", name: "Oats")
        let listCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in
                listCalls.withValue { $0 += 1 }
                // First call is the authoritative check after uncertain DELETE.
                return []
            },
            customFood: { _, _ in food },
            delete: { _, _ in throw CustomFoodServiceError.uncertain("unknown") },
        )
        let detailPresentationID = UUID(0)
        let detailContext = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: detailPresentationID,
        )
        let store = makeStore(client: client)

        try await openAndLoadDetail(
            store,
            food: food,
            detailPresentationID: detailPresentationID,
            loadRequestID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        XCTAssertFalse(store.state.detail?.isDeleting ?? true)
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(2)
        }.finish()

        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(2),
            context: detailContext,
            generation: generation,
            result: .failure(.uncertain("unknown")),
        ))) {
            $0.detail?.deleteRequestID = UUID(3)
            $0.detail?.deletePhase = .deleting
        }
        await store.receive(.detail(.uncertainDeleteResolved(
            requestID: UUID(3),
            context: detailContext,
            generation: generation,
            foods: [],
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false,
                      "Known success must stay busy until the child delegate lands")
        await store.receive(.detail(.delegate(.deleted(id: "food-x", generation: generation)))) {
            $0.detail = nil
        }
        await store.receive(.delegate(.deleted(id: "food-x", generation: generation)))

        XCTAssertEqual(listCalls.value, 1)
        XCTAssertNil(store.state.detail)
    }

    /// A first destructive tap opens the final confirmation only; Cancel keeps
    /// the food and sends no DELETE. The explicit confirm sends exactly one.
    func testDeleteRequiresExplicitConfirmationBeforeAnyRequest() async throws {
        let food = LibraryTestFixtures.food(id: "food-y", name: "Oats")
        let deleteCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in [food] },
            customFood: { _, _ in food },
            delete: { _, _ in deleteCalls.withValue { $0 += 1 } },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(1), loadRequestID: UUID(2),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        XCTAssertEqual(deleteCalls.value, 0)
        XCTAssertEqual(store.state.foods.map(\.id), ["food-y"])
        XCTAssertTrue(store.state.detail?.isConfirmingDelete ?? false)

        await store.send(.detail(.cancelDelete)) {
            $0.detail?.deletePhase = .idle
        }
        XCTAssertEqual(deleteCalls.value, 0)
        XCTAssertEqual(store.state.detail?.food?.id, "food-y")

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }
        XCTAssertEqual(deleteCalls.value, 1)

        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        await store.receive(.detail(.delegate(.deleted(id: "food-y", generation: generation)))) {
            $0.detail = nil
            $0.foods = []
        }
        await store.receive(.delegate(.deleted(id: "food-y", generation: generation)))
        XCTAssertEqual(deleteCalls.value, 1)
    }

    /// A failed DELETE keeps its message; clearing it requires another explicit
    /// confirmation before the single retry is issued.
    func testDeleteFailureClearsThenRequiresReconfirmBeforeRetry() async throws {
        let food = LibraryTestFixtures.food(id: "food-z", name: "Rice")
        let deleteCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in [] },
            customFood: { _, _ in food },
            delete: { _, _ in
                let attempt = deleteCalls.withValue { $0 += 1; return $0 }
                if attempt == 1 {
                    throw CustomFoodServiceError.failed("boom")
                }
            },
        )
        let store = makeStore(client: client)
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(0), loadRequestID: UUID(1),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(0),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(2)
        }
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(2), context: detailContext, generation: generation,
            result: .failure(.failed("boom")),
        ))) {
            $0.detail?.deleteRequestID = nil
            $0.detail?.deletePhase = .failed("boom")
        }
        XCTAssertEqual(deleteCalls.value, 1)
        XCTAssertEqual(store.state.detail?.deleteErrorMessage, "boom")

        await store.send(.detail(.clearDeleteError)) {
            $0.detail?.deletePhase = .idle
        }
        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }
        XCTAssertEqual(deleteCalls.value, 2)
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        await store.receive(.detail(.delegate(.deleted(id: "food-z", generation: generation)))) {
            $0.detail = nil
        }
        await store.receive(.delegate(.deleted(id: "food-z", generation: generation)))
    }

    /// A dismissal attempt during a held DELETE must not destroy the child and
    /// drop its authoritative parent list refresh.
    func testDetailDismissedDuringDeletePreservesFanout() async throws {
        let gate = LibraryDeleteGate()
        let food = LibraryTestFixtures.food(id: "food-g", name: "Beans")
        let client = Library.Client(
            list: { _ in [food] },
            customFood: { _, _ in food },
            delete: { _, _ in
                await gate.markEntered()
                await gate.wait()
            },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(1), loadRequestID: UUID(2),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }
        await gate.entered()
        await store.send(.detailDismissed)
        XCTAssertNotNil(store.state.detail)

        await gate.release()
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        // RAW success: the child is still busy. Its queued delegates cannot be
        // interleaved with another `send` in TestStore, so the dismissal
        // rejection at this exact state is covered by the seeded-state test
        // below; here we only assert the latch before draining the delegates.
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        XCTAssertEqual(store.state.foods.map(\.id), ["food-g"])

        await store.receive(.detail(.delegate(.deleted(id: "food-g", generation: generation)))) {
            $0.detail = nil
            $0.foods = []
        }
        await store.receive(.delegate(.deleted(id: "food-g", generation: generation)))
        XCTAssertTrue(store.state.foods.isEmpty)
        XCTAssertNil(store.state.detail)
    }

    /// Seeded transition for the RAW-success state: TestStore queues
    /// the child/parent delegates as soon as the terminal action is received,
    /// so a second `send` cannot be interleaved there. No transport is involved.
    func testDetailDismissedAfterRawDeleteSuccessIsRejected() async {
        let food = LibraryTestFixtures.food(id: "food-raw", name: "Beans")
        var state = Library.State(
            accountID: accountID, generation: generation,
            logContext: context, today: date, presentationID: presentationID,
        )
        state.foods = [food]
        var detail = CustomFoodShow.State(
            foodID: food.id, accountID: accountID, generation: generation,
            presentationID: UUID(99),
        )
        detail.phase = .loaded(food)
        detail.deletePhase = .deleting
        detail.deleteRequestID = nil // RAW success already consumed the request
        state.detail = detail

        let store = TestStore(initialState: state) { Library() }
        await store.send(.detailDismissed)

        XCTAssertNotNil(store.state.detail, "Dismissal after RAW success must not remove the child")
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        XCTAssertEqual(store.state.foods.map(\.id), ["food-raw"])
    }

    /// Old create contract: a blank required macro still blocks Save; only
    /// after the user enters the four known values does a single POST carry
    /// exactly those amounts. No value is invented on load.
    func testBlankRequiredNutrientsBlockCreateThenEnteredValuesPostOnce() async throws {
        let createCount = LockIsolated(0)
        let capturedRequest = LockIsolated<CustomFoodWriteRequest?>(nil)
        let context = RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )
        let store = TestStore(
            initialState: FoodEditor.State(
                mode: .create,
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
        ) {
            FoodEditor()
        } withDependencies: {
            $0.customFoodEditorClient = FoodEditor.Client(
                definitions: { _ in LibraryTestFixtures.definitions },
                customFood: { _, _ in throw CustomFoodServiceError.notFound("unexpected") },
                create: { _, request in
                    createCount.withValue { $0 += 1 }
                    capturedRequest.withValue { $0 = request }
                    return "food-created"
                },
                update: { _, id, _ in id },
            )
            $0.uuid = .incrementing
        }

        await store.send(.load) {
            $0.loadPhase = .loading
            $0.loadRequestID = UUID(0)
            $0.submitError = nil
        }
        await store.receive(.loadCompleted(
            requestID: UUID(0), context: context,
            result: .success(FoodEditor.LoadPayload(
                definitions: LibraryTestFixtures.definitions, food: nil,
            )),
        )) {
            $0.loadRequestID = nil
            $0.nutrientEditor = NutrientEditorState(definitions: LibraryTestFixtures.definitions)
            $0.isDirty = false
            $0.hasAttemptedSubmit = false
            $0.loadPhase = .loaded
        }
        for code in CustomFoodNutrientCodes.required {
            XCTAssertEqual(store.state.nutrientEditor.amount(for: code), "",
                           "The old blank create form must not invent a nutrient value.")
        }

        await store.send(.nameChanged("Manual QA Food")) {
            $0.isDirty = true
            $0.submitError = nil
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

        for (code, amount) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"),
                               ("CARBS_G", "10"), ("FAT_G", "2")]
        {
            await store.send(.nutrientAmountChanged(code: code, amount: amount)) {
                $0.nutrientEditor.setAmount(amount, for: code)
                $0.isDirty = true
                $0.submitError = nil
            }
        }
        await store.send(.submit) {
            $0.hasAttemptedSubmit = true
            $0.submitError = nil
            $0.isSaving = true
            $0.saveRequestID = UUID(1)
        }
        await store.receive(.saveCompleted(
            requestID: UUID(1), context: context, generation: generation,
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
        let amounts = Dictionary(uniqueKeysWithValues: request.nutrients.map {
            ($0.code, $0.amountPer100g)
        })
        XCTAssertEqual(amounts.count, 4)
        XCTAssertEqual(amounts["ENERGY_KCAL"], Decimal(100))
        XCTAssertEqual(amounts["PROTEIN_G"], Decimal(4))
        XCTAssertEqual(amounts["CARBS_G"], Decimal(10))
        XCTAssertEqual(amounts["FAT_G"], Decimal(2))
    }
}
