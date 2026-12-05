@testable import CalCo
import ComposableArchitecture
import Dependencies
import SwiftUI
import XCTest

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

private actor PreviewNutritionGate {
    private var continuations: [CheckedContinuation<MealNutritionResponse, Error>] = []
    private var calls = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func nutrients() async throws -> MealNutritionResponse {
        calls += 1
        let ready = waiters.filter { calls >= $0.0 }
        waiters.removeAll { calls >= $0.0 }
        for waiter in ready {
            waiter.1.resume()
        }
        return try await withCheckedThrowingContinuation { continuations.append($0) }
    }

    func waitForCalls(_ count: Int) async {
        guard calls < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func resolve(_ response: MealNutritionResponse) {
        guard !continuations.isEmpty else {
            XCTFail("No parked meal-nutrients call")
            return
        }
        continuations.removeFirst().resume(returning: response)
    }
}

@MainActor
final class MealsTests: XCTestCase {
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
        mealNutrients: @escaping @Sendable (
            String, String, String, MealsRequestContext,
        ) async throws -> MealNutritionResponse = { _, _, _, _ in
            fatalError("unused")
        },
        debounceNanoseconds: UInt64 = 300_000_000,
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
                XCTAssertEqual(context.accountID, self.accountID)
                XCTAssertEqual(context.generation, self.generation)
                XCTAssertEqual(context.ownerID, self.presentationID)
                if let createError {
                    throw createError
                }
                return created
            },
            updateMeal: { _, _, _ in fatalError("unused") },
            deleteMeal: { _, _ in fatalError("unused") },
            mealNutrients: mealNutrients,
            fetchUnits: { _ in [gramUnit] },
            searchProducts: { _, _ in [] },
            fetchProduct: { id, _ in MealProduct(id: id, name: "Base") },
            lastUsedPortion: { _, _, _, _ in nil },
            submitDraft: { _, _ in .success([]) },
            isCurrentSession: { _, _ in true },
            debounceNanoseconds: debounceNanoseconds,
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

    func testMealsEditorSaveWritesOnceWithCapturedContext() async {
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
        XCTAssertTrue(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .delegate(delegate) = action else { return false }
            guard case let .saved(meal, receivedGeneration, receivedPresentationID) = delegate else { return false }
            return meal == created
                && receivedGeneration == self.generation
                && receivedPresentationID == self.presentationID
        } assert: { state in
            state.saveState = .saved
        }
        XCTAssertFalse(store.state.isWriteInFlight)
        XCTAssertEqual(createCalls.value, 1)
    }

    func testMealsUncertainCreateKeepsFormAndDoesNotRetry() async {
        let createCalls = LockIsolated(0)
        let store = TestStore(initialState: readyState()) {
            MealForm()
        } withDependencies: {
            $0.mealsClient = makeClient(
                createError: MealServiceError.network, createCalls: createCalls,
            )
            $0.uuid = .incrementing
        }

        await store.send(.save) {
            $0.saveState = .saving
            $0.pendingSaveRequestID = UUID(0)
        }
        await store.receive { action in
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
        XCTAssertEqual(createCalls.value, 1)
        XCTAssertTrue(store.state.hasUnsavedChanges)
    }

    func testMealDetailLogTerminalLatchesUntilDelegate() async throws {
        let requestID = UUID(0)
        var state = MealShow.State(context: context, mealID: createdMeal.id)
        state.loadedMeal = createdMeal
        state.logState = .submitting
        state.activeSubmissionRequestID = requestID
        let draft = try XCTUnwrap(
            MealLogDraftBuilder.makeDraft(
                meal: createdMeal, date: date, mealSlot: nil, timeZone: context.timeZone,
            ),
        )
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
        XCTAssertTrue(store.state.isLogging)
        XCTAssertTrue(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .logged(receivedPayload) = delegate
            else { return false }
            return receivedPayload == payload
        } assert: { state in
            state.logState = .succeeded(logID: nil)
        }
        XCTAssertFalse(store.state.isLogging)
        XCTAssertFalse(store.state.isWriteInFlight)
    }

    private func previewResponse(energy: String) -> MealNutritionResponse {
        MealNutritionResponse(
            mealID: createdMeal.id,
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutritionSummary: NutritionSummary(
                energyKcal: energy, proteinG: "1", carbsG: "20", fatG: "0.5",
            ),
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: energy, unit: "kcal"),
                NutrientAmountValue(code: NutrientCodes.proteinG, amount: "1", unit: "g"),
                NutrientAmountValue(code: NutrientCodes.carbsG, amount: "20", unit: "g"),
                NutrientAmountValue(code: NutrientCodes.fatG, amount: "0.5", unit: "g"),
            ],
        )
    }

    func testLastPreviewRemainsDuringRefresh() async {
        let gate = PreviewNutritionGate()
        let first = previewResponse(energy: "100")
        let second = previewResponse(energy: "150")
        var state = MealShow.State(context: context, mealID: createdMeal.id)
        state.loadedMeal = createdMeal
        state.loadState = .loaded
        state.portionAmount = "100"
        state.portionUnit = "g"
        state.previewState = .loaded(first)
        state.lastPreview = first
        let store = TestStore(initialState: state) {
            MealShow()
        } withDependencies: {
            $0.mealsClient = makeClient(
                mealNutrients: { _, _, _, _ in try await gate.nutrients() },
                debounceNanoseconds: 0,
            )
            $0.uuid = .incrementing
        }

        await store.send(.portionAmountChanged("150")) {
            $0.portionWasEdited = true
            $0.portionAmount = "150"
            $0.previewToken = 1
            $0.activePreviewRequestID = UUID(0)
            $0.previewState = .loading
        }
        let request = context.requestContext(requestID: UUID(0))
        await store.receive { action in
            guard case let .previewTimerFired(received, token, amount, unit) = action else {
                return false
            }
            return received == request && token == 1 && amount == "150" && unit == "g"
        }
        await gate.waitForCalls(1)
        XCTAssertEqual(store.state.previewState, .loading)
        XCTAssertEqual(store.state.lastPreview, first,
                       "The previous nutrition payload must remain while the refresh loads.")

        await gate.resolve(second)
        await store.receive { action in
            guard case let .previewReceived(received, token, nutrition) = action else {
                return false
            }
            return received == request && token == 1 && nutrition == second
        } assert: {
            $0.activePreviewRequestID = nil
            $0.previewState = .loaded(second)
            $0.lastPreview = second
        }
        XCTAssertEqual(store.state.lastPreview, second)
        XCTAssertEqual(store.state.previewState, .loaded(second))
    }

    func testMealsFlowWriteBusyPredicateCoversAllWrites() {
        XCTAssertFalse(MealFlow.State(context: context).isWriteInFlight)

        var quickAdd = MealFlow.State(context: context)
        quickAdd.list.quickAddState = .submitting(mealID: "meal-1")
        XCTAssertTrue(quickAdd.isWriteInFlight)
        XCTAssertTrue(quickAdd.list.isWriteInFlight)
        quickAdd.list.quickAddState = .added(mealID: "meal-1")
        XCTAssertFalse(quickAdd.isWriteInFlight)

        var confirmingDelete = MealFlow.State(context: context)
        confirmingDelete.list.pendingDelete = .confirming(mealID: "meal-1")
        XCTAssertFalse(confirmingDelete.isWriteInFlight)
        XCTAssertFalse(confirmingDelete.list.isWriteInFlight)

        var deletingList = MealFlow.State(context: context)
        deletingList.list.pendingDelete = .deleting(mealID: "meal-1", requestID: UUID(0))
        XCTAssertTrue(deletingList.isWriteInFlight)
        XCTAssertTrue(deletingList.list.isWriteInFlight)

        var deliveringList = MealFlow.State(context: context)
        deliveringList.list.pendingDelete = .delivering(mealID: "meal-1", requestID: UUID(0))
        XCTAssertTrue(deliveringList.isWriteInFlight)
        XCTAssertTrue(deliveringList.list.isWriteInFlight)

        var settledList = MealFlow.State(context: context)
        settledList.list.pendingDelete = nil
        XCTAssertFalse(settledList.isWriteInFlight)
        XCTAssertFalse(settledList.list.isWriteInFlight)

        var loggingDetail = MealShow.State(context: context, mealID: "meal-1")
        loggingDetail.logState = .submitting
        var withLogging = MealFlow.State(context: context)
        withLogging.path.append(.detail(loggingDetail))
        XCTAssertTrue(withLogging.isWriteInFlight)

        var deletingDetail = MealShow.State(context: context, mealID: "meal-1")
        deletingDetail.deleteState = .deleting
        var withDelete = MealFlow.State(context: context)
        withDelete.path.append(.detail(deletingDetail))
        XCTAssertTrue(withDelete.isWriteInFlight)

        let idleDetail = MealShow.State(context: context, mealID: "meal-1")
        var withIdleDetail = MealFlow.State(context: context)
        withIdleDetail.path.append(.detail(idleDetail))
        XCTAssertFalse(withIdleDetail.isWriteInFlight)

        var savingEditor = MealForm.State(context: context, mode: .create)
        savingEditor.saveState = .saving
        var withSave = MealFlow.State(context: context)
        withSave.path.append(.editor(savingEditor))
        XCTAssertTrue(withSave.isWriteInFlight)

        var dirtyEditor = MealForm.State(context: context, mode: .create)
        dirtyEditor.loadState = .ready
        dirtyEditor.name = "Soup"
        XCTAssertTrue(dirtyEditor.hasUnsavedChanges)
        var withDirty = MealFlow.State(context: context)
        withDirty.hasDirtyEditor = true
        withDirty.path.append(.editor(dirtyEditor))
        XCTAssertFalse(withDirty.isWriteInFlight)

        var pending = MealFlow.State(context: context)
        pending.hasPendingMutationDelivery = true
        XCTAssertTrue(pending.isWriteInFlight)

        var childPending = MealFlow.State(context: context)
        childPending.list.pendingDeliveryRequestID = UUID(0)
        XCTAssertTrue(childPending.isWriteInFlight)
        childPending.list.pendingDeliveryRequestID = nil
    }

    func testMealsFlowCloseStillDelegatesWhenIdle() async {
        let store = TestStore(initialState: MealFlow.State(context: context)) {
            MealFlow()
        } withDependencies: {
            $0.mealsClient = makeClient()
        }
        await store.send(.close)
        await store.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .close(receivedGeneration, receivedPresentationID) = delegate
            else { return false }
            return receivedGeneration == generation
                && receivedPresentationID == presentationID
        }
    }

    func testMealsFlowQuickAddKeepsDismissalBlockedUntilFanout() async throws {
        let gate = MealsCreateGate()
        var client = makeClient()
        client.submitDraft = { _, _ in
            await gate.markEntered()
            await gate.wait()
            return .success([])
        }
        let requestID = UUID(0)
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([createdMeal])
        let store = TestStore(initialState: flowState) {
            MealFlow()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .constant(requestID)
        }

        await store.send(.list(.quickAdd(mealID: createdMeal.id, portion: nil))) {
            $0.list.activeSubmissionRequestID = requestID
            $0.list.quickAddState = .submitting(mealID: self.createdMeal.id)
        }
        XCTAssertTrue(store.state.isWriteInFlight)
        await gate.entered()
        XCTAssertTrue(store.state.isWriteInFlight)

        let draft = try XCTUnwrap(
            MealLogDraftBuilder.makeDraft(
                meal: createdMeal, date: date, mealSlot: nil, timeZone: context.timeZone,
            ),
        )
        let payload = MealsLoggedPayload(
            requestID: requestID,
            drafts: [draft],
            context: context.loggingContext(),
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
            result: .success([]),
        )
        await gate.release()
        await store.receive { action in
            guard case let .list(childAction) = action,
                  case let .quickAddSubmitted(receivedMealID, receivedPayload) = childAction
            else { return false }
            return receivedMealID == self.createdMeal.id && receivedPayload == payload
        } assert: {
            $0.list.activeSubmissionRequestID = nil
            $0.list.quickAddState = .added(mealID: self.createdMeal.id)
            $0.list.pendingDeliveryRequestID = requestID
        }
        XCTAssertTrue(store.state.list.hasPendingMutationDelivery)
        XCTAssertTrue(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .list(childAction) = action,
                  case let .delegate(delegate) = childAction,
                  case let .logged(receivedPayload) = delegate
            else { return false }
            return receivedPayload == payload
        } assert: { state in
            state.list.pendingDeliveryRequestID = nil
            state.hasPendingMutationDelivery = true
        }
        XCTAssertFalse(store.state.list.hasPendingMutationDelivery)
        XCTAssertTrue(store.state.hasPendingMutationDelivery)
        XCTAssertTrue(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .delegate(delegate) = action,
                  case let .logged(receivedPayload) = delegate
            else { return false }
            return receivedPayload == payload
        } assert: { state in
            state.hasPendingMutationDelivery = false
        }
        XCTAssertFalse(store.state.hasPendingMutationDelivery)
        XCTAssertFalse(store.state.isWriteInFlight)
    }

    func testMealListSearchIsTrimmedCaseInsensitiveAndNameOnly() async {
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

        for origin in [MealsPresentationOrigin.sheet, .library] {
            let capture = MealsCaptureContext(
                id: presentationID,
                date: date,
                accountID: accountID,
                generation: generation,
                origin: origin,
            )
            var state = MealList.State(context: capture)
            state.phase = .loaded([nativeMeal, soup, dinner])
            let store = TestStore(initialState: state) {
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
            XCTAssertEqual(store.state.filteredMeals.map(\.id), ["a"],
                           "Search must trim, be case-insensitive, and match names only.")

            await store.send(.searchChanged(" soup ")) {
                $0.searchText = " soup "
            }
            XCTAssertEqual(store.state.filteredMeals.map(\.id), ["b"],
                           "Notes must not participate in the meal search.")
            XCTAssertEqual(store.state.meals.count, 3)

            await store.send(.searchChanged("nomatch")) {
                $0.searchText = "nomatch"
            }
            XCTAssertTrue(store.state.filteredMeals.isEmpty)
            XCTAssertEqual(store.state.meals.map(\.id), ["a", "b", "c"],
                           "A no-match query must retain the loaded meals underneath.")

            await store.send(.searchChanged("   ")) {
                $0.searchText = "   "
            }
            XCTAssertEqual(store.state.filteredMeals.map(\.id), ["a", "b", "c"])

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
                context: capture.requestContext(requestID: UUID(0)),
                meals: [nativeMeal, renamedSoup, dinner],
            )) {
                $0.phase = .loaded([nativeMeal, renamedSoup, dinner])
                $0.pendingLoadID = nil
            }
            XCTAssertEqual(store.state.filteredMeals.map(\.id), ["b"],
                           "A refreshed list must keep applying the active query.")
            XCTAssertEqual(store.state.searchText, "soup")
        }
    }

    func testMealListDeleteCancelThenConfirmRemovesOnce() async {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")

        for origin in [MealsPresentationOrigin.sheet, .library] {
            for notFound in [false, true] {
                let capture = MealsCaptureContext(
                    id: presentationID,
                    date: date,
                    accountID: accountID,
                    generation: generation,
                    origin: origin,
                )
                let deleteCalls = LockIsolated(0)
                let capturedRequest = LockIsolated<MealsRequestContext?>(nil)
                let client = makeListClient(deleteMeal: { id, request in
                    deleteCalls.withValue { $0 += 1 }
                    capturedRequest.withValue { $0 = request }
                    XCTAssertEqual(id, "a")
                    if notFound {
                        throw MealServiceError.notFound("gone")
                    }
                })
                var state = MealList.State(context: capture)
                state.phase = .loaded([first, second])
                let store = TestStore(initialState: state) {
                    MealList()
                } withDependencies: {
                    $0.mealsClient = client
                    $0.uuid = .incrementing
                }

                await store.send(.deleteRequested(mealID: "a")) {
                    $0.deleteError = nil
                    $0.pendingDelete = .confirming(mealID: "a")
                }
                XCTAssertFalse(store.state.isWriteInFlight,
                               "A confirmation is not a transport write yet.")
                await store.send(.cancelDelete) {
                    $0.pendingDelete = nil
                }
                XCTAssertEqual(deleteCalls.value, 0)
                XCTAssertEqual(store.state.meals.map(\.id), ["a", "b"])

                await store.send(.deleteRequested(mealID: "a")) {
                    $0.deleteError = nil
                    $0.pendingDelete = .confirming(mealID: "a")
                }
                await store.send(.confirmDelete) {
                    $0.pendingDelete = .deleting(mealID: "a", requestID: UUID(0))
                }
                XCTAssertTrue(store.state.isWriteInFlight)

                let request = capture.requestContext(requestID: UUID(0))
                let outcome: MealList.DeleteOutcome = notFound ? .notFound : .success
                await store.receive(.deleteCompleted(context: request, outcome: outcome)) {
                    $0.pendingDelete = .delivering(mealID: "a", requestID: UUID(0))
                }
                XCTAssertEqual(store.state.meals.map(\.id), ["a", "b"],
                               "The row must remain until the delivery delegate is processed.")
                XCTAssertTrue(store.state.isWriteInFlight)

                await store.receive(.delegate(.deleted(
                    mealID: "a",
                    generation: generation,
                    presentationID: presentationID,
                ))) {
                    $0.pendingDelete = nil
                    $0.phase = .loaded([second])
                }
                await store.send(.confirmDelete)
                XCTAssertEqual(deleteCalls.value, 1)
                XCTAssertEqual(capturedRequest.value, request)
                XCTAssertFalse(store.state.isWriteInFlight)
            }
        }
    }

    func testMealListDeleteRejectsStaleContextsAndSecondRequest() async {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")
        let gate = MealsCreateGate()
        let deleteCalls = LockIsolated(0)
        let client = makeListClient(deleteMeal: { _, _ in
            deleteCalls.withValue { $0 += 1 }
            await gate.markEntered()
            await gate.wait()
        })
        var state = loadedListState([first, second])
        state.searchText = "o"
        let store = TestStore(initialState: state) {
            MealList()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.deleteRequested(mealID: "a")) {
            $0.deleteError = nil
            $0.pendingDelete = .confirming(mealID: "a")
        }
        await store.send(.deleteRequested(mealID: "b"))
        await store.send(.onAppear)
        await store.send(.loadIfNeeded)
        await store.send(.load)
        await store.send(.refresh)
        await store.send(.openMeal(second))
        await store.send(.createMeal)
        await store.send(.editMeal(second))
        await store.send(.quickAdd(mealID: "b", portion: nil))
        XCTAssertEqual(store.state.pendingDelete, .confirming(mealID: "a"))

        await store.send(.confirmDelete) {
            $0.pendingDelete = .deleting(mealID: "a", requestID: UUID(0))
        }
        await gate.entered()
        await store.send(.deleteRequested(mealID: "b"))
        await store.send(.onAppear)
        await store.send(.loadIfNeeded)
        await store.send(.load)
        await store.send(.refresh)
        await store.send(.openMeal(second))
        await store.send(.createMeal)
        await store.send(.editMeal(second))
        await store.send(.quickAdd(mealID: "b", portion: nil))
        XCTAssertEqual(store.state.pendingDelete, .deleting(mealID: "a", requestID: UUID(0)))

        let correct = context.requestContext(requestID: UUID(0))
        let staleContexts = [
            context.requestContext(requestID: UUID(9)),
            MealsRequestContext(
                accountID: "other", generation: generation,
                ownerID: presentationID, requestID: UUID(0),
            ),
            MealsRequestContext(
                accountID: accountID, generation: generation + 1,
                ownerID: presentationID, requestID: UUID(0),
            ),
            MealsRequestContext(
                accountID: accountID, generation: generation,
                ownerID: UUID(9), requestID: UUID(0),
            ),
        ]
        for stale in staleContexts {
            await store.send(.deleteCompleted(context: stale, outcome: .success))
            await store.send(.deleteCompleted(context: stale, outcome: .unauthorized))
        }
        XCTAssertEqual(store.state.meals.map(\.id), ["a", "b"])
        XCTAssertEqual(store.state.pendingDelete, .deleting(mealID: "a", requestID: UUID(0)))

        await gate.release()
        await store.receive(.deleteCompleted(context: correct, outcome: .success)) {
            $0.pendingDelete = .delivering(mealID: "a", requestID: UUID(0))
        }
        await store.receive(.delegate(.deleted(
            mealID: "a",
            generation: generation,
            presentationID: presentationID,
        ))) {
            $0.pendingDelete = nil
            $0.phase = .loaded([second])
        }
        XCTAssertEqual(deleteCalls.value, 1)
        XCTAssertEqual(store.state.searchText, "o")
    }

    func testMealListDeleteUnauthorizedOrFailureKeepsRowsAndNeverRetries() async {
        let meal = makeMeal(id: "a", name: "Porridge")
        let requestContext = context.requestContext(requestID: UUID(0))
        let fallback = String(localized: "meals.list.delete.failed")
        let failures: [(MealServiceError, MealList.DeleteOutcome, String?)] = [
            (.unauthorized, .unauthorized, nil),
            (.validation("bad"), .failed("bad"), "bad"),
            (.server("boom"), .failed("boom"), "boom"),
            (.cancelled, .failed(fallback), fallback),
        ]

        for (index, entry) in failures.enumerated() {
            let (error, outcome, expectedError) = entry
            let deleteCalls = LockIsolated(0)
            let client = makeListClient(
                list: { _ in [meal] },
                deleteMeal: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    throw error
                },
            )
            var state = MealList.State(context: context)
            state.phase = .loaded([meal])
            let store = TestStore(initialState: state) {
                MealList()
            } withDependencies: {
                $0.mealsClient = client
                $0.uuid = .incrementing
            }

            await store.send(.deleteRequested(mealID: "a")) {
                $0.deleteError = nil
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
            XCTAssertEqual(store.state.meals.map(\.id), ["a"])
            XCTAssertEqual(deleteCalls.value, 1)

            if case .unauthorized = outcome {
                XCTAssertNil(store.state.deleteError)
                await store.receive(.delegate(.sessionExpired(
                    generation: generation,
                    presentationID: presentationID,
                )))
            } else {
                XCTAssertEqual(store.state.deleteError, expectedError)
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
                XCTAssertEqual(store.state.deleteError, expectedError,
                               "A successful refresh must not clear the delete error.")
                if index % 2 == 0 {
                    await store.send(.clearDeleteError) {
                        $0.deleteError = nil
                    }
                } else {
                    await store.send(.deleteRequested(mealID: "a")) {
                        $0.deleteError = nil
                        $0.pendingDelete = .confirming(mealID: "a")
                    }
                    await store.send(.cancelDelete) {
                        $0.pendingDelete = nil
                    }
                }
            }
            XCTAssertEqual(deleteCalls.value, 1, "A failure must not retry the DELETE.")
        }
    }

    func testMealListUncertainDeleteRequiresRefreshWithoutRepeatingDelete() async throws {
        let meal = makeMeal(id: "a", name: "Porridge")
        let networkMessage = String(localized: "meals.error.network")

        for authoritativeContainsMeal in [true, false] {
            let listCalls = LockIsolated(0)
            let deleteCalls = LockIsolated(0)
            let client = makeListClient(
                list: { _ in
                    listCalls.withValue { $0 += 1 }
                    return authoritativeContainsMeal ? [meal] : []
                },
                deleteMeal: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    throw MealServiceError.network
                },
            )
            var state = MealList.State(context: context)
            state.phase = .loaded([meal])
            let store = TestStore(initialState: state) {
                MealList()
            } withDependencies: {
                $0.mealsClient = client
                $0.uuid = .incrementing
            }

            await store.send(.deleteRequested(mealID: "a")) {
                $0.deleteError = nil
                $0.pendingDelete = .confirming(mealID: "a")
            }
            await store.send(.confirmDelete) {
                $0.pendingDelete = .deleting(mealID: "a", requestID: UUID(0))
            }
            await store.receive(.deleteCompleted(
                context: context.requestContext(requestID: UUID(0)),
                outcome: .failed(networkMessage),
            )) {
                $0.pendingDelete = nil
                $0.deleteError = networkMessage
            }
            XCTAssertEqual(store.state.meals.map(\.id), ["a"])
            XCTAssertEqual(deleteCalls.value, 1)
            XCTAssertEqual(listCalls.value, 0, "An uncertain delete must not auto-refresh.")

            await store.send(.refresh)
            await store.receive(.load) {
                $0.phase = .refreshing(previous: [meal])
                $0.transientError = nil
                $0.pendingLoadID = UUID(1)
            }
            await store.receive(.mealsReceived(
                context: context.requestContext(requestID: UUID(1)),
                meals: authoritativeContainsMeal ? [meal] : [],
            )) {
                $0.phase = .loaded(authoritativeContainsMeal ? [meal] : [])
                $0.pendingLoadID = nil
            }
            XCTAssertEqual(store.state.deleteError, networkMessage)
            XCTAssertEqual(deleteCalls.value, 1)
            XCTAssertEqual(listCalls.value, 1)
            if !authoritativeContainsMeal {
                // Render the actual empty branch after delete error → GET [].
                // Removing the Notice from that branch makes these images equal.
                let renderingStore = Store(initialState: store.state) { MealList() }
                let content = MealList.Content(store: renderingStore)
                func renderEmpty() throws -> Data {
                    let renderer = ImageRenderer(content: content.emptyView.frame(width: 390, height: 600))
                    return try XCTUnwrap(renderer.uiImage?.pngData())
                }
                let withError = try renderEmpty()
                let notice = try XCTUnwrap(content.deleteNotice)
                XCTAssertEqual(notice.message, networkMessage)
                try XCTUnwrap(notice.dismiss).perform()
                XCTAssertNil(renderingStore.deleteError)
                XCTAssertNil(content.deleteNotice)
                XCTAssertNotEqual(try renderEmpty(), withError,
                                  "The empty presentation must visibly render its dismissable delete error.")
            }
            await store.send(.clearDeleteError) {
                $0.deleteError = nil
            }
        }
    }

    func testDeleteFailureSettlesInvalidatedRefreshWithoutAnotherGET() async {
        let meal = makeMeal(id: "a")
        for cancelled in [false, true] {
            let gate = MealsCreateGate()
            let reads = LockIsolated(0)
            let writes = LockIsolated(0)
            var state = MealList.State(context: context)
            state.phase = .loaded([meal])
            state.searchText = "por"
            let store = TestStore(initialState: state) {
                MealList()
            } withDependencies: {
                $0.uuid = .incrementing
                $0.mealsClient = self.makeListClient(
                    list: { _ in
                        reads.withValue { $0 += 1 }
                        await gate.markEntered()
                        await gate.wait()
                        return []
                    },
                    deleteMeal: { _, _ in
                        writes.withValue { $0 += 1 }
                        if cancelled {
                            throw MealServiceError.cancelled
                        }
                        throw MealServiceError.network
                    },
                )
            }
            await store.send(.refresh)
            await store.receive(.load) {
                $0.phase = .refreshing(previous: [meal])
                $0.pendingLoadID = UUID(0)
            }
            await gate.entered()
            await store.send(.deleteRequested(mealID: "a")) {
                $0.pendingDelete = .confirming(mealID: "a")
            }
            await store.send(.confirmDelete) {
                $0.pendingLoadID = nil
                $0.phase = .loaded([meal])
                $0.pendingDelete = .deleting(mealID: "a", requestID: UUID(1))
            }
            let message = cancelled
                ? String(localized: "meals.list.delete.failed")
                : String(localized: "meals.error.network")
            await store.receive(.deleteCompleted(
                context: context.requestContext(requestID: UUID(1)), outcome: .failed(message),
            )) {
                $0.pendingDelete = nil
                $0.deleteError = message
            }
            XCTAssertFalse(store.state.phase.isRefreshing)
            XCTAssertEqual(store.state.searchText, "por")
            await gate.release()
            await store.receive(.mealsReceived(context: context.requestContext(requestID: UUID(0)), meals: []))
            XCTAssertEqual(store.state.phase, .loaded([meal]))
            XCTAssertEqual(store.state.deleteError, message)
            XCTAssertEqual(reads.value, 1)
            XCTAssertEqual(writes.value, 1)
            await store.finish()
        }
    }

    func testMealFlowListDeleteForwardsAndRefreshesWithoutPoppingPath() async {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")
        let deleteCalls = LockIsolated(0)
        let client = makeListClient(
            list: { _ in [second] },
            deleteMeal: { id, _ in
                deleteCalls.withValue { $0 += 1 }
                XCTAssertEqual(id, "a")
            },
        )
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([first, second])
        flowState.path.append(.detail(MealShow.State(context: context, mealID: "other")))
        flowState.path.append(.editor(MealForm.State(context: context, mode: .edit(id: "other"))))
        let pathBefore = flowState.path
        let store = TestStore(initialState: flowState) {
            MealFlow()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.list(.delegate(.deleted(
            mealID: "a", generation: generation + 1, presentationID: presentationID,
        ))))
        await store.send(.list(.delegate(.deleted(
            mealID: "a", generation: generation, presentationID: UUID(9),
        ))))
        XCTAssertEqual(store.state.path, pathBefore)

        await store.send(.list(.deleteRequested(mealID: "a"))) {
            $0.list.deleteError = nil
            $0.list.pendingDelete = .confirming(mealID: "a")
        }
        await store.send(.list(.confirmDelete)) {
            $0.list.pendingDelete = .deleting(mealID: "a", requestID: UUID(0))
        }
        await store.receive(\.list, .deleteCompleted(
            context: context.requestContext(requestID: UUID(0)),
            outcome: .success,
        )) {
            $0.list.pendingDelete = .delivering(mealID: "a", requestID: UUID(0))
        }
        XCTAssertTrue(store.state.list.isWriteInFlight)
        XCTAssertTrue(store.state.isWriteInFlight)
        XCTAssertTrue(store.state.isDismissalLocked)

        await store.receive(\.list, .delegate(.deleted(
            mealID: "a",
            generation: generation,
            presentationID: presentationID,
        ))) {
            $0.list.pendingDelete = nil
            $0.list.phase = .loaded([second])
        }
        await store.receive(\.delegate, .deleted(
            mealID: "a",
            generation: generation,
            presentationID: presentationID,
        ))
        await store.receive(\.list, .refresh)
        await store.receive(\.list, .load) {
            $0.list.phase = .refreshing(previous: [second])
            $0.list.transientError = nil
            $0.list.pendingLoadID = UUID(1)
        }
        await store.receive(\.list, .mealsReceived(
            context: context.requestContext(requestID: UUID(1)),
            meals: [second],
        )) {
            $0.list.phase = .loaded([second])
            $0.list.pendingLoadID = nil
        }
        XCTAssertEqual(store.state.path, pathBefore,
                       "A list deletion must never pop a pushed detail or editor.")
        XCTAssertEqual(deleteCalls.value, 1)
        XCTAssertFalse(store.state.isWriteInFlight)
    }

    func testMealListSwipeEditPushesExistingEditorWithoutWriting() async throws {
        let meal = makeMeal(id: "a", name: "Porridge")
        let writes = LockIsolated(0)
        var client = makeListClient()
        client.createMeal = { _, _ in
            writes.withValue { $0 += 1 }
            fatalError("Swipe edit must not create a meal.")
        }
        client.updateMeal = { _, _, _ in
            writes.withValue { $0 += 1 }
            fatalError("Swipe edit must not update a meal.")
        }
        client.deleteMeal = { _, _ in
            writes.withValue { $0 += 1 }
            fatalError("Swipe edit must not delete a meal.")
        }
        var flowState = MealFlow.State(context: context)
        flowState.list.phase = .loaded([meal])
        flowState.list.searchText = "por"
        let store = TestStore(initialState: flowState) {
            MealFlow()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.list(.editMeal(meal)))
        await store.receive(\.list, .delegate(.openEditor(
            id: "a",
            name: "Porridge",
            context: context.loggingContext(),
            generation: generation,
            presentationID: presentationID,
        ))) {
            $0.path[id: 0] = .editor(
                MealForm.State(context: self.context, mode: .edit(id: "a")),
            )
        }
        XCTAssertEqual(writes.value, 0)
        let editorID = try XCTUnwrap(store.state.path.ids.last)
        await store.send(.path(.element(
            id: editorID,
            action: .editor(.delegate(.cancelled(
                generation: generation, presentationID: presentationID,
            ))),
        ))) {
            $0.path.removeLast()
            $0.hasDirtyEditor = false
        }
        XCTAssertTrue(store.state.isAtRoot)
        XCTAssertEqual(store.state.list.searchText, "por",
                       "Cancelling the pushed editor must retain the meal search query.")
        XCTAssertEqual(writes.value, 0)
    }

    func testMealListDeleteInvalidatesOldLoadsAndLocksThroughDelegateDelivery() async {
        let first = makeMeal(id: "a", name: "Porridge")
        let second = makeMeal(id: "b", name: "Soup")

        for notFound in [false, true] {
            let listGate = MealsCreateGate()
            let deleteGate = MealsCreateGate()
            let listCalls = LockIsolated(0)
            let deleteCalls = LockIsolated(0)
            let client = makeListClient(
                list: { _ in
                    let call = listCalls.withValue { $0 += 1; return $0 }
                    if call == 1 {
                        await listGate.markEntered()
                        await listGate.wait()
                    }
                    return call == 1 ? [first, second] : [second]
                },
                deleteMeal: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    await deleteGate.markEntered()
                    await deleteGate.wait()
                    if notFound {
                        throw MealServiceError.notFound("gone")
                    }
                },
            )
            var flowState = MealFlow.State(context: context)
            flowState.list.phase = .loaded([first, second])
            flowState.path.append(.detail(MealShow.State(context: context, mealID: "other")))
            flowState.path.append(.editor(MealForm.State(context: context, mode: .edit(id: "other"))))
            let pathBefore = flowState.path
            let mailbox = LockIsolated<MealFlow.Action?>(nil)
            let store = TestStore(initialState: flowState) {
                DeliveryMailbox(feature: MealFlow(), mailbox: mailbox) {
                    if case .list(.delegate(.deleted)) = $0 {
                        true
                    } else {
                        false
                    }
                }
            } withDependencies: {
                $0.mealsClient = client
                $0.uuid = .incrementing
            }

            await store.send(.feature(.list(.refresh)))
            await store.receive(\.feature.list, .load) {
                $0.list.phase = .refreshing(previous: [first, second])
                $0.list.transientError = nil
                $0.list.pendingLoadID = UUID(0)
            }
            await listGate.entered()

            await store.send(.feature(.list(.deleteRequested(mealID: "a")))) {
                $0.list.deleteError = nil
                $0.list.pendingDelete = .confirming(mealID: "a")
            }
            await store.send(.feature(.list(.confirmDelete))) {
                $0.list.pendingLoadID = nil
                $0.list.phase = .loaded([first, second])
                $0.list.pendingDelete = .deleting(mealID: "a", requestID: UUID(1))
            }
            await deleteGate.entered()
            await store.send(.feature(.list(.confirmDelete)))
            XCTAssertNil(store.state.list.pendingLoadID)

            await listGate.release()
            await store.receive(\.feature.list, .mealsReceived(
                context: context.requestContext(requestID: UUID(0)),
                meals: [first, second],
            ))
            XCTAssertEqual(store.state.list.meals.map(\.id), ["a", "b"])

            await store.send(.feature(.list(.loadFailed(
                context: context.requestContext(requestID: UUID(0)), message: "stale",
            ))))
            await store.send(.feature(.list(.refresh)))
            await store.send(.feature(.list(.load)))
            await store.send(.feature(.list(.onAppear)))
            await store.send(.feature(.list(.loadIfNeeded)))
            await store.send(.feature(.list(.openMeal(second))))
            await store.send(.feature(.list(.createMeal)))
            await store.send(.feature(.list(.editMeal(second))))
            await store.send(.feature(.list(.quickAdd(mealID: "b", portion: nil))))
            await store.send(.feature(.list(.deleteRequested(mealID: "b"))))
            XCTAssertTrue(store.state.list.isWriteInFlight)
            XCTAssertTrue(store.state.isWriteInFlight)
            XCTAssertTrue(store.state.isDismissalLocked)

            await deleteGate.release()
            let outcome: MealList.DeleteOutcome = notFound ? .notFound : .success
            await store.receive(\.feature.list, .deleteCompleted(
                context: context.requestContext(requestID: UUID(1)),
                outcome: outcome,
            )) {
                $0.list.pendingDelete = .delivering(mealID: "a", requestID: UUID(1))
            }
            await store.receive {
                guard case let .mailbox(.list(.delegate(.deleted(id, generation, owner)))) = $0 else { return false }
                return id == "a" && generation == self.generation && owner == self.presentationID
            }
            await store.send(.feature(.list(.mealsReceived(
                context: context.requestContext(requestID: UUID(0)),
                meals: [first, second],
            ))))
            await store.send(.feature(.list(.loadFailed(
                context: context.requestContext(requestID: UUID(0)),
                message: "stale",
            ))))
            await store.send(.feature(.list(.refresh)))
            await store.send(.feature(.list(.load)))
            await store.send(.feature(.list(.onAppear)))
            await store.send(.feature(.list(.loadIfNeeded)))
            await store.send(.feature(.list(.openMeal(second))))
            await store.send(.feature(.list(.createMeal)))
            await store.send(.feature(.list(.editMeal(second))))
            await store.send(.feature(.list(.quickAdd(mealID: "b", portion: nil))))
            await store.send(.feature(.list(.deleteRequested(mealID: "b"))))
            XCTAssertTrue(store.state.list.isWriteInFlight)
            XCTAssertTrue(store.state.isDismissalLocked)
            XCTAssertEqual(store.state.path, pathBefore)
            XCTAssertEqual(listCalls.value, 1)
            await store.send(.replay) {
                $0.list.pendingDelete = nil
                $0.list.phase = .loaded([second])
            }
            await store.receive(\.feature.delegate, .deleted(
                mealID: "a",
                generation: generation,
                presentationID: presentationID,
            ))
            await store.receive(\.feature.list, .refresh)
            await store.receive(\.feature.list, .load) {
                $0.list.phase = .refreshing(previous: [second])
                $0.list.transientError = nil
                $0.list.pendingLoadID = UUID(2)
            }
            await store.receive(\.feature.list, .mealsReceived(
                context: context.requestContext(requestID: UUID(2)),
                meals: [second],
            )) {
                $0.list.phase = .loaded([second])
                $0.list.pendingLoadID = nil
            }
            await store.send(.feature(.list(.mealsReceived(
                context: context.requestContext(requestID: UUID(0)),
                meals: [first, second],
            ))))
            XCTAssertEqual(store.state.list.meals.map(\.id), ["b"])
            XCTAssertEqual(store.state.path, pathBefore)
            XCTAssertEqual(deleteCalls.value, 1)
            XCTAssertEqual(listCalls.value, 2)
            XCTAssertFalse(store.state.isWriteInFlight)
            XCTAssertNil(mailbox.value)
            await store.finish()
        }
    }

    func testQuickAddAndDeleteCannotOverlapEitherDirectionOrDeliveryGap() async throws {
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
        XCTAssertEqual(submitCalls.value, 0)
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
        XCTAssertEqual(store.state.list.pendingDelete, nil)
        XCTAssertTrue(store.state.isWriteInFlight)

        let draft = try XCTUnwrap(MealLogDraftBuilder.makeDraft(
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
        XCTAssertEqual(store.state.list.pendingDelete, nil,
                       "A quick-add awaiting its delegate must block a new delete.")
        XCTAssertTrue(store.state.isDismissalLocked)
        await store.send(.replay) {
            $0.list.pendingDeliveryRequestID = nil
            $0.hasPendingMutationDelivery = true
        }
        await store.receive(\.feature.delegate, .logged(payload)) {
            $0.hasPendingMutationDelivery = false
        }
        XCTAssertFalse(store.state.isWriteInFlight)
        await store.send(.feature(.list(.dismissQuickAddMessage))) {
            $0.list.quickAddState = .idle
        }

        await store.send(.feature(.list(.deleteRequested(mealID: "b")))) {
            $0.list.deleteError = nil
            $0.list.pendingDelete = .confirming(mealID: "b")
        }
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil))))
        XCTAssertEqual(submitCalls.value, 1, "A confirming delete must block quick-add.")
        await store.send(.feature(.list(.confirmDelete))) {
            $0.list.pendingDelete = .deleting(mealID: "b", requestID: UUID(1))
        }
        await deleteGate.entered()
        await store.send(.feature(.list(.confirmDelete)))
        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil))))
        XCTAssertEqual(submitCalls.value, 1, "A deleting meal must block quick-add.")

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
        XCTAssertEqual(submitCalls.value, 1, "A delivering delete must block quick-add.")
        XCTAssertTrue(store.state.isWriteInFlight)
        XCTAssertTrue(store.state.isDismissalLocked)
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
        XCTAssertFalse(store.state.isWriteInFlight)
        XCTAssertEqual(deleteCalls.value, 1)

        await store.send(.feature(.list(.quickAdd(mealID: "a", portion: nil)))) {
            $0.list.activeSubmissionRequestID = UUID(3)
            $0.list.quickAddState = .submitting(mealID: "a")
        }
        let secondDraft = try XCTUnwrap(MealLogDraftBuilder.makeDraft(
            meal: first, date: date, mealSlot: nil, timeZone: context.timeZone,
        ))
        let secondPayload = MealsLoggedPayload(
            requestID: UUID(3),
            drafts: [secondDraft],
            context: context.loggingContext(),
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
            result: .success([]),
        )
        await store.receive(\.feature.list, .quickAddSubmitted(mealID: "a", payload: secondPayload)) {
            $0.list.activeSubmissionRequestID = nil
            $0.list.quickAddState = .added(mealID: "a")
            $0.list.pendingDeliveryRequestID = UUID(3)
        }
        await store.receive {
            guard case let .mailbox(.list(.delegate(.logged(actual)))) = $0 else { return false }
            return actual == secondPayload
        }
        await store.send(.replay) {
            $0.list.pendingDeliveryRequestID = nil
            $0.hasPendingMutationDelivery = true
        }
        await store.receive(\.feature.delegate, .logged(secondPayload)) {
            $0.hasPendingMutationDelivery = false
        }
        XCTAssertEqual(submitCalls.value, 2, "A settled delete must allow a later quick-add.")
        XCTAssertEqual(deleteCalls.value, 1)
        XCTAssertNil(mailbox.value)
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
        )
    }

    func testMealQuantityRulesAndDefaultPortion() {
        XCTAssertEqual(MealQuantityRules.normalizedPositiveDecimal(" 2.50 "), "2.50")
        XCTAssertEqual(MealQuantityRules.normalizedPositiveDecimal(".5"), "0.5")
        XCTAssertNil(MealQuantityRules.normalizedPositiveDecimal("0"))
        XCTAssertNil(MealQuantityRules.normalizedPositiveDecimal("-1"))
        XCTAssertNil(MealQuantityRules.normalizedPositiveDecimal("1,5"))
        XCTAssertNil(MealQuantityRules.normalizedPositiveDecimal("1e3"))
        XCTAssertNil(MealQuantityRules.normalizedPositiveDecimal("abc"))

        let massMeal = makeMeal(total: NutritionQuantity(amount: "250", unit: "kg"))
        XCTAssertEqual(massMeal.defaultPortion, NutritionQuantity(amount: "250", unit: "kg"))
        let nonMassMeal = makeMeal(total: NutritionQuantity(amount: "2", unit: "serving"))
        XCTAssertEqual(nonMassMeal.defaultPortion, NutritionQuantity(amount: "100", unit: "g"))

        let draft = MealLogDraftBuilder.makeDraft(
            meal: massMeal,
            date: date,
            mealSlot: .snack,
            amount: "1.5",
            unit: "kg",
            notes: "  ",
            timeZone: "UTC",
        )
        XCTAssertEqual(draft?.item, .meal(id: "meal-1"))
        XCTAssertEqual(draft?.amount, "1.5")
        XCTAssertEqual(draft?.unit, "kg")
        XCTAssertNil(draft?.notes)
        XCTAssertNil(
            MealLogDraftBuilder.makeDraft(
                meal: massMeal,
                date: date,
                mealSlot: nil,
                amount: "1",
                unit: "serving",
                timeZone: "UTC",
            ),
        )
    }
}
