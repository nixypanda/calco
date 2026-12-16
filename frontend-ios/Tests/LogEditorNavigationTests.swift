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

    func testNotesOnlyEditPreservesSixDecimalAmountOnSave() async throws {
        let pid = UUID()
        let preciseLog = DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
            quantity: NutritionQuantity(amount: "33.333333", unit: "g"), notes: "with milk",
        )
        let state = FoodLogEntry.State(
            log: preciseLog,
            date: date, accountID: "acct-1",
            sessionGeneration: 42, presentationID: pid,
        )
        XCTAssertEqual(state.amount, "33.333333")
        XCTAssertNil(state.validationMessage)
        XCTAssertFalse(state.hasUnsavedChanges)

        let captured = LockIsolated<UpdateLogRequest?>(nil)
        let savedLog = DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
            quantity: NutritionQuantity(amount: "33.333333", unit: "g"), notes: "updated notes",
        )
        let store = TestStore(initialState: state) {
            FoodLogEntry()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.logEditorClient = FoodLogEntry.Client(
                fetchUnits: { _ in [] },
                updateLog: { _, _, request in
                    captured.setValue(request)
                    return savedLog
                },
                deleteLog: { _, _ in },
            )
        }

        await store.send(.notesChanged("updated notes")) {
            $0.notes = "updated notes"
        }
        XCTAssertEqual(store.state.amount, "33.333333")
        XCTAssertTrue(store.state.canSave)

        let requestID = UUID(0)
        await store.send(.saveTapped) {
            $0.phase = .saving(requestID: requestID)
        }
        await store.receive(.saveSucceeded(
            context: store.state.requestContext, requestID: requestID, log: savedLog,
        )) {
            $0.lastSavedLog = savedLog
            $0.phase = .saved
        }
        await store.receive(.delegate(.saved(
            presentationID: pid,
            logID: "log-1",
            date: date,
            authoritativeDiaryLog: savedLog,
            generation: 42,
        )))

        let request = try XCTUnwrap(captured.value)
        XCTAssertEqual(request.quantity?.amount, "33.333333")
        XCTAssertEqual(request.quantity?.unit, "g")
    }
}
