@testable import CalCo
import ComposableArchitecture
import Dependencies
import Foundation
import Testing

private actor MealsCreateGate {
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
@Suite(.isolatedDependencies)
final class MealsTests {
    private let generation: UInt64 = 91
    private let accountID = "acct-3"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 26)
    private let presentationID = UUID()

    private var context: MealsCaptureContext {
        MealsCaptureContext(
            id: presentationID, date: date, accountID: accountID,
            generation: generation, origin: .sheet,
        )
    }

    private func request(_ id: UUID) -> MealsRequestContext {
        MealsRequestContext(
            accountID: accountID, generation: generation,
            ownerID: presentationID, requestID: id,
        )
    }

    private var gram: ProductUnit {
        ProductUnit(code: "g", name: "Gram", kind: "mass")
    }

    private var createdMeal: Meal {
        Meal(id: "new-meal", name: "Soup", components: [MealComponent(
            id: "c-1", item: ItemReference(itemType: .product, id: "p-1"),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )])
    }

    private func makeClient(
        createError: (any Error & Sendable)? = nil,
        createCalls: LockIsolated<Int>? = nil,
        createGate: MealsCreateGate? = nil,
    ) -> MealsClient {
        let created = createdMeal
        let gramUnit = gram
        return MealsClient(
            listMeals: { _ in [] },
            getMeal: { _, _ in fatalError("unused") },
            createMeal: { _, context in
                createCalls?.withValue { $0 += 1 }
                if let createGate {
                    await createGate.markEntered()
                    await createGate.wait()
                }
                #expect(context.accountID == self.accountID)
                #expect(context.generation == self.generation)
                #expect(context.ownerID == self.presentationID)
                if let createError {
                    throw createError
                }
                return created
            },
            updateMeal: { _, _, _ in fatalError("unused") },
            deleteMeal: { _, _ in fatalError("unused") },
            mealNutrients: { _, _, _, _ in fatalError("unused") },
            fetchUnits: { _ in [gramUnit] },
            searchProducts: { _, _ in [] },
            fetchProduct: { id, _ in MealProduct(id: id, name: "Base") },
            lastUsedPortion: { _, _, _, _ in nil },
            submitDraft: { _, _ in .success([]) },
            isCurrentSession: { _, _ in true },
        )
    }

    private func makeListClient(
        list: @escaping @Sendable (MealsRequestContext) async throws -> [Meal] = { _ in [] },
        deleteMeal: @escaping @Sendable (String, MealsRequestContext) async throws -> Void = { _, _ in },
        submitDraft: @escaping @MainActor @Sendable (
            [LogSubmissionDraft], MealsRequestContext,
        ) async -> LogSubmissionServiceResult = { _, _ in .success([]) },
    ) -> MealsClient {
        var client = makeClient()
        client.listMeals = list
        client.deleteMeal = deleteMeal
        client.submitDraft = submitDraft
        return client
    }

    private func loadedListState(_ meals: [Meal]) -> MealList.State {
        var state = MealList.State(context: context)
        state.phase = .loaded(meals)
        return state
    }

    @Test func recipeNutritionPrefersTheDeclaredTotalThenSumsIngredients() {
        func component(_ id: String, _ summary: NutritionSummary?) -> MealComponent {
            MealComponent(
                id: id, item: ItemReference(itemType: .product, id: id),
                quantity: NutritionQuantity(amount: "100", unit: "g"), nutritionSummary: summary,
            )
        }
        let oats = component("a", NutritionSummary(proteinG: "10.5", fatG: "2"))
        let milk = component("b", NutritionSummary(proteinG: "3.25"))
        let declared = NutritionSummary(proteinG: "40")

        #expect(Meal(id: "m", name: "M", nutritionSummary: declared, components: [oats]).recipeNutrition == declared)
        #expect(Meal(id: "m", name: "M", components: [oats, milk]).recipeNutrition
            == NutritionSummary(proteinG: "13.75", fatG: "2"))
        #expect(Meal(id: "m", name: "M", components: [oats, component("c", nil)]).recipeNutrition == nil)
    }

    @Test func savedNutritionHidesOnceItsInputsChange() {
        var state = readyState()
        let saved = NutritionSummary(energyKcal: "310", proteinG: "12.5")
        state.savedNutrition = saved
        state.baseline = state.currentSnapshot
        state.name = "Renamed"
        #expect(state.currentNutrition == saved)

        var rescaled = state
        rescaled.totalAmount = "1000"
        #expect(rescaled.currentNutrition == nil)

        state.components[0].amount = "250"
        #expect(state.currentNutrition == nil)
    }

    private func readyState(name: String = "Soup") -> MealForm.State {
        var state = MealForm.State(context: context, mode: .create)
        state.loadState = .ready
        state.units = [gram]
        state.name = name
        state.totalUnit = "g"
        state.components = [MealComponentRow(
            id: 1, productID: "p-1", productName: "Base", query: "Base", unit: "g",
        )]
        return state
    }

    @Test func mealsEditorSaveWritesOnceAndUncertainCreateKeepsForm() async {
        let createCalls = LockIsolated(0)
        let gate = MealsCreateGate()
        let store = TestStore(initialState: readyState()) {
            MealForm()
        } withDependencies: {
            $0.mealsClient = makeClient(createCalls: createCalls, createGate: gate)
            $0.uuid = .incrementing
        }

        await store.send(.save) {
            $0.saveState = .saving
            $0.pendingSaveRequestID = UUID(0)
        }
        await gate.entered()
        await store.send(.save)
        await gate.release()
        let created = createdMeal
        await store.receive { action in
            guard case let .saved(meal, context) = action else { return false }
            return meal == created && context == self.request(UUID(0))
        } assert: {
            $0.pendingSaveRequestID = nil
            $0.baseline = $0.currentSnapshot
        }
        #expect(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .delegate(delegate) = action, case let .saved(
                meal,
                receivedGeneration,
                receivedPresentationID,
            ) = delegate else { return false }
            return meal == created
                && receivedGeneration == self.generation
                && receivedPresentationID == self.presentationID
        } assert: { state in
            state.saveState = .saved
        }
        #expect(!store.state.isWriteInFlight)
        #expect(createCalls.value == 1)

        // An uncertain create must keep the form and never auto-retry.
        let uncertainCalls = LockIsolated(0)
        let uncertainStore = TestStore(initialState: readyState()) {
            MealForm()
        } withDependencies: {
            $0.mealsClient = makeClient(
                createError: MealServiceError.network, createCalls: uncertainCalls,
            )
            $0.uuid = .incrementing
        }
        await uncertainStore.send(.save) {
            $0.saveState = .saving
            $0.pendingSaveRequestID = UUID(0)
        }
        await uncertainStore.receive { action in
            if case .saveUncertain = action {
                return true
            }
            return false
        } assert: {
            $0.saveState = .failed(String(
                localized: "meals.editor.createUncertain",
                defaultValue: """
                CalCo couldn't confirm whether this meal was saved. \
                Refresh the list before trying again.
                """,
            ))
            $0.pendingSaveRequestID = nil
        }
        #expect(uncertainCalls.value == 1)
        #expect(uncertainStore.state.hasUnsavedChanges)
    }

    @Test func mealDetailLogTerminalLatchesUntilDelegate() async throws {
        let requestID = UUID(0)
        var state = MealShow.State(context: context, mealID: createdMeal.id)
        state.loadedMeal = createdMeal
        state.logState = .submitting
        state.activeSubmissionRequestID = requestID
        let draft = try #require(MealLogDraftBuilder.makeDraft(
            meal: createdMeal, date: date, mealSlot: nil, timeZone: context.timeZone,
        ))
        let payload = MealsLoggedPayload(
            requestID: requestID,
            drafts: [draft],
            context: context.loggingContext(),
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
            result: .success([]),
        )
        let store = TestStore(initialState: state) {
            MealShow()
        } withDependencies: {
            $0.mealsClient = makeClient()
            $0.uuid = .constant(requestID)
        }

        await store.send(.logSubmitted(payload)) {
            $0.activeSubmissionRequestID = nil
        }
        #expect(store.state.isLogging)
        #expect(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .logged(receivedPayload) = delegate
            else { return false }
            return receivedPayload == payload
        } assert: { state in
            state.logState = .succeeded(logID: nil)
        }
        #expect(!store.state.isLogging)
        #expect(!store.state.isWriteInFlight)
    }

    @Test func mealListSearchIsTrimmedCaseInsensitiveAndNameOnly() async {
        let nativeMeal = makeMeal(
            id: "a", name: "Native QA Meal", notes: "soup",
            componentProducts: ["oats"], componentAmounts: ["1"],
        )
        let soup = makeMeal(
            id: "b", name: "Soup", notes: "native",
            componentProducts: ["milk"], componentAmounts: ["1"],
        )
        let dinner = makeMeal(
            id: "c", name: "Dinner", notes: nil,
            componentProducts: ["native"], componentAmounts: ["1"],
        )
        let renamedSoup = makeMeal(
            id: "b", name: "Native Soup", notes: nil,
            componentProducts: ["milk"], componentAmounts: ["1"],
        )

        let store = TestStore(initialState: loadedListState([nativeMeal, soup, dinner])) {
            MealList()
        } withDependencies: {
            $0.mealsClient = makeListClient(list: { _ in
                [nativeMeal, renamedSoup, dinner]
            })
            $0.uuid = .incrementing
        }

        await store.send(.searchChanged(" \nNaTiVe  ")) {
            $0.searchText = " \nNaTiVe  "
        }
        #expect(
            store.state.filteredMeals.map(\.id) == ["a"],
            "Search must trim, be case-insensitive, and match names only.",
        )

        await store.send(.searchChanged(" soup ")) {
            $0.searchText = " soup "
        }
        #expect(store.state.filteredMeals.map(\.id) == ["b"], "Notes must not participate in the meal search.")

        await store.send(.searchChanged("nomatch")) {
            $0.searchText = "nomatch"
        }
        #expect(store.state.filteredMeals.isEmpty)
        #expect(
            store.state.meals.map(\.id) == ["a", "b", "c"],
            "A no-match query must retain the loaded meals underneath.",
        )

        await store.send(.searchChanged("   ")) {
            $0.searchText = "   "
        }
        #expect(store.state.filteredMeals.map(\.id) == ["a", "b", "c"])

        await store.send(.searchChanged("soup")) {
            $0.searchText = "soup"
        }
        await store.send(.refresh)
        await store.receive(.load) {
            $0.phase = .refreshing(previous: [nativeMeal, soup, dinner])
            $0.transientError = nil
            $0.pendingLoadID = UUID(0)
        }
        await store.receive(.mealsReceived(
            context: context.requestContext(requestID: UUID(0)),
            meals: [nativeMeal, renamedSoup, dinner],
        )) {
            $0.phase = .loaded([nativeMeal, renamedSoup, dinner])
            $0.pendingLoadID = nil
        }
        #expect(store.state.filteredMeals.map(\.id) == ["b"], "A refreshed list must keep applying the active query.")
        #expect(store.state.searchText == "soup")
    }

    @Test func mealListDeleteLifecycleLocksUntilDeliveryAndRejectsStaleWork() async {
        let context = context
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")
        let listGate = MealsCreateGate()
        let deleteGate = MealsCreateGate()
        let listCalls = LockIsolated(0)
        let deleteCalls = LockIsolated(0)
        let client = makeListClient(
            list: { _ in
                listCalls.withValue { $0 += 1 }
                await listGate.markEntered()
                await listGate.wait()
                return [first, second]
            },
            deleteMeal: { id, request in
                deleteCalls.withValue { $0 += 1 }
                #expect(id == "a")
                #expect(request == context.requestContext(requestID: UUID(1)))
                await deleteGate.markEntered()
                await deleteGate.wait()
            },
        )
        var state = loadedListState([first, second])
        state.searchText = "por"
        // Success must not mutate the list until its delegate is delivered.
        let mailbox = LockIsolated<MealList.Action?>(nil)
        let store = TestStore(initialState: state) {
            DeliveryMailbox(feature: MealList(), mailbox: mailbox) {
                if case .delegate(.deleted) = $0 {
                    true
                } else {
                    false
                }
            }
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        // Confirming is reversible and is not a transport write yet.
        await store.send(.feature(.deleteRequested(mealID: "a"))) {
            $0.deleteError = nil
            $0.pendingDelete = .confirming(mealID: "a")
        }
        #expect(!store.state.isWriteInFlight)
        await store.send(.feature(.cancelDelete)) { $0.pendingDelete = nil }
        #expect(deleteCalls.value == 0)
        #expect(store.state.meals.map(\.id) == ["a", "b"])

        // A GET already in flight is invalidated by the confirmed DELETE.
        await store.send(.feature(.refresh))
        await store.receive(\.feature, .load) {
            $0.phase = .refreshing(previous: [first, second])
            $0.transientError = nil
            $0.pendingLoadID = UUID(0)
        }
        await listGate.entered()
        await store.send(.feature(.deleteRequested(mealID: "a"))) {
            $0.deleteError = nil
            $0.pendingDelete = .confirming(mealID: "a")
        }
        await store.send(.feature(.confirmDelete)) {
            $0.pendingLoadID = nil
            $0.phase = .loaded([first, second])
            $0.pendingDelete = .deleting(mealID: "a", requestID: UUID(1))
        }
        await deleteGate.entered()

        // Every other entry point is blocked while the DELETE is in flight.
        await store.send(.feature(.deleteRequested(mealID: "b")))
        await store.send(.feature(.confirmDelete))
        await store.send(.feature(.onAppear))
        await store.send(.feature(.loadIfNeeded))
        await store.send(.feature(.load))
        await store.send(.feature(.refresh))
        await store.send(.feature(.openMeal(second)))
        await store.send(.feature(.createMeal))
        await store.send(.feature(.editMeal(second)))
        await store.send(.feature(.quickAdd(mealID: "b", portion: nil)))
        #expect(store.state.pendingDelete == .deleting(mealID: "a", requestID: UUID(1)))

        // Completions from another request, account, generation or presentation
        // are ignored.
        let staleContexts = [
            context.requestContext(requestID: UUID(9)),
            MealsRequestContext(
                accountID: "other", generation: generation,
                ownerID: presentationID, requestID: UUID(1),
            ),
            MealsRequestContext(
                accountID: accountID, generation: generation + 1,
                ownerID: presentationID, requestID: UUID(1),
            ),
            MealsRequestContext(
                accountID: accountID, generation: generation,
                ownerID: UUID(9), requestID: UUID(1),
            ),
        ]
        for stale in staleContexts {
            await store.send(.feature(.deleteCompleted(context: stale, outcome: .success)))
            await store.send(.feature(.deleteCompleted(context: stale, outcome: .unauthorized)))
        }
        #expect(store.state.meals.map(\.id) == ["a", "b"])

        // The invalidated GET's late completion cannot replace the list.
        await listGate.release()
        await store.receive(\.feature, .mealsReceived(
            context: context.requestContext(requestID: UUID(0)),
            meals: [first, second],
        ))
        #expect(store.state.meals.map(\.id) == ["a", "b"])
        #expect(listCalls.value == 1)

        // Success still latches until the delegate lands.
        await deleteGate.release()
        await store.receive(\.feature, .deleteCompleted(
            context: context.requestContext(requestID: UUID(1)),
            outcome: .success,
        )) {
            $0.pendingDelete = .delivering(mealID: "a", requestID: UUID(1))
        }
        await store.receive(\.mailbox, .delegate(.deleted(
            mealID: "a",
            generation: generation,
            presentationID: presentationID,
        )))
        #expect(mailbox.value == .delegate(.deleted(
            mealID: "a",
            generation: generation,
            presentationID: presentationID,
        )))
        #expect(store.state.isWriteInFlight)
        await store.send(.feature(.confirmDelete))
        await store.send(.feature(.deleteRequested(mealID: "b")))
        await store.send(.feature(.load))
        await store.send(.feature(.refresh))
        await store.send(.feature(.openMeal(second)))
        await store.send(.feature(.quickAdd(mealID: "b", portion: nil)))
        #expect(store.state.pendingDelete == .delivering(mealID: "a", requestID: UUID(1)))
        #expect(deleteCalls.value == 1)
        #expect(store.state.meals.map(\.id) == ["a", "b"])

        await store.send(.replay) {
            $0.pendingDelete = nil
            $0.phase = .loaded([second])
        }
        #expect(mailbox.value == nil)
        #expect(!store.state.isWriteInFlight)
        #expect(store.state.searchText == "por")
        #expect(store.state.filteredMeals.map(\.id) == [])
        #expect(listCalls.value == 1)
        await store.finish()

        // notFound is authoritative removal, like success.
        let gone = makeMeal(id: "gone", name: "Gone")
        let goneCalls = LockIsolated(0)
        let goneStore = TestStore(initialState: loadedListState([gone])) {
            MealList()
        } withDependencies: {
            $0.mealsClient = self.makeListClient(
                deleteMeal: { _, _ in
                    goneCalls.withValue { $0 += 1 }
                    throw MealServiceError.notFound("gone")
                },
            )
            $0.uuid = .incrementing
        }
        await goneStore.send(.deleteRequested(mealID: "gone")) {
            $0.deleteError = nil
            $0.pendingDelete = .confirming(mealID: "gone")
        }
        await goneStore.send(.confirmDelete) {
            $0.pendingDelete = .deleting(mealID: "gone", requestID: UUID(0))
        }
        await goneStore.receive(.deleteCompleted(
            context: context.requestContext(requestID: UUID(0)),
            outcome: .notFound,
        )) {
            $0.pendingDelete = .delivering(mealID: "gone", requestID: UUID(0))
        }
        await goneStore.receive(.delegate(.deleted(
            mealID: "gone",
            generation: generation,
            presentationID: presentationID,
        ))) {
            $0.pendingDelete = nil
            $0.phase = .loaded([])
        }
        #expect(goneCalls.value == 1)
    }

    @Test func mealListDeleteUnauthorizedOrFailureKeepsRowsAndNeverRetries() async {
        let meal = makeMeal(id: "a", name: "Porridge")
        let requestContext = context.requestContext(requestID: UUID(0))
        let fallback = String(localized: "meals.list.delete.failed")
        let failures: [(MealServiceError, MealList.DeleteOutcome, String?)] = [
            (.unauthorized, .unauthorized, nil),
            (.validation("bad"), .failed("bad"), "bad"),
            (.server("boom"), .failed("boom"), "boom"),
            (.cancelled, .failed(fallback), fallback),
        ]

        for (error, outcome, expectedError) in failures {
            let deleteCalls = LockIsolated(0)
            let listCalls = LockIsolated(0)
            let client = makeListClient(
                list: { _ in
                    listCalls.withValue { $0 += 1 }
                    return [meal]
                },
                deleteMeal: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    throw error
                },
            )
            let store = TestStore(initialState: loadedListState([meal])) {
                MealList()
            } withDependencies: {
                $0.mealsClient = client
                $0.uuid = .incrementing
            }

            await store.send(.deleteRequested(mealID: "a")) {
                $0.pendingDelete = .confirming(mealID: "a")
            }
            await store.send(.confirmDelete) {
                $0.pendingDelete = .deleting(mealID: "a", requestID: UUID(0))
            }
            await store.receive(.deleteCompleted(context: requestContext, outcome: outcome)) {
                $0.pendingDelete = nil
                if let expectedError {
                    $0.deleteError = expectedError
                }
            }
            #expect(store.state.meals.map(\.id) == ["a"])
            #expect(deleteCalls.value == 1)
            #expect(listCalls.value == 0, "A failed DELETE must not auto-refresh.")

            if case .unauthorized = outcome {
                #expect(store.state.deleteError == nil)
                await store.receive(.delegate(.sessionExpired(
                    generation: generation,
                    presentationID: presentationID,
                )))
            } else {
                #expect(store.state.deleteError == expectedError)
                await store.send(.refresh)
                await store.receive(.load) {
                    $0.phase = .refreshing(previous: [meal])
                    $0.transientError = nil
                    $0.pendingLoadID = UUID(1)
                }
                await store.receive(.mealsReceived(
                    context: context.requestContext(requestID: UUID(1)),
                    meals: [meal],
                )) {
                    $0.phase = .loaded([meal])
                    $0.pendingLoadID = nil
                }
                #expect(
                    store.state.deleteError == expectedError,
                    "A successful refresh must not clear the delete error.",
                )
                await store.send(.clearDeleteError) { $0.deleteError = nil }
            }
        }
    }

    @Test func quickAddAndDeleteCannotOverlapEitherDirectionOrDeliveryGap() async throws {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")
        let gate = MealsCreateGate()
        let deleteGate = MealsCreateGate()
        let submitCalls = LockIsolated(0)
        let deleteCalls = LockIsolated(0)
        let client = makeListClient(
            list: { _ in [first] },
            deleteMeal: { _, _ in
                deleteCalls.withValue { $0 += 1 }
                await deleteGate.markEntered()
                await deleteGate.wait()
            },
            submitDraft: { _, _ in
                let call = submitCalls.withValue { $0 += 1; return $0 }
                if call == 1 {
                    await gate.markEntered()
                    await gate.wait()
                }
                return .success([])
            },
        )
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([first, second])
        flowState.path.append(.detail(MealShow.State(context: context, mealID: "other")))
        let pathBefore = flowState.path
        let mailbox = LockIsolated<MealFlow.Action?>(nil)
        let store = TestStore(initialState: flowState) {
            DeliveryMailbox(feature: MealFlow(), mailbox: mailbox) {
                switch $0 {
                case .list(.delegate(.logged)), .list(.delegate(.deleted)): true
                default: false
                }
            }
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.feature(.list(.deleteRequested(mealID: "b")))) {
            $0.list.pendingDelete = .confirming(mealID: "b")
        }
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil))))
        #expect(submitCalls.value == 0)
        await store.send(.feature(.list(.cancelDelete))) {
            $0.list.pendingDelete = nil
        }
        // Positive control: cancellation releases the same live store for logging.
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil)))) {
            $0.list.activeSubmissionRequestID = UUID(0)
            $0.list.quickAddState = .submitting(mealID: "a")
        }
        await gate.entered()
        await store.send(.feature(.list(.deleteRequested(mealID: "b"))))
        #expect(store.state.list.pendingDelete == nil)
        #expect(store.state.isWriteInFlight)

        let draft = try #require(MealLogDraftBuilder.makeDraft(
            meal: first, date: date, mealSlot: nil, timeZone: context.timeZone,
        ))
        let payload = MealsLoggedPayload(
            requestID: UUID(0),
            drafts: [draft],
            context: context.loggingContext(),
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
            result: .success([]),
        )
        await gate.release()
        await store.receive(\.feature.list, .quickAddSubmitted(mealID: "a", payload: payload)) {
            $0.list.activeSubmissionRequestID = nil
            $0.list.quickAddState = .added(mealID: "a")
            $0.list.pendingDeliveryRequestID = UUID(0)
        }
        await store.receive {
            guard case let .mailbox(.list(.delegate(.logged(actual)))) = $0 else { return false }
            return actual == payload
        }
        await store.send(.feature(.list(.deleteRequested(mealID: "b"))))
        #expect(store.state.list.pendingDelete == nil, "A quick-add awaiting its delegate must block a new delete.")
        #expect(store.state.isDismissalLocked)
        await store.send(.replay) {
            $0.list.pendingDeliveryRequestID = nil
            $0.hasPendingMutationDelivery = true
        }
        await store.receive(\.feature.delegate, .logged(payload)) {
            $0.hasPendingMutationDelivery = false
        }
        #expect(!store.state.isWriteInFlight)
        await store.send(.feature(.list(.dismissQuickAddMessage))) {
            $0.list.quickAddState = .idle
        }

        await store.send(.feature(.list(.deleteRequested(mealID: "b")))) {
            $0.list.deleteError = nil
            $0.list.pendingDelete = .confirming(mealID: "b")
        }
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil))))
        #expect(submitCalls.value == 1, "A confirming delete must block quick-add.")
        await store.send(.feature(.list(.confirmDelete))) {
            $0.list.pendingDelete = .deleting(mealID: "b", requestID: UUID(1))
        }
        await deleteGate.entered()
        await store.send(.feature(.list(.confirmDelete)))
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil))))
        #expect(submitCalls.value == 1, "A deleting meal must block quick-add.")

        await deleteGate.release()
        await store.receive(\.feature.list, .deleteCompleted(
            context: context.requestContext(requestID: UUID(1)),
            outcome: .success,
        )) {
            $0.list.pendingDelete = .delivering(mealID: "b", requestID: UUID(1))
        }
        await store.receive {
            guard case let .mailbox(.list(.delegate(.deleted(id, generation, owner)))) = $0 else { return false }
            return id == "b" && generation == self.generation && owner == self.presentationID
        }
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil))))
        #expect(submitCalls.value == 1, "A delivering delete must block quick-add.")
        #expect(store.state.isWriteInFlight)
        #expect(store.state.isDismissalLocked)
        await store.send(.replay) {
            $0.list.pendingDelete = nil
            $0.list.phase = .loaded([first])
        }
        await store.receive(\.feature.delegate, .deleted(
            mealID: "b",
            generation: generation,
            presentationID: presentationID,
        ))
        await store.receive(\.feature.list, .refresh)
        await store.receive(\.feature.list, .load) {
            $0.list.phase = .refreshing(previous: [first])
            $0.list.transientError = nil
            $0.list.pendingLoadID = UUID(2)
        }
        await store.receive(\.feature.list, .mealsReceived(
            context: context.requestContext(requestID: UUID(2)),
            meals: [first],
        )) {
            $0.list.phase = .loaded([first])
            $0.list.pendingLoadID = nil
        }
        #expect(store.state.path == pathBefore, "A list deletion must never pop a pushed detail or editor.")
        #expect(!store.state.isWriteInFlight)
        #expect(deleteCalls.value == 1)
        #expect(mailbox.value == nil)
        await store.finish()
    }

    private func makeMeal(
        id: String = "meal-1",
        name: String = "Porridge",
        notes: String? = "Morning meal",
        total: NutritionQuantity? = NutritionQuantity(amount: "250", unit: "g"),
        componentProducts: [String] = ["oats", "milk"],
        componentAmounts: [String] = ["50", "200"],
    ) -> Meal {
        Meal(
            id: id,
            name: name,
            notes: notes,
            totalQuantity: total,
            nutritionSummary: NutritionSummary(energyKcal: "310", proteinG: "12.5"),
            components: zip(componentProducts, componentAmounts).enumerated().map { index, pair in
                MealComponent(
                    id: "component-\(index + 1)",
                    item: ItemReference(itemType: .product, id: pair.0),
                    quantity: NutritionQuantity(amount: pair.1, unit: "g"),
                )
            },
            updatedAt: "2026-12-27T09:00:00.123456Z",
        )
    }

    @Test func mealShowAmountValidationAndPreviewLifecycle() async {
        var probe = MealShow.State(context: context, mealID: "meal-1")
        probe.portionAmount = "  "
        #expect(probe.amountValidationMessage == String(localized: "meals.error.amountRequired"))
        probe.portionAmount = "abc"
        #expect(probe.amountValidationMessage == String(localized: "meals.error.amountInvalid"))
        probe.portionAmount = "1.1234567"
        #expect(probe.amountValidationMessage == String(localized: "meals.error.amountInvalid"))
        probe.portionAmount = "33.333333"
        #expect(probe.amountValidationMessage == nil)
        probe.portionAmount = "1000000"
        #expect(probe.amountValidationMessage == nil)
        probe.portionAmount = "1000001"
        #expect(probe.amountValidationMessage == String(localized: "amount.error.tooLarge"))
        probe.portionAmount = "100"
        probe.portionUnit = "  "
        #expect(probe.amountValidationMessage == String(localized: "meals.error.unitRequired"))
        probe.portionUnit = "serving"
        #expect(probe.amountValidationMessage == String(localized: "meals.error.portionUnit"))
        probe.portionUnit = " g "
        #expect(probe.amountValidationMessage == nil)

        let response = MealNutritionResponse(
            mealID: createdMeal.id,
            quantity: NutritionQuantity(amount: "150", unit: "g"),
            nutritionSummary: NutritionSummary(energyKcal: "150", proteinG: "1"),
            nutrients: [NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "150", unit: "kcal")],
        )
        var client = makeClient()
        client.debounceNanoseconds = 0
        let expectedNutrientsRequest = context.requestContext(requestID: UUID(0))
        client.mealNutrients = { mealID, amount, unit, requestContext in
            #expect(mealID == "new-meal")
            #expect(amount == "150")
            #expect(unit == "g")
            #expect(requestContext == expectedNutrientsRequest)
            return response
        }
        var state = MealShow.State(context: context, mealID: createdMeal.id)
        state.loadedMeal = createdMeal
        state.loadState = .loaded
        let store = TestStore(initialState: state) { MealShow() } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }
        await store.send(.portionAmountChanged("")) {
            $0.portionWasEdited = true
            $0.portionAmount = ""
            $0.previewToken = 1
            $0.previewState = .unavailable(String(localized: "meals.error.amountRequired"))
        }
        await store.send(.portionAmountChanged("150")) {
            $0.portionAmount = "150"
            $0.previewToken = 2
            $0.activePreviewRequestID = UUID(0)
            $0.previewState = .loading
        }
        let requestContext = context.requestContext(requestID: UUID(0))
        await store.receive { action in
            guard case let .previewTimerFired(received, token, amount, unit) = action else { return false }
            return received == requestContext && token == 2 && amount == "150" && unit == "g"
        }
        await store.receive { action in
            guard case let .previewReceived(received, token, nutrition) = action else { return false }
            return received == requestContext && token == 2 && nutrition == response
        } assert: {
            $0.activePreviewRequestID = nil
            $0.previewState = .loaded(response)
            $0.lastPreview = response
        }
        await store.finish()
    }

    @Test func mealShowLoadFailureMapsUnauthorizedCancelledAndNetwork() async {
        let loadFailedMessage = String(localized: "meals.error.loadFailed")
        let networkMessage = String(localized: "meals.error.network")
        let cases: [(MealServiceError, String)] = [
            (.unauthorized, "unauthorized"),
            (.cancelled, loadFailedMessage),
            (.network, networkMessage),
        ]
        for (error, _) in cases {
            var client = makeClient()
            client.getMeal = { _, _ in throw error }
            let store = TestStore(
                initialState: MealShow.State(context: context, mealID: "meal-1"),
            ) { MealShow() } withDependencies: {
                $0.mealsClient = client
                $0.uuid = .incrementing
            }
            let requestContext = context.requestContext(requestID: UUID(0))
            await store.send(.load) {
                $0.loadToken = 1
                $0.previewToken = 1
                $0.lastUsedToken = 1
                $0.activeLoadRequestID = UUID(0)
            }
            if error == .unauthorized {
                await store.receive { action in
                    guard case let .loadUnauthorized(received, token) = action else { return false }
                    return received == requestContext && token == 1
                } assert: {
                    $0.activeLoadRequestID = nil
                    $0.loadFailurePose = .signedOut
                    $0.loadState = .failed(
                        message: String(localized: "meals.error.sessionExpired"),
                        missingComponents: false,
                    )
                }
                await store.receive { action in
                    guard case let .delegate(delegate) = action,
                          case let .sessionExpired(receivedGeneration, receivedPresentationID) = delegate
                    else { return false }
                    return receivedGeneration == self.generation
                        && receivedPresentationID == self.presentationID
                }
            } else {
                let message = error == .cancelled ? loadFailedMessage : networkMessage
                await store.receive { action in
                    guard case let .loadFailed(received, token, receivedMessage, missing, _) = action
                    else { return false }
                    return received == requestContext && token == 1
                        && receivedMessage == message && !missing
                } assert: {
                    $0.activeLoadRequestID = nil
                    $0.loadFailurePose = error == .cancelled ? nil : .unreachable
                    $0.loadState = .failed(message: message, missingComponents: false)
                }
            }
            await store.finish()
        }
    }

    @Test func mealFormEditLoadFailureMapsUnauthorizedCancelledAndServer() async {
        let cases: [MealServiceError] = [.unauthorized, .cancelled, .server("boom")]
        for error in cases {
            var client = makeClient()
            client.getMeal = { _, _ in throw error }
            let store = TestStore(
                initialState: MealForm.State(context: context, mode: .edit(id: "meal-1")),
            ) { MealForm() } withDependencies: {
                $0.mealsClient = client
                $0.uuid = .incrementing
            }
            let requestContext = context.requestContext(requestID: UUID(0))
            await store.send(.load) {
                $0.didStartLoad = true
                $0.activeLoadRequestID = UUID(0)
                $0.loadToken = 1
            }
            await store.receive { action in
                guard case let .unitsReceived(received, token, units, fallback) = action
                else { return false }
                return received == requestContext && token == 1 && units == [self.gram] && !fallback
            } assert: { $0.units = [self.gram] }
            switch error {
            case .unauthorized:
                await store.receive { action in
                    guard case let .loadUnauthorized(received, token) = action else { return false }
                    return received == requestContext && token == 1
                } assert: {
                    $0.activeLoadRequestID = nil
                    $0.loadFailurePose = .signedOut
                    $0.loadState = .failed(String(localized: "meals.error.sessionExpired"))
                }
                await store.receive { action in
                    guard case let .delegate(delegate) = action,
                          case let .sessionExpired(receivedGeneration, receivedPresentationID) = delegate
                    else { return false }
                    return receivedGeneration == self.generation
                        && receivedPresentationID == self.presentationID
                }
            case .cancelled:
                await store.receive { action in
                    guard case let .loadCancelled(received, token) = action else { return false }
                    return received == requestContext && token == 1
                } assert: {
                    $0.activeLoadRequestID = nil
                    $0.didStartLoad = false
                }
                #expect(!store.state.isReady)
            default:
                await store.receive { action in
                    guard case let .loadFailed(received, token, message, _) = action else { return false }
                    return received == requestContext && token == 1 && message == "boom"
                } assert: {
                    $0.activeLoadRequestID = nil
                    $0.loadFailurePose = .serverError
                    $0.loadState = .failed("boom")
                }
                #expect(!store.state.isReady)
            }
            await store.finish()
        }
    }

    @Test func mealFlowInitialDetailBusyPredicatesClosePushAndCancel() async throws {
        let portion = NutritionQuantity(amount: "150", unit: "g")
        let root = MealFlow.State(context: context)
        #expect(root.isAtRoot)
        #expect(!root.isWriteInFlight)
        let withInitial = MealFlow.State(
            context: context, initialMealID: "meal-9", initialPortion: portion,
        )
        #expect(!withInitial.isAtRoot)
        #expect(withInitial.path.count == 1)
        guard let detail = try withInitial.path[id: #require(withInitial.path.ids.first), case: \.detail] else {
            Issue.record("initialMealID must push a detail")
            return
        }
        #expect(detail.mealID == "meal-9")
        #expect(detail.preferredPortion == portion)

        var loggingDetail = MealShow.State(context: context, mealID: "meal-1")
        loggingDetail.logState = .submitting
        var withLogging = MealFlow.State(context: context)
        withLogging.path.append(.detail(loggingDetail))
        #expect(withLogging.isWriteInFlight)

        var deletingDetail = MealShow.State(context: context, mealID: "meal-1")
        deletingDetail.deleteState = .deleting
        #expect(deletingDetail.isDeleting)
        var withDeleting = MealFlow.State(context: context)
        withDeleting.path.append(.detail(deletingDetail))
        #expect(withDeleting.isWriteInFlight)

        var savingEditor = MealForm.State(context: context, mode: .create)
        #expect(!savingEditor.isReady)
        savingEditor.saveState = .saving
        var withSaving = MealFlow.State(context: context)
        withSaving.path.append(.editor(savingEditor))
        #expect(withSaving.isWriteInFlight)

        var pending = MealFlow.State(context: context)
        pending.hasPendingMutationDelivery = true
        #expect(pending.isWriteInFlight)
        #expect(pending.isDismissalLocked)

        // Close still delegates with the captured generation/presentation.
        var flowState = MealFlow.State(context: context)
        flowState.hasDirtyEditor = true
        let meal = makeMeal(id: "a", name: "Porridge")
        flowState.list.phase = .loaded([meal])
        let store = TestStore(initialState: flowState) { MealFlow() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        await store.send(.close)
        await store.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .close(receivedGeneration, receivedPresentationID) = delegate
            else { return false }
            return receivedGeneration == self.generation
                && receivedPresentationID == self.presentationID
        }
        // Stale openEditor (wrong generation) must not push.
        await store.send(.list(.delegate(.openEditor(
            id: "a", name: meal.name, context: context.loggingContext(),
            generation: generation + 1, presentationID: presentationID,
        ))))
        #expect(store.state.path.isEmpty)

        // Create pushes a create-mode editor; cancelling it pops and clears dirty.
        await store.send(.list(.delegate(.openEditor(
            id: "", name: "", context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        )))) {
            $0.path[id: 4] = .editor(MealForm.State(context: self.context, mode: .create))
        }
        #expect(store.state.path.count == 1, "createMeal must push an editor")
        let editorID = try #require(store.state.path.ids.last)
        guard let editor = store.state.path[id: editorID, case: \.editor] else {
            Issue.record("expected editor"); return
        }
        #expect(editor.mode == .create)
        await store.send(.path(.element(
            id: editorID,
            action: .editor(.delegate(.cancelled(
                generation: generation, presentationID: presentationID,
            ))),
        ))) {
            $0.path.removeLast()
            $0.hasDirtyEditor = false
        }
        #expect(store.state.isAtRoot)

        // Edit pushes an edit-mode editor for that meal.
        await store.send(.list(.delegate(.openEditor(
            id: "a", name: "Porridge", context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        )))) {
            $0.path[id: 5] = .editor(MealForm.State(context: self.context, mode: .edit(id: "a")))
        }
        #expect(store.state.path.count == 1, "editMeal must push an editor")
        let editID = try #require(store.state.path.ids.last)
        guard let editEditor = store.state.path[id: editID, case: \.editor] else {
            Issue.record("expected edit editor"); return
        }
        #expect(editEditor.mode == .edit(id: "a"))
        await store.finish()
    }

    @Test func mealListRefreshingPredicateAndLoadFailedTransitions() async {
        #expect(!MealsListPhase.idle.isRefreshing)
        #expect(!MealsListPhase.loading.isRefreshing)
        #expect(!MealsListPhase.loaded([]).isRefreshing)
        #expect(!MealsListPhase.failed("x").isRefreshing)
        let meal = makeMeal(id: "a", name: "Porridge")
        #expect(MealsListPhase.refreshing(previous: [meal]).isRefreshing)

        var refreshing = loadedListState([meal])
        refreshing.phase = .refreshing(previous: [meal])
        refreshing.pendingLoadID = UUID(0)
        let store = TestStore(initialState: refreshing) { MealList() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        await store.send(.loadFailed(
            context: request(UUID(0)), message: "offline",
        )) {
            $0.pendingLoadID = nil
            $0.phase = .loaded([meal])
            $0.transientError = "offline"
        }
        #expect(!store.state.phase.isRefreshing)
        // A stale loadFailed (different request) must be ignored.
        await store.send(.loadFailed(context: request(UUID(9)), message: "stale"))
        #expect(store.state.transientError == "offline")
        #expect(store.state.phase == .loaded([meal]))

        var emptyState = MealList.State(context: context)
        emptyState.pendingLoadID = UUID(0)
        let emptyStore = TestStore(initialState: emptyState) { MealList() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        await emptyStore.send(.loadFailed(
            context: request(UUID(0)), message: "offline",
        )) {
            $0.pendingLoadID = nil
            $0.phase = .failed("offline")
        }
        #expect(emptyStore.state.phase == .failed("offline"))

        // The typed error at the effect boundary is retained with the message,
        // so Ringo can show the matching face instead of a generic error.
        let typedCases: [(MealServiceError, RingoFailurePose)] = [
            (.network, .unreachable),
            (.forbidden("no"), .forbidden),
            (.notFound("gone"), .notFound),
            (.rateLimited(retryAfterSeconds: nil), .rateLimited),
            (.server("boom"), .serverError),
        ]
        for (error, expectedPose) in typedCases {
            let typedStore = TestStore(initialState: MealList.State(context: context)) {
                MealList()
            } withDependencies: {
                $0.mealsClient = makeListClient(list: { _ in throw error })
                $0.uuid = .incrementing
            }
            await typedStore.send(.load) {
                $0.phase = .loading
                $0.pendingLoadID = UUID(0)
            }
            await typedStore.receive { action in
                guard case let .loadFailed(_, _, pose) = action else { return false }
                return pose == expectedPose
            } assert: {
                $0.pendingLoadID = nil
                $0.phase = .failed(mealServiceMessage(error), pose: expectedPose)
            }
            #expect(typedStore.state.phase.failurePose == expectedPose)
            await typedStore.finish()
        }

        // editMeal must delegate openEditor with the meal's id/name and captured context.
        let editStore = TestStore(initialState: loadedListState([meal])) { MealList() }
            withDependencies: {
                $0.mealsClient = makeListClient()
                $0.uuid = .incrementing
            }
        await editStore.send(.editMeal(meal))
        await editStore.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .openEditor(id, name, receivedContext, receivedGeneration, receivedPresentationID) = delegate
            else { return false }
            return id == "a" && name == "Porridge"
                && receivedContext == self.context.loggingContext()
                && receivedGeneration == self.generation
                && receivedPresentationID == self.presentationID
        }
    }

    @Test func mealListLoadedEmptyReloadRefreshesSilentlyAndCancelledLoadsResolve() async {
        // Loaded-empty re-load refreshes behind the empty state, never
        // entering the full-screen loading phase.
        let reloadStore = TestStore(
            initialState: loadedListState([]),
        ) { MealList() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        await reloadStore.send(.load) {
            $0.phase = .refreshing(previous: [])
            $0.pendingLoadID = UUID(0)
            $0.transientError = nil
        }
        await reloadStore.receive { action in
            guard case let .mealsReceived(request, meals) = action else { return false }
            return request == self.request(UUID(0)) && meals.isEmpty
        } assert: {
            $0.pendingLoadID = nil
            $0.phase = .loaded([])
        }

        let meal = makeMeal(id: "a", name: "Porridge")

        // Cancelled refresh lands back on its previous content.
        var refreshing = loadedListState([meal])
        refreshing.phase = .refreshing(previous: [meal])
        refreshing.pendingLoadID = UUID(0)
        let cancelStore = TestStore(initialState: refreshing) { MealList() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        await cancelStore.send(.loadCancelled(context: request(UUID(0)))) {
            $0.pendingLoadID = nil
            $0.phase = .loaded([meal])
        }

        // Cancelled cold load returns to idle (retryable), not stuck loading.
        var cold = MealList.State(context: context)
        cold.phase = .loading
        cold.pendingLoadID = UUID(0)
        let coldStore = TestStore(initialState: cold) { MealList() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        await coldStore.send(.loadCancelled(context: request(UUID(0)))) {
            $0.pendingLoadID = nil
            $0.phase = .idle
        }

        // A success dropped as stale still resolves the pending load.
        var staleClient = makeListClient()
        staleClient.isCurrentSession = { _, _ in false }
        let staleStore = TestStore(
            initialState: MealList.State(context: context),
        ) { MealList() } withDependencies: {
            $0.mealsClient = staleClient
            $0.uuid = .incrementing
        }
        await staleStore.send(.load) {
            $0.phase = .loading
            $0.pendingLoadID = UUID(0)
            $0.transientError = nil
        }
        await staleStore.receive { action in
            guard case let .loadCancelled(request) = action else { return false }
            return request == self.request(UUID(0))
        } assert: {
            $0.pendingLoadID = nil
            $0.phase = .idle
        }
    }

    @Test func mealFormRejectsAmountsOverSixFractionDigits() {
        var state = readyState()
        state.components[0].amount = "1.1234567"
        #expect(state.validationErrors.contains(.quantityInvalid))
        #expect(state.makeRequest() == nil)

        state.components[0].amount = "33.333333"
        #expect(!state.validationErrors.contains(.quantityInvalid))
        #expect(state.makeRequest() != nil)
        #expect(state.makeRequest()?.components.first?.quantity.amount == "33.333333")

        state.components[0].amount = "1.5"
        #expect(!state.validationErrors.contains(.quantityInvalid))
        #expect(state.makeRequest() != nil)

        state.totalAmount = "1.1234567"
        state.totalUnit = "g"
        #expect(state.validationErrors.contains(.totalQuantityInvalid))
        #expect(state.totalQuantityHelperText != nil)
        #expect(state.makeRequest() == nil)

        state.totalAmount = "1.50"
        #expect(!state.validationErrors.contains(.totalQuantityInvalid))
        #expect(state.makeRequest() != nil)

        state.totalAmount = "250.123456"
        #expect(!state.validationErrors.contains(.totalQuantityInvalid))
        #expect(state.makeRequest()?.totalQuantity?.amount == "250.123456")
    }

    @Test func mealFormSendsDecimalCommasAsPoints() {
        var state = readyState()
        state.components[0].amount = "12,5"
        state.totalAmount = "250,25"
        let request = state.makeRequest()
        #expect(request?.components.first?.quantity.amount == "12.5")
        #expect(request?.totalQuantity?.amount == "250.25")
    }

    @Test func mealFormRejectsAmountsAboveTheLimit() {
        var state = readyState()
        state.components[0].amount = "1000000"
        state.totalAmount = "1000000"
        #expect(state.makeRequest() != nil)

        state.components[0].amount = "1000001"
        #expect(state.validationErrors == [.quantityTooLarge])
        #expect(state.makeRequest() == nil)

        state.components[0].amount = "100"
        state.totalAmount = "1000001"
        #expect(state.validationErrors == [.totalQuantityTooLarge])
        #expect(state.makeRequest() == nil)
    }

    @Test func aMealWithAnAmountTooSmallToShowCanStillBeRenamed() {
        var state = readyState()
        state.components[0].amount = "0"
        state.totalAmount = "0"
        #expect(state.validationErrors == [.quantityInvalid, .totalQuantityInvalid])

        state.baseline = state.currentSnapshot
        state.name = "Renamed"
        #expect(state.validationErrors.isEmpty)
        #expect(state.totalQuantityHelperText == nil)
        let request = state.makeRequest()
        #expect(request?.components.first?.quantity.amount == "0")
        #expect(request?.totalQuantity?.amount == "0")
    }

    @Test func aMealSavedAboveTheLimitKeepsItsAmountsUntilTheyChange() {
        var state = readyState()
        state.components[0].amount = "2000000"
        state.totalAmount = "2000000"
        state.baseline = state.currentSnapshot
        state.name = "Renamed"
        #expect(state.validationErrors.isEmpty)
        #expect(state.makeRequest() != nil)

        state.components[0].amount = "2000001"
        state.totalAmount = "2000001"
        #expect(state.validationErrors == [.quantityTooLarge, .totalQuantityTooLarge])
        #expect(state.makeRequest() == nil)
    }

    @Test func mealCaloriesSurviveHugeAndNonFiniteValues() {
        func kcal(_ amount: String) -> String? {
            MealNutrientDisplay.kcal(NutritionSummary(energyKcal: amount))
        }
        #expect(kcal("1234.6") == "1235 kcal")
        #expect(kcal("52000000000000000000") == "52000000000000000000 kcal")
        #expect(kcal("5.2e22") == "52000000000000000000000 kcal")
        #expect(kcal("nan") == nil)
        #expect(kcal("inf") == nil)
    }

    @Test func aMealChangedElsewhereKeepsTheDraftUntilReloaded() async {
        var client = makeClient()
        let meal = makeMeal(componentProducts: ["oats"], componentAmounts: ["100"])
        client.getMeal = { _, _ in meal }
        let sent = LockIsolated<[String?]>([])
        client.updateMeal = { _, request, _ in
            sent.withValue { $0.append(request.expectedUpdatedAt) }
            throw MealServiceError.conflict("changed")
        }
        let store = TestStore(
            initialState: MealForm.State(context: context, mode: .edit(id: "meal-1")),
        ) { MealForm() } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off

        await store.send(.load)
        await store.skipReceivedActions()
        await store.send(.nameChanged("Mine"))
        await store.send(.save)
        await store.skipReceivedActions()
        #expect(store.state.saveState == .changedElsewhere)
        #expect(store.state.name == "Mine")
        #expect(sent.value == [meal.updatedAt])

        await store.send(.reload)
        await store.skipReceivedActions()
        #expect(store.state.saveState == .idle)
        #expect(store.state.name == meal.name)
    }

    @Test func mealFormEditLoadPreservesPreciseAmountsOnUntouchedSave() async throws {
        let preciseMeal = makeMeal(
            total: NutritionQuantity(amount: "250.123456", unit: "g"),
            componentProducts: ["oats"],
            componentAmounts: ["33.333333"],
        )
        var client = makeClient()
        client.getMeal = { _, _ in preciseMeal }
        let updates = LockIsolated<[MealWriteRequest]>([])
        client.updateMeal = { _, request, _ in
            updates.withValue { $0.append(request) }
            return preciseMeal
        }
        let store = TestStore(
            initialState: MealForm.State(context: context, mode: .edit(id: "meal-1")),
        ) { MealForm() } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }
        let requestContext = context.requestContext(requestID: UUID(0))
        await store.send(.load) {
            $0.didStartLoad = true
            $0.activeLoadRequestID = UUID(0)
            $0.loadToken = 1
        }
        await store.receive { action in
            guard case let .unitsReceived(received, token, units, fallback) = action
            else { return false }
            return received == requestContext && token == 1 && units == [self.gram] && !fallback
        } assert: { $0.units = [self.gram] }
        await store.receive { action in
            guard case let .mealReceived(received, token, meal, units, fallback) = action
            else { return false }
            return received == requestContext && token == 1 && meal == preciseMeal
                && units == [self.gram] && !fallback
        } assert: {
            $0.activeLoadRequestID = nil
            $0.units = [self.gram]
            $0.name = preciseMeal.name
            $0.notes = preciseMeal.notes ?? ""
            $0.savedNutrition = preciseMeal.recipeNutrition
            $0.updatedAt = preciseMeal.updatedAt
            $0.totalAmount = "250.123456"
            $0.totalUnit = "g"
            $0.nextRowID = 2
            $0.components = [MealComponentRow(
                id: 1, productID: "oats", query: "", amount: "33.333333", unit: "g",
                isMissing: false, isResolvingName: true,
            )]
            $0.resolutionTokens = [1: 1]
            $0.baseline = $0.currentSnapshot
            $0.loadState = .ready
        }
        await store.receive { action in
            guard case let .nameResolved(received, rowID, productID, token, name) = action
            else { return false }
            return received == context.requestContext(requestID: UUID(1))
                && rowID == 1 && productID == "oats" && token == 1 && name == "Base"
        } assert: {
            $0.components[0].productName = "Base"
            $0.components[0].query = "Base"
            $0.components[0].isMissing = false
            $0.components[0].isResolvingName = false
        }
        #expect(store.state.totalAmount == "250.123456")
        #expect(store.state.components.first?.amount == "33.333333")
        #expect(!store.state.hasUnsavedChanges)

        await store.send(.save) {
            $0.saveState = .saving
            $0.pendingSaveRequestID = UUID(2)
        }
        await store.receive { action in
            guard case let .saved(meal, received) = action else { return false }
            return meal == preciseMeal
                && received == context.requestContext(requestID: UUID(2))
        } assert: {
            $0.pendingSaveRequestID = nil
            $0.baseline = $0.currentSnapshot
        }
        await store.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .saved(meal, receivedGeneration, receivedPresentationID) = delegate
            else { return false }
            return meal == preciseMeal && receivedGeneration == self.generation
                && receivedPresentationID == self.presentationID
        } assert: { state in
            state.saveState = .saved
        }
        let request = try #require(updates.value.first)
        #expect(request.totalQuantity?.amount == "250.123456")
        #expect(request.components.map(\.quantity.amount) == ["33.333333"])
        await store.finish()
    }

    @Test func mealShowPreferredPortionPreservesPreciseAmount() async {
        let preciseMeal = Meal(
            id: "meal-1", name: "Lunch",
            totalQuantity: NutritionQuantity(amount: "250.123456", unit: "g"),
            components: [MealComponent(
                id: "component-1",
                item: ItemReference(itemType: .product, id: "p-1"),
                quantity: NutritionQuantity(amount: "33.333333", unit: "g"),
                missing: true,
            )],
        )
        var state = MealShow.State(
            context: context, mealID: "meal-1",
            initialPortion: NutritionQuantity(amount: "28.349523", unit: "g"),
        )
        state.loadToken = 1
        state.activeLoadRequestID = UUID(0)
        let store = TestStore(initialState: state) { MealShow() } withDependencies: {
            $0.mealsClient = makeClient()
            $0.uuid = .incrementing
        }
        await store.send(.mealReceived(
            context: context.requestContext(requestID: UUID(0)),
            token: 1,
            meal: preciseMeal,
            units: [gram],
            unitsFallback: false,
        )) {
            $0.activeLoadRequestID = nil
            $0.units = [self.gram]
            $0.unitFallbackNotice = nil
            $0.loadedMeal = preciseMeal
            $0.missingComponentIDs = ["p-1"]
            $0.componentNames["p-1"] = String(localized: "meals.editor.missingFood")
            $0.portionAmount = "28.349523"
            $0.portionUnit = "g"
            $0.loadState = .loaded
            $0.previewToken = 1
            $0.previewState = .unavailable(String(localized: "meals.error.missingComponents"))
        }
        #expect(store.state.portionAmount == "28.349523")
        #expect(store.state.amountValidationMessage == nil)
        await store.finish()
    }

    @Test func mealQuantityRulesAndDefaultPortion() {
        #expect(MealQuantityRules.isValidSixDecimalAmount("1.5"))
        #expect(MealQuantityRules.isValidSixDecimalAmount("1.50"))
        #expect(MealQuantityRules.isValidSixDecimalAmount("100"))
        #expect(MealQuantityRules.isValidSixDecimalAmount("33.333333"))
        #expect(MealQuantityRules.isValidSixDecimalAmount("0.001"))
        #expect(!MealQuantityRules.isValidSixDecimalAmount("1.1234567"))
        #expect(!MealQuantityRules.isValidSixDecimalAmount("abc"))
        #expect(MealQuantityRules.normalizedPositiveDecimal(" 2.50 ") == "2.50")
        #expect(MealQuantityRules.normalizedPositiveDecimal(".5") == "0.5")
        #expect(MealQuantityRules.normalizedPositiveDecimal("0") == nil)
        #expect(MealQuantityRules.normalizedPositiveDecimal("-1") == nil)
        #expect(MealQuantityRules.normalizedPositiveDecimal("12,5") == "12.5")
        #expect(MealQuantityRules.normalizedPositiveDecimal(",5") == "0.5")
        #expect(MealQuantityRules.normalizedPositiveDecimal("1,2,3") == nil)
        #expect(MealQuantityRules.normalizedPositiveDecimal("1.2,3") == nil)
        #expect(MealQuantityRules.normalizedPositiveDecimal("1e3") == nil)
        #expect(MealQuantityRules.normalizedPositiveDecimal("abc") == nil)

        let massMeal = makeMeal(total: NutritionQuantity(amount: "250", unit: "kg"))
        #expect(massMeal.defaultPortion == NutritionQuantity(amount: "250", unit: "kg"))
        let nonMassMeal = makeMeal(total: NutritionQuantity(amount: "2", unit: "serving"))
        #expect(nonMassMeal.defaultPortion == NutritionQuantity(amount: "100", unit: "g"))

        let draft = MealLogDraftBuilder.makeDraft(
            meal: massMeal,
            date: date,
            mealSlot: .snack,
            amount: "1.5",
            unit: "kg",
            notes: "  ",
            timeZone: "UTC",
        )
        #expect(draft?.item == .meal(id: "meal-1"))
        #expect(draft?.amount == "1.5")
        #expect(draft?.unit == "kg")
        #expect(draft?.notes == nil)
        #expect(MealLogDraftBuilder.makeDraft(
            meal: massMeal,
            date: date,
            mealSlot: nil,
            amount: "1",
            unit: "serving",
            timeZone: "UTC",
        ) == nil)
    }

    @Test func mealFlowStaleDirtyChangedAfterEditorPopDoesNotRelockDismissal() async throws {
        let meal = makeMeal(id: "a", name: "Porridge")
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([meal])
        let store = TestStore(initialState: flowState) {
            MealFlow()
        } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off

        await store.send(.list(.delegate(.openEditor(
            id: "a", name: meal.name, context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        ))))
        let editorID = try #require(store.state.path.ids.first)
        #expect(store.state.path.count == 1)

        await store.send(.path(.element(
            id: editorID,
            action: .editor(.delegate(.dirtyChanged(true))),
        )))
        #expect(store.state.hasDirtyEditor)
        #expect(store.state.isDismissalLocked)

        await store.send(.path(.element(
            id: editorID,
            action: .editor(.delegate(.cancelled(
                generation: generation, presentationID: presentationID,
            ))),
        )))
        #expect(store.state.path.count == 0)
        #expect(!store.state.hasDirtyEditor)
        #expect(!store.state.isDismissalLocked)

        // The popped editor's onDisappear recompute arrives late; it must
        // not resurrect the dirty flag and trap the sheet. (Reporting the
        // missing-element issue is expected here, as in TCA's own tests.)
        await withKnownIssue {
            await store.send(.path(.element(
                id: editorID,
                action: .editor(.delegate(.dirtyChanged(true))),
            )))
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("received an action for a missing element") }
        }
        #expect(!store.state.hasDirtyEditor)
        #expect(!store.state.isDismissalLocked)
        await store.finish()
    }

    @Test func selectingSecondMealLeavesOnePathElement() async throws {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([first, second])
        let store = TestStore(initialState: flowState) { MealFlow() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off

        await store.send(.list(.delegate(.openDetail(
            mealID: "a", context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        ))))
        #expect(store.state.path.count == 1)
        let firstID = try #require(store.state.path.ids.first)

        await store.send(.list(.delegate(.openDetail(
            mealID: "b", context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        ))))
        #expect(store.state.path.count == 1)
        let secondID = try #require(store.state.path.ids.first)
        #expect(secondID != firstID)
        guard let detail = store.state.path[id: secondID, case: \.detail] else {
            Issue.record("expected detail for second meal")
            return
        }
        #expect(detail.mealID == "b")

        // Reselecting the open meal is ignored and keeps the same element.
        await store.send(.list(.delegate(.openDetail(
            mealID: "b", context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        ))))
        #expect(store.state.path.count == 1)
        #expect(store.state.path.ids.first == secondID)
        await store.finish()
    }

    @Test func mealEditSaveReplacesDetailBeneathWithNewElement() async throws {
        let meal = makeMeal(id: "a", name: "Porridge")
        let saved = makeMeal(id: "a", name: "Porridge Edited")
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([meal])
        flowState.path.append(.detail(MealShow.State(context: context, mealID: "a")))
        flowState.path.append(.editor(MealForm.State(context: context, mode: .edit(id: "a"))))
        let detailIDBefore = try #require(flowState.path.ids.first)
        let editorIDBefore = try #require(flowState.path.ids.last)
        let store = TestStore(initialState: flowState) { MealFlow() } withDependencies: {
            $0.mealsClient = makeListClient(list: { _ in [saved] })
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off

        await store.send(.path(.element(
            id: editorIDBefore,
            action: .editor(.delegate(.saved(
                saved, generation: generation, presentationID: presentationID,
            ))),
        )))
        #expect(store.state.path.count == 1)
        let newID = try #require(store.state.path.ids.first)
        #expect(newID != detailIDBefore)
        #expect(newID != editorIDBefore)
        guard let detail = store.state.path[id: newID, case: \.detail] else {
            Issue.record("expected a replacement detail after edit save")
            return
        }
        #expect(detail.mealID == "a")
        #expect(!store.state.hasDirtyEditor)
        await store.finish()
    }

    @Test func deletingDetailBlocksReplacement() async throws {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")
        var deleting = MealShow.State(context: context, mealID: "a")
        deleting.deleteState = .deleting
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([first, second])
        flowState.path.append(.detail(deleting))
        let detailID = try #require(flowState.path.ids.first)
        let store = TestStore(initialState: flowState) { MealFlow() } withDependencies: {
            $0.mealsClient = makeListClient()
            $0.uuid = .incrementing
        }

        await store.send(.list(.delegate(.openDetail(
            mealID: "b", context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        ))))
        #expect(store.state.path.count == 1)
        #expect(store.state.path.ids.first == detailID)
        guard let detail = store.state.path[id: detailID, case: \.detail] else {
            Issue.record("expected the deleting detail to remain")
            return
        }
        #expect(detail.mealID == "a")

        await store.send(.list(.delegate(.openEditor(
            id: "b", name: second.name, context: context.loggingContext(),
            generation: generation, presentationID: presentationID,
        ))))
        #expect(store.state.path.count == 1)
        #expect(store.state.path.ids.first == detailID)
        await store.finish()
    }
}
