@testable import CalCo
import ComposableArchitecture
import Dependencies
import XCTest

/// Migration of the retired Meals VM harness (C deleted MealsListViewModel,
/// MealDetailViewModel, MealEditorViewModel and their views). The VM flow
/// scenarios are owned by C's five new TestStore files; the per-test map is in
/// `test-migration/test-mapping.md`. Pure quantity/draft contracts are
/// preserved unchanged, and the two authority scenarios below are ported to
/// `MealForm` against C's frozen `MealsRequestContext`.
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
            mealNutrients: { _, _, _, _ in fatalError("unused") },
            fetchUnits: { _ in [gramUnit] },
            searchProducts: { _, _ in [] },
            fetchProduct: { id, _ in MealProduct(id: id, name: "Base") },
            lastUsedPortion: { _, _, _, _ in nil },
            submitDraft: { _, _, _, _ in .success([]) },
            isCurrentSession: { _, _ in true },
        )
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

    /// Old `testEditorCreateSaveBuildsValidatedRequest` / `testEditorSaveCannotCreateTwice`:
    /// one explicit save produces exactly one create RPC with the captured
    /// account/generation/owner context; a second tap while saving is ignored.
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
        // The create RPC is genuinely in flight; a second tap must be a no-op.
        await store.send(.save)
        await gate.release()
        let created = createdMeal
        await store.receive { action in
            guard case let .saved(meal, context) = action else { return false }
            return meal == created && context == self.request(UUID(0))
        } assert: {
            // `.saving` is retained through the delegate.
            $0.pendingSaveRequestID = nil
            $0.baseline = $0.currentSnapshot
        }
        // Raw terminal response: busy must still be latched until the delegate.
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

    /// Old `testUncertainCreateShowsOrdinaryErrorAndAllowsExplicitRetry`: an
    /// uncertain create keeps the form and does not blindly retry.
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

    /// A successful detail log holds its child busy from the raw terminal
    /// response through the queued delegate; failures must not latch.
    func testMealDetailLogTerminalLatchesUntilDelegate() async throws {
        let requestID = UUID(0)
        var state = MealShow.State(context: context, mealID: createdMeal.id)
        state.loadedMeal = createdMeal
        state.logState = .submitting
        state.pendingSubmissionID = requestID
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
            // `.submitting` is retained until the delegate is processed.
            $0.pendingSubmissionID = nil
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

    // MARK: - View dismissal protection

    /// The sheet Close button and interactive dismissal are driven by this
    /// predicate. A dirty editor stays on its own discard guard and must not
    /// masquerade as a write.
    func testMealsFlowWriteBusyPredicateCoversAllWrites() {
        XCTAssertFalse(MealFlow.State(context: context).isWriteInFlight)

        var quickAdd = MealFlow.State(context: context)
        quickAdd.list.quickAddState = .submitting(mealID: "meal-1")
        XCTAssertTrue(quickAdd.isWriteInFlight)
        quickAdd.list.quickAddState = .added(mealID: "meal-1")
        XCTAssertFalse(quickAdd.isWriteInFlight)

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

        // A queued fanout keeps the sheet latched even after the child's
        // terminal state is already visible.
        var pending = MealFlow.State(context: context)
        pending.hasPendingMutationDelivery = true
        XCTAssertTrue(pending.isWriteInFlight)

        // Child raw-terminal latches keep the flow busy before their delegates
        // are even received by the flow.
        var childPending = MealFlow.State(context: context)
        childPending.list.pendingDeliveryRequestID = UUID(0)
        XCTAssertTrue(childPending.isWriteInFlight)
        childPending.list.pendingDeliveryRequestID = nil

        // Detail/editor retain their existing busy lifecycle through the
        // delegate; the retained `.submitting`/`.deleting`/`.saving` cases above
        // already prove the flow predicate stays latched for those handoffs.
    }

    /// View protection does not change the reducer: an idle flow still emits
    /// the close delegate the parent uses for intentional teardown.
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

    /// A list quick-add must hold the sheet together until its fanout reaches
    /// the parent. The predicate stays latched for the whole held write and
    /// clears only after the terminal child action is processed.
    func testMealsFlowQuickAddKeepsDismissalBlockedUntilFanout() async throws {
        let gate = MealsCreateGate()
        var client = makeClient()
        client.submitDraft = { _, _, _, _ in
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
            $0.list.pendingSubmissionID = requestID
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
            $0.list.pendingSubmissionID = nil
            $0.list.quickAddState = .added(mealID: self.createdMeal.id)
            $0.list.pendingDeliveryRequestID = requestID
        }
        // RAW terminal: the child latch must already be set here — there is no
        // window between the terminal row and its queued child delegate.
        XCTAssertTrue(store.state.list.hasPendingMutationDelivery)
        XCTAssertTrue(store.state.isWriteInFlight)
        await store.receive { action in
            guard case let .list(childAction) = action,
                  case let .delegate(delegate) = childAction,
                  case let .logged(receivedPayload) = delegate
            else { return false }
            return receivedPayload == payload
        } assert: { state in
            // Handoff: child clears, flow latches in the same action.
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

    // MARK: - Preserved pure domain contracts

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
