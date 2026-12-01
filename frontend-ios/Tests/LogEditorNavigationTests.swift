@testable import CalCo
import ComposableArchitecture
import Foundation
import XCTest

@MainActor
final class LogEditorNavigationTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)

    private func makeLog() -> DiaryLog {
        DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
            quantity: NutritionQuantity(amount: "150", unit: "g"), notes: "with milk",
        )
    }

    private func windowState(
        phase: FoodLogEntry.Phase = .editing,
        amount: String = "150",
    ) -> WindowRoot.State {
        let pid = UUID()
        let context = WindowCaptureContext(
            date: date, slot: nil, accountID: "acct-1", generation: 42,
            origin: .diary, presentationID: pid,
        )
        var editor = FoodLogEntry.State(
            log: makeLog(), date: date, accountID: "acct-1",
            sessionGeneration: 42, presentationID: pid,
        )
        editor.phase = phase
        editor.amount = amount
        return WindowRoot.State(
            sessionGeneration: 42,
            today: date,
            sessionAccountID: "acct-1",
            destinationStack: [.logEditor(id: "log-1", context: context)],
            logEditor: editor,
        )
    }

    func testWindowBlocksBackAndTabSwitchWhileEditorIsBusy() async {
        for phase in [FoodLogEntry.Phase.saving(requestID: UUID()), .deleting(requestID: UUID())] {
            let store = TestStore(initialState: windowState(phase: phase)) {
                WindowRoot()
            }
            let before = store.state

            await store.send(.requestPopDestination)
            await store.send(.requestSelectTab(.search))
            XCTAssertEqual(store.state, before)
        }
    }

    func testWindowDirtyBackRequiresExplicitDiscard() async {
        let store = TestStore(initialState: windowState(amount: "275")) {
            WindowRoot()
        }

        await store.send(.requestPopDestination) {
            $0.pendingEditorDiscard = .popDestination
        }
        XCTAssertEqual(store.state.logEditor?.amount, "275")
        await store.send(.cancelEditorDiscard) {
            $0.pendingEditorDiscard = nil
        }
        await store.send(.requestPopDestination) {
            $0.pendingEditorDiscard = .popDestination
        }
        await store.send(.confirmEditorDiscard) {
            $0.pendingEditorDiscard = nil
            $0.logEditor = nil
        }
        await store.receive { action in
            if case .popDestinationToRoot = action {
                return true
            }
            return false
        } assert: {
            $0.destinationStack = []
        }
    }

    func testWindowDirtyRowSwitchDefersUntilConfirmation() async {
        let store = TestStore(initialState: windowState(amount: "175")) {
            WindowRoot()
        }

        await store.send(.requestSelectTab(.search)) {
            $0.pendingEditorDiscard = .tab(.search)
        }
        XCTAssertEqual(store.state.selectedTab, .diary)
        XCTAssertEqual(store.state.logEditor?.amount, "175")
        await store.send(.confirmEditorDiscard) {
            $0.pendingEditorDiscard = nil
            $0.logEditor = nil
        }
        await store.receive { action in
            if case let .selectTab(tab) = action, tab == .search {
                return true
            }
            return false
        } assert: {
            $0.selectedTab = .search
            $0.destinationStack = []
            $0.presentation = nil
        }
    }

    func testWindowRetapsMatchingEditorKeepLiveEdits() async {
        let store = TestStore(initialState: windowState(amount: "275")) {
            WindowRoot()
        }
        let before = store.state
        guard case let .logEditor(_, capturedContext) = before.destinationStack[0] else {
            return XCTFail("Expected a log editor destination")
        }
        let destination = WindowDestination.logEditor(
            id: "log-1",
            context: capturedContext,
        )

        await store.send(.pushDestination(destination))
        XCTAssertEqual(store.state, before)
        XCTAssertEqual(store.state.logEditor?.amount, "275")
    }

    func testWindowOpenNewRowWhileEditorIsBusyKeepsLiveEditor() async throws {
        for phase in [FoodLogEntry.Phase.saving(requestID: UUID()), .deleting(requestID: UUID())] {
            let store = TestStore(initialState: windowState(phase: phase, amount: "275")) {
                WindowRoot()
            }
            let before = store.state
            let liveEditorID = try XCTUnwrap(before.destinationStack.first?.id)
            let newContext = WindowCaptureContext(
                date: date, slot: nil, accountID: "acct-1", generation: 42,
                origin: .diary, presentationID: UUID(),
            )

            await store.send(.pushDestination(.logEditor(id: "log-2", context: newContext)))

            XCTAssertEqual(store.state, before, "A busy editor must block a new-row push entirely")
            XCTAssertEqual(store.state.destinationStack.count, 1)
            XCTAssertEqual(store.state.destinationStack.first?.id, liveEditorID)
            XCTAssertEqual(store.state.logEditor?.logID, "log-1")
            XCTAssertEqual(store.state.logEditor?.amount, "275")
            XCTAssertEqual(store.state.logEditor?.phase, phase)
        }
    }

    private func makeEditorState(
        phase: FoodLogEntry.Phase = .editing,
        amount: String = "150",
    ) -> FoodLogEntry.State {
        let pid = UUID()
        var editor = FoodLogEntry.State(
            log: makeLog(), date: date, accountID: "acct-1",
            sessionGeneration: 42, presentationID: pid,
        )
        editor.phase = phase
        editor.amount = amount
        return editor
    }

    func testCleanEditorBackTappedDelegatesDismiss() async {
        let store = TestStore(initialState: makeEditorState()) {
            FoodLogEntry()
        }

        await store.send(.backTapped)
        await store.receive(\.delegate, .dismiss)
    }

    func testDirtyEditorBackTappedShowsDiscardConfirmation() async {
        let store = TestStore(initialState: makeEditorState(amount: "275")) {
            FoodLogEntry()
        }

        await store.send(.backTapped) {
            $0.isDiscardConfirmationPresented = true
        }
        await store.send(.discardConfirmed) {
            $0.isDiscardConfirmationPresented = false
        }
        await store.receive(\.delegate, .dismiss)
    }

    func testDirtyEditorBackTappedThenCancelKeepsEditor() async {
        let store = TestStore(initialState: makeEditorState(amount: "275")) {
            FoodLogEntry()
        }

        await store.send(.backTapped) {
            $0.isDiscardConfirmationPresented = true
        }
        await store.send(.discardCancelled) {
            $0.isDiscardConfirmationPresented = false
        }
    }

    func testBusyEditorBackTappedIsIgnored() async {
        let store = TestStore(initialState: makeEditorState(phase: .saving(requestID: UUID()))) {
            FoodLogEntry()
        }

        await store.send(.backTapped)
    }

    func testWindowLogEditorDelegateDismissClearsEditor() async {
        let store = TestStore(initialState: windowState()) {
            WindowRoot()
        }

        await store.send(.logEditor(.delegate(.dismiss))) {
            $0.logEditor = nil
            $0.destinationStack.removeAll {
                if case .logEditor = $0 {
                    return true
                }
                return false
            }
        }
    }
}
