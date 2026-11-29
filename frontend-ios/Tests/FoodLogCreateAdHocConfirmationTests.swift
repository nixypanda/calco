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

    private var context: RequestContext {
        RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )
    }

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
    ) -> TestStore<FoodLogCreateAdHoc.State, FoodLogCreateAdHoc.Action> {
        let review = review()
        let context = context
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
                            completion(.success([]))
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

    func testBindingClearedBeforeConfirmStillSubmitsExactlyOnce() async {
        let submitCalls = LockIsolated(0)
        let store = makeStore(submitCalls: submitCalls)
        let review = review()
        let context = context

        await store.send(.reviewBindingCleared) {
            $0.isReviewAlertPresented = false
        }
        XCTAssertNotNil(store.state.pendingReview, "Hiding the alert must not revoke the review")

        await store.send(.reviewConfirmed(review: review, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = review.id
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.submissionState = .submitting
        }
        await store.receive { action in
            guard case let .adHocCompleted(
                requestID, receivedContext, receivedGeneration, intentID,
                completedDate, slot, drafts, result,
            ) = action else { return false }
            return requestID == UUID(0)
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
        XCTAssertEqual(submitCalls.value, 1)
    }

    func testConfirmBeforeBindingClearIsSingleUse() async {
        let submitCalls = LockIsolated(0)
        let gate = ConfirmationGate()
        let store = makeStore(submitCalls: submitCalls, gate: gate)
        let review = review()
        let context = context

        await store.send(.reviewConfirmed(review: review, context: context)) {
            $0.pendingReview = nil
            $0.isReviewAlertPresented = false
            $0.formError = nil
            $0.confirmedReviewID = review.id
            $0.activeWriteRequestID = UUID(0)
            $0.activeWriteGeneration = self.generation
            $0.activeWriteAccountID = self.accountID
            $0.submissionState = .submitting
        }

        // Neither a duplicate in flight nor a late duplicate after settlement
        // may create a second write. The gate keeps the first write pending so
        // the in-flight duplicate can be delivered deterministically.
        await store.send(.reviewConfirmed(review: review, context: context))
        await store.send(.reviewBindingCleared)
        await gate.open()
        await store.receive { action in
            guard case .adHocCompleted = action else { return false }
            return true
        } assert: {
            $0.activeWriteRequestID = nil
            $0.isDirty = false
            $0.submissionState = .completed(logID: nil)
        }
        await store.receive { action in
            guard case .delegate(.logged) = action else { return false }
            return true
        }
        await store.send(.reviewConfirmed(review: review, context: context))
        XCTAssertEqual(submitCalls.value, 1)
    }

    func testCancelRevokesReviewSoLateConfirmCannotSubmit() async {
        let submitCalls = LockIsolated(0)
        let store = makeStore(submitCalls: submitCalls)
        let review = review()
        let context = context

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
}

/// Holds one submit open so an in-flight duplicate confirm can be delivered
/// deterministically before the authoritative completion is emitted.
private actor ConfirmationGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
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
