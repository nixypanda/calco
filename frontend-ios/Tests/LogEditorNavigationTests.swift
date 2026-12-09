@testable import CalCo
import ComposableArchitecture
import Foundation
import XCTest

@MainActor
final class LogEditorNavigationTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)

    private func makeEditorState(
        phase: FoodLogEntry.Phase = .editing,
        amount: String = "150",
    ) -> FoodLogEntry.State {
        let pid = UUID()
        var editor = FoodLogEntry.State(
            log: DiaryLog(
                id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
                quantity: NutritionQuantity(amount: "150", unit: "g"), notes: "with milk",
            ),
            date: date, accountID: "acct-1",
            sessionGeneration: 42, presentationID: pid,
        )
        editor.phase = phase
        editor.amount = amount
        return editor
    }

    func testEditorBackNavigationCleanDirtyCancelConfirmAndBusy() async {
        let clean = TestStore(initialState: makeEditorState()) { FoodLogEntry() }
        await clean.send(.backTapped)
        await clean.receive(\.delegate, .dismiss)

        let dirty = TestStore(initialState: makeEditorState(amount: "275")) { FoodLogEntry() }
        await dirty.send(.backTapped) { $0.isDiscardConfirmationPresented = true }
        await dirty.send(.discardCancelled) { $0.isDiscardConfirmationPresented = false }
        await dirty.send(.backTapped) { $0.isDiscardConfirmationPresented = true }
        await dirty.send(.discardConfirmed) { $0.isDiscardConfirmationPresented = false }
        await dirty.receive(\.delegate, .dismiss)

        let busy = TestStore(
            initialState: makeEditorState(phase: .saving(requestID: UUID())),
        ) { FoodLogEntry() }
        await busy.send(.backTapped)
    }
}
