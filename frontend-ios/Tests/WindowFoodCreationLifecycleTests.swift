import ComposableArchitecture
import XCTest

@testable import CalCo

/// Focused lifecycle regression coverage for the Window ↔ FoodCreation terminal
/// handoff. Each test drives the *natural* child delegate through a real
/// TestStore, so TCA 1.26.2's child-before-parent `.ifLet` contract is exercised
/// rather than bypassed by manually sending parent-level actions.
@MainActor
final class WindowFoodCreationLifecycleTests: XCTestCase {
    private let generation: UInt64 = 42
    private let accountID = "account-a"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 25)
    private let savedFoodID = "food-42"

    private func capture(
        _ presentationID: UUID,
        origin: WindowNavOrigin = .library
    ) -> WindowCaptureContext {
        WindowCaptureContext(
            date: date,
            slot: .lunch,
            accountID: accountID,
            generation: generation,
            origin: origin,
            presentationID: presentationID
        )
    }

    private func libraryState() -> LibraryFeature.State {
        var state = LibraryFeature.State(
            accountID: accountID,
            generation: generation,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            today: today,
            presentationID: UUID(2)
        )
        // A retained food keeps `.refresh` from changing `phase`; only the
        // request identity is asserted below.
        state.phase = .loaded
        state.foods = [LibraryTestFixtures.food(id: "food-existing")]
        return state
    }

    private func windowState(
        presentationID: UUID,
        includeLibrary: Bool,
        includeSearchOrigin: Bool
    ) -> WindowFeature.State {
        var state = WindowFeature.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID
        )
        state.foodCreation = FoodCreationFeature.State(
            entry: .barcode("0123456789012"),
            accountID: accountID,
            generation: generation,
            today: today,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID
        )
        state.presentation = .foodCreation(context: capture(presentationID))
        if includeLibrary {
            state.library = libraryState()
        }
        if includeSearchOrigin {
            state.searchFoodCreation = SearchFoodCreationPresentation(
                id: presentationID,
                barcode: "0123456789012",
                date: date,
                mealSlot: .lunch,
                generation: generation,
                origin: .searchTab
            )
        }
        return state
    }

    private func makeStore(
        _ state: WindowFeature.State
    ) -> TestStore<WindowFeature.State, WindowFeature.Action> {
        TestStore(initialState: state) {
            WindowFeature()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.libraryClient = LibraryFeature.Client(
                list: { _ in [] },
                customFood: { _, _ in LibraryTestFixtures.food(id: "food-extra") },
                delete: { _, _ in }
            )
        }
    }

    private func isFoodSaved(
        _ action: WindowFeature.Action,
        id: String,
        generation: UInt64,
        presentationID: UUID
    ) -> Bool {
        guard case let .foodCreation(.delegate(.foodSaved(receivedID, receivedGeneration, receivedID2))) = action else {
            return false
        }
        return receivedID == id && receivedGeneration == generation && receivedID2 == presentationID
    }

    private func isFinished(
        _ action: WindowFeature.Action,
        generation: UInt64,
        presentationID: UUID
    ) -> Bool {
        guard case let .foodCreation(.delegate(.finished(receivedGeneration, receivedID))) = action else {
            return false
        }
        return receivedGeneration == generation && receivedID == presentationID
    }

    private func isLibraryAction(
        _ action: WindowFeature.Action,
        _ predicate: (LibraryFeature.Action) -> Bool
    ) -> Bool {
        guard case let .library(childAction) = action else { return false }
        return predicate(childAction)
    }

    /// The natural editor save path emits a concatenated `.foodSaved` →
    /// `.finished` pair. Window must publish the Library fanout on the first
    /// action, keep the child alive (no premature `ifLet` nil / no early write
    /// re-enable), and perform the sole cleanup on the second. Exhaustive
    /// receives also prove the fanout happens exactly once and that the
    /// legitimate `.finished` child action produces no TCA issue.
    func testEditorSavedPublishesLibraryFanoutOnceThenFinishesWithoutIfLetIssue() async {
        let presentationID = UUID(7)
        let store = makeStore(
            windowState(
                presentationID: presentationID,
                includeLibrary: true,
                includeSearchOrigin: true
            )
        )

        await store.send(.foodCreation(.editor(.delegate(.saved(
            id: savedFoodID,
            generation: generation,
            presentationID: presentationID
        )))))

        // Publish-only: no child/presentation teardown on `.foodSaved`.
        await store.receive({ action in
            self.isFoodSaved(
                action,
                id: self.savedFoodID,
                generation: self.generation,
                presentationID: presentationID
            )
        })
        XCTAssertNotNil(store.state.foodCreation)
        XCTAssertNotNil(store.state.presentation)
        XCTAssertNotNil(store.state.searchFoodCreation)

        // The single terminal cleanup. With the old publish-and-clear handler
        // this child action arrived at a nil `.ifLet` state and TCA reported
        // "ifLet received a child action when child state was nil".
        await store.receive({ action in
            self.isFinished(
                action,
                generation: self.generation,
                presentationID: presentationID
            )
        }) {
            $0.foodCreation = nil
            $0.presentation = nil
            $0.searchFoodCreation = nil
        }

        // Exactly one Library publication and its one guarded refresh.
        await store.receive({ action in
            self.isLibraryAction(action) {
                guard case let .foodSaved(id) = $0 else { return false }
                return id == self.savedFoodID
            }
        })
        await store.receive({ action in
            self.isLibraryAction(action) {
                guard case .refresh = $0 else { return false }
                return true
            }
        }) {
            $0.library?.loadRequestID = UUID(0)
        }
        await store.receive({ action in
            self.isLibraryAction(action) {
                guard case let .loadCompleted(requestID, context, result) = $0 else { return false }
                guard case let .success(foods) = result else { return false }
                return requestID == UUID(0)
                    && context == FeatureRequestContext(
                        accountID: self.accountID,
                        generation: self.generation,
                        presentationID: UUID(2)
                    )
                    && foods.isEmpty
            }
        }) {
            // LibraryFeature.loadCompleted applies the returned rows but keeps
            // the issued request identity; the refresh token is not cleared.
            $0.library?.foods = []
        }

        XCTAssertNil(store.state.foodCreation)
        XCTAssertNil(store.state.presentation)
        XCTAssertNil(store.state.searchFoodCreation)
        XCTAssertEqual(store.state.library?.loadRequestID, UUID(0))
        await store.finish()
    }

    /// View discard sends `.finished` without a preceding save. The cleanup
    /// still belongs to `.finished`, including the search-origin presentation
    /// that was previously cleared by `.foodSaved`.
    func testFinishedClosesPresentationAndClearsSearchOriginWithoutSavedDelegate() async {
        let presentationID = UUID(8)
        let store = makeStore(
            windowState(
                presentationID: presentationID,
                includeLibrary: false,
                includeSearchOrigin: true
            )
        )

        await store.send(.foodCreation(.delegate(.finished(
            generation: generation,
            presentationID: presentationID
        )))) {
            $0.foodCreation = nil
            $0.presentation = nil
            $0.searchFoodCreation = nil
        }
        await store.finish()
    }

    /// The ad-hoc log path also ends with `.finished`; `.logged` must not tear
    /// down the child. An empty delivery keeps the Diary fanout a no-op so this
    /// test isolates the child lifecycle.
    func testAdHocLoggedPublishesThenFinishesOnce() async {
        let presentationID = UUID(9)
        var state = windowState(
            presentationID: presentationID,
            includeLibrary: false,
            includeSearchOrigin: false
        )
        state.foodCreation?.adHoc = AdHocLogFeature.State(
            accountID: accountID,
            generation: generation,
            today: today,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID
        )
        let store = makeStore(state)
        let event = LibraryLoggedEvent(
            intentID: "intent-1",
            drafts: [],
            logs: [],
            accountID: accountID,
            generation: generation,
            date: date,
            slot: .lunch,
            presentationID: presentationID
        )

        await store.send(.foodCreation(.adHoc(.delegate(.logged(event: event)))))
        await store.receive({ action in
            guard case let .foodCreation(.delegate(.logged(received))) = action else { return false }
            return received == event
        })
        XCTAssertNotNil(store.state.foodCreation)

        await store.receive({ action in
            self.isFinished(
                action,
                generation: self.generation,
                presentationID: presentationID
            )
        }) {
            $0.foodCreation = nil
            $0.presentation = nil
        }

        // Window's `.logged` delegate emits the one authoritative Diary
        // mutation delivery. The empty delivery yields no Diary child actions,
        // but the parent action itself must be received exhaustively.
        await store.receive({ action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery.generation == self.generation
                && delivery.logs.isEmpty
                && delivery.affectedDates.isEmpty
                && delivery.editor == nil
        })

        await store.finish()
    }
}
