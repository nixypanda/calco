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
}
