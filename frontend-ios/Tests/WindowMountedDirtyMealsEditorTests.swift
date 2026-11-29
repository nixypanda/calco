@testable import CalCo
import ComposableArchitecture
import XCTest

/// A *mounted* dirty Meals editor is the authority for its own discard dialog.
/// These tests use a real editor on the child path (unlike the stale-latch case
/// in `WindowTypedNavigationTests`) and check that the parent cannot dismantle
/// the host behind it, while unrelated navigation and session teardown still
/// follow their existing semantics.
@MainActor
final class WindowMountedDirtyMealsEditorTests: XCTestCase {
    private let generation: UInt64 = 7
    private let accountID = "acct-mounted-dirty"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    private func windowContext(presentationID: UUID) -> WindowCaptureContext {
        WindowCaptureContext(
            date: date,
            slot: .breakfast,
            accountID: accountID,
            generation: generation,
            origin: .diary,
            presentationID: presentationID,
        )
    }

    private func mealsContext(presentationID: UUID) -> MealsCaptureContext {
        MealsCaptureContext(
            id: presentationID,
            date: date,
            mealSlot: .breakfast,
            accountID: accountID,
            generation: generation,
            origin: .sheet,
        )
    }

    private func dirtyMeals(presentationID: UUID) -> MealFlow.State {
        let capture = mealsContext(presentationID: presentationID)
        var editor = MealForm.State(context: capture, mode: .create)
        editor.loadState = .ready
        editor.name = "Unsaved recipe"
        var meals = MealFlow.State(context: capture)
        meals.path.append(.editor(editor))
        meals.hasDirtyEditor = true
        return meals
    }

    private func clearDirtyEditor(
        in store: TestStore<WindowRoot.State, WindowRoot.Action>,
        presentationID: UUID,
    ) async {
        await store.send(.meals(.path(.element(
            id: 0,
            action: .editor(.delegate(.dirtyChanged(false))),
        )))) {
            $0.meals?.hasDirtyEditor = false
        }
        await store.receive { action in
            guard case let .meals(.delegate(.dirtyChanged(dirty, receivedGeneration, id))) = action
            else { return false }
            return !dirty && receivedGeneration == self.generation && id == presentationID
        }
    }

    func testMountedDirtyEditorBlocksSheetDismissUntilEditorClearsIt() async {
        let presentationID = UUID()
        let presentation = WindowPresentation.meals(context: windowContext(presentationID: presentationID))
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            presentation: presentation,
            meals: dirtyMeals(presentationID: presentationID),
        )) {
            WindowRoot()
        }

        XCTAssertTrue(store.state.meals?.hasDirtyEditor == true)
        await store.send(.requestDismissPresentation(presentationID))
        XCTAssertEqual(store.state.presentation, presentation)
        XCTAssertNotNil(store.state.meals, "A mounted dirty editor must survive a parent dismiss")

        await clearDirtyEditor(in: store, presentationID: presentationID)
        await store.send(.requestDismissPresentation(presentationID))
        await store.receive { action in
            guard case let .dismissPresentation(id) = action else { return false }
            return id == presentationID
        } assert: {
            $0.presentation = nil
            $0.meals = nil
        }
    }

    func testMountedDirtyEditorBlocksHubPathPopUntilEditorClearsIt() async {
        let presentationID = UUID()
        var initial = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            selectedTab: .library,
        )
        initial.libraryHubPath = [.meals]
        initial.meals = dirtyMeals(presentationID: presentationID)
        let store = TestStore(initialState: initial) {
            WindowRoot()
        }
        let back = WindowPathChange(
            tab: .library,
            expected: [],
            desired: [],
            expectedHub: [.meals],
            desiredHub: [],
        )

        await store.send(.requestPathChange(back))
        XCTAssertEqual(store.state.libraryHubPath, [.meals], "A mounted dirty editor must survive a hub pop")
        XCTAssertNotNil(store.state.meals)

        await clearDirtyEditor(in: store, presentationID: presentationID)
        await store.send(.requestPathChange(back))
        await store.receive(\.applyPathChange, back) {
            $0.libraryHubPath = []
        }
    }

    func testMountedDirtyEditorStillAllowsUnrelatedNavAndSessionTeardown() async {
        let presentationID = UUID()
        let destination = WindowDestination.library(context: windowContext(presentationID: UUID()))
        var initial = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            destinationStack: [destination],
        )
        initial.libraryHubPath = [.meals]
        initial.meals = dirtyMeals(presentationID: presentationID)
        let store = TestStore(initialState: initial) {
            WindowRoot()
        }

        // A Diary-tab pop does not dismantle the Library-hosted Meals editor.
        let unrelated = WindowPathChange(
            tab: .diary,
            expected: [destination],
            desired: [],
            expectedHub: [],
            desiredHub: [],
        )
        await store.send(.requestPathChange(unrelated))
        await store.receive(\.applyPathChange, unrelated) {
            $0.destinationStack = []
        }
        XCTAssertEqual(store.state.libraryHubPath, [.meals])
        XCTAssertTrue(store.state.meals?.hasDirtyEditor == true)

        // Session teardown is explicit and must not be held hostage by the
        // editor's own discard dialog.
        await store.send(.meals(.delegate(.sessionExpired(
            generation: generation,
            presentationID: presentationID,
        )))) {
            $0.meals = nil
        }
        XCTAssertEqual(store.state.libraryHubPath, [.meals])
    }
}
