@testable import CalCo
import ComposableArchitecture
import XCTest

/// Pins the ad-hoc review confirmation lifecycle: alert presentation and the
/// confirm action can arrive in either order, Cancel permanently revokes the
/// captured review, and an accepted confirmation is single-use.
@MainActor
final class FoodLogCreateAdHocConfirmationTests: XCTestCase {
    private let accountID = "adhoc-confirm-account"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let generation: UInt64 = 42
    private let presentationID = UUID(701)
    private let reviewID = "confirm-review-1"

    private func review() -> AdHocReview {
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Curry", brand: nil),
            date: date,
            mealSlot: .lunch,
            amount: "350",
            unit: "g",
            notes: nil,
            timeZone: "Asia/Kolkata",
        )
        return AdHocReview(
            id: reviewID,
            mode: .logOnly,
            name: "Curry",
            amount: "350",
            unit: "g",
            date: date,
            mealSlot: .lunch,
            draft: draft,
            customFood: nil,
            logIntent: nil,
        )
    }

    private func makeStore(
        submitCalls: LockIsolated<Int>,
        gate: ConfirmationGate? = nil,
        submitResult: LogSubmissionServiceResult = .success([]),
    ) -> TestStore<FoodLogCreateAdHoc.State, FoodLogCreateAdHoc.Action> {
        let review = review()
        let context = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )
        var state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
        )
        state.loadPhase = .loaded
        state.name = review.name
        state.amount = review.amount
        state.unit = review.unit
        state.date = date
        state.mealSlot = .lunch
        state.isDirty = true
        state.latestIssuedReviewID = review.id
        state.latestIssuedReview = review
        state.latestIssuedReviewContext = context
        state.pendingReview = review
        state.isReviewAlertPresented = true
        return TestStore(initialState: state) {
            FoodLogCreateAdHoc()
        } withDependencies: {
            $0.adHocLogClient = FoodLogCreateAdHoc.Client(
                definitions: { _ in [] },
                units: { _ in [] },
                create: { _, _ in "unused" },
                log: LibraryLogClient(
                    submit: { _, _, _, completion in
                        submitCalls.withValue { $0 += 1 }
                        if let gate {
                            Task { await gate.wait(); completion(.success([])) }
                        } else {
                            completion(submitResult)
                        }
                    },
                    isCurrentOwner: { _, _ in true },
                ),
                timeZoneIdentifier: { "Asia/Kolkata" },
                makeID: { self.reviewID },
            )
            $0.uuid = .incrementing
        }
    }

    private func sendConfirmation(
        _ store: TestStore<FoodLogCreateAdHoc.State, FoodLogCreateAdHoc.Action>,
        review: AdHocReview,
        context: RequestContext,
        requestID: UUID = UUID(0),
    ) async {
        await store.send(.reviewConfirmed(review: review, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = review.id
            $0.activeWriteRequestID = requestID
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.submissionState = .submitting
        }
    }

    private func receiveCompletion(
        _ store: TestStore<FoodLogCreateAdHoc.State, FoodLogCreateAdHoc.Action>,
        review: AdHocReview,
        context: RequestContext,
        requestID: UUID = UUID(0),
    ) async {
        await store.receive { action in
            guard case let .adHocCompleted(
                receivedRequestID, receivedContext, receivedGeneration, intentID,
                completedDate, slot, drafts, result,
            ) = action else { return false }
            return receivedRequestID == requestID
                && receivedContext == context
                && receivedGeneration == self.generation
                && intentID == review.id
                && completedDate == self.date
                && slot == .lunch
                && drafts == [review.draft]
                && result == .success([])
        } assert: {
            $0.activeWriteRequestID = nil
            $0.isDirty = false
            $0.submissionState = .completed(logID: nil)
        }
        await store.receive { action in
            guard case let .delegate(.logged(event)) = action else { return false }
            return event.intentID == review.id
                && event.accountID == self.accountID
                && event.generation == self.generation
                && event.presentationID == self.presentationID
        }
    }

    func testConfirmSubmitsOnceRegardlessOfAlertBindingOrder() async {
        let review = review()
        let context = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )

        let clearedFirst = LockIsolated(0)
        let clearedStore = makeStore(submitCalls: clearedFirst)
        await clearedStore.send(.reviewBindingCleared) {
            $0.isReviewAlertPresented = false
        }
        XCTAssertNotNil(clearedStore.state.pendingReview, "Hiding the alert must not revoke the review")
        await sendConfirmation(clearedStore, review: review, context: context)
        await receiveCompletion(clearedStore, review: review, context: context)
        XCTAssertEqual(clearedFirst.value, 1)

        // Neither a duplicate in flight nor a late duplicate after settlement
        // may create a second write. The gate keeps the first write pending so
        // the in-flight duplicate can be delivered deterministically.
        let confirmedFirst = LockIsolated(0)
        let gate = ConfirmationGate()
        let confirmedStore = makeStore(submitCalls: confirmedFirst, gate: gate)
        await sendConfirmation(confirmedStore, review: review, context: context)
        await confirmedStore.send(.reviewConfirmed(review: review, context: context))
        await confirmedStore.send(.reviewBindingCleared)
        await gate.open()
        await receiveCompletion(confirmedStore, review: review, context: context)
        await confirmedStore.send(.reviewConfirmed(review: review, context: context))
        XCTAssertEqual(confirmedFirst.value, 1)
    }

    func testUnauthorizedCompletionExpiresSessionAndLocksDelivery() async {
        let submitCalls = LockIsolated(0)
        let store = makeStore(submitCalls: submitCalls, submitResult: .failure(.unauthorized))
        let review = review()
        let context = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )

        await sendConfirmation(store, review: review, context: context)
        await store.receive { action in
            guard case let .adHocCompleted(
                receivedRequestID, receivedContext, receivedGeneration, intentID,
                completedDate, slot, drafts, result,
            ) = action else { return false }
            return receivedRequestID == UUID(0)
                && receivedContext == context
                && receivedGeneration == generation
                && intentID == review.id
                && completedDate == date
                && slot == .lunch
                && drafts == [review.draft]
                && result == .failure(.unauthorized)
        } assert: {
            $0.activeWriteRequestID = nil
            $0.submissionState = .failed(message: String(localized: "foodDetail.error.sessionExpired"))
            $0.isAwaitingSessionExpiryDelivery = true
        }
        await store.receive(.delegate(.sessionExpired(generation: generation)))
        XCTAssertTrue(store.state.isAwaitingSessionExpiryDelivery)
        let locked = store.state
        await store.send(.discardTapped)
        XCTAssertEqual(store.state, locked, "Awaiting session-expiry delivery must lock discard.")
        XCTAssertEqual(submitCalls.value, 1)
    }

    func testCancelRevokesReviewSoLateConfirmCannotSubmit() async {
        let submitCalls = LockIsolated(0)
        let store = makeStore(submitCalls: submitCalls)
        let review = review()
        let context = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )

        // SwiftUI may clear the binding before the Cancel action; revocation
        // must still apply to the captured review.
        await store.send(.reviewBindingCleared) {
            $0.isReviewAlertPresented = false
        }
        await store.send(.reviewCancelled) {
            $0.cancelledReviewID = review.id
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.latestIssuedReviewID = nil
            $0.latestIssuedReview = nil
            $0.latestIssuedReviewContext = nil
        }

        await store.send(.reviewConfirmed(review: review, context: context))
        XCTAssertEqual(submitCalls.value, 0)
        XCTAssertEqual(store.state.submissionState, .idle)
        XCTAssertNil(store.state.pendingReview)
        XCTAssertNil(store.state.activeWriteRequestID)
    }

    func testSaveAndLogDoubleConfirmCreatesOnlyOneFood() async {
        let reviewID = "confirm-save-1"
        let context = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil),
            date: date,
            mealSlot: .lunch,
            amount: "100",
            unit: "g",
            notes: nil,
            timeZone: "Asia/Kolkata",
            nutrients: [
                NutrientAmountValue(code: "CARBS_G", amount: "70", unit: "g"),
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
                NutrientAmountValue(code: "FAT_G", amount: "3", unit: "g"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "10", unit: "g"),
            ],
        )
        let customFood = CustomFoodWriteRequest(
            name: "Millet",
            brand: nil,
            categories: [],
            defaultQuantity: 100,
            defaultUnit: "g",
            nutrients: [
                CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 350),
                CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 10),
                CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 70),
                CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 3),
            ],
            servings: [],
        )
        let intent = SavedFoodLogIntent(
            date: date, mealSlot: .lunch, amount: "100", unit: "g",
            notes: nil, timeZone: "Asia/Kolkata",
        )
        let review = AdHocReview(
            id: reviewID,
            mode: .saveAndLog,
            name: "Millet",
            amount: "100",
            unit: "g",
            date: date,
            mealSlot: .lunch,
            draft: draft,
            customFood: customFood,
            logIntent: intent,
        )
        var state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
            allowsSavingFood: true,
        )
        state.loadPhase = .loaded
        state.name = "Millet"
        state.amount = "100"
        state.unit = "g"
        state.isDirty = true
        state.latestIssuedReviewID = review.id
        state.latestIssuedReview = review
        state.latestIssuedReviewContext = context
        state.pendingReview = review
        state.isReviewAlertPresented = true
        let createCalls = LockIsolated(0)
        let logCalls = LockIsolated(0)
        let gate = ConfirmationGate()
        let store = TestStore(initialState: state) {
            FoodLogCreateAdHoc()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.adHocLogClient = FoodLogCreateAdHoc.Client(
                definitions: { _ in [] },
                units: { _ in [] },
                create: { _, _ in
                    createCalls.withValue { $0 += 1 }
                    await gate.signalStarted()
                    await gate.wait()
                    return "food-1"
                },
                log: LibraryLogClient(
                    submit: { _, _, _, completion in
                        logCalls.withValue { $0 += 1 }
                        completion(.success([]))
                    },
                    isCurrentOwner: { _, _ in true },
                ),
                timeZoneIdentifier: { "Asia/Kolkata" },
                makeID: { reviewID },
            )
        }
        await store.send(.reviewConfirmed(review: review, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = review.id
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.isSavingFood = true
        }
        await store.send(.reviewConfirmed(review: review, context: context))
        await store.send(.reviewBindingCleared)
        XCTAssertNil(store.state.pendingReview)
        await gate.waitUntilStarted()
        XCTAssertEqual(createCalls.value, 1)
        await gate.open()
        await store.receive(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: review.id, name: "Millet", intent: intent,
            result: .success("food-1"),
        )) {
            $0.activeWriteRequestID = UUID(1)
            $0.isSavingFood = false
            $0.savedFoodID = "food-1"
            $0.savedFoodName = "Millet"
            $0.savedLogIntent = intent
            $0.savedFoodIntentID = review.id
            $0.savedFoodLogState = .logging
            $0.isDirty = false
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
        }
        let productDraft = intent.logSubmissionDraft(productID: "food-1")
        await store.receive(.savedLogCompleted(
            requestID: UUID(1), context: context, generation: generation,
            intentID: review.id, intent: intent, drafts: [productDraft],
            result: .success([]),
        )) {
            $0.activeWriteRequestID = nil
            $0.savedFoodLogState = .logged(logID: nil)
            $0.submissionState = .completed(logID: nil)
            $0.isDirty = false
        }
        let event = LibraryLoggedEvent(
            intentID: review.id, drafts: [productDraft], logs: [],
            accountID: accountID, generation: generation, date: date, slot: .lunch,
            presentationID: presentationID,
        )
        await store.receive(.delegate(.logged(event: event)))
        XCTAssertEqual(createCalls.value, 1)
        XCTAssertEqual(logCalls.value, 1)
        await store.send(.reviewConfirmed(review: review, context: context))
        XCTAssertEqual(createCalls.value, 1)
        await store.finish()
    }
}

/// Holds one submit open so an in-flight duplicate confirm can be delivered
/// deterministically before the authoritative completion is emitted. A
/// started signal lets tests wait until the parked write has begun instead of
/// yielding by budget.
private actor ConfirmationGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private var hasStarted = false

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func signalStarted() {
        hasStarted = true
        let pending = startWaiters
        startWaiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        if hasStarted {
            return
        }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
