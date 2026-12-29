@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class LogEditorNavigationTests {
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

    @Test func editorBackNavigationCleanDirtyCancelConfirmAndBusy() async {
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

    @Test func notesOnlyEditPreservesSixDecimalAmountOnSave() async throws {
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
        #expect(state.amount == "33.333333")
        #expect(state.validationMessage == nil)
        #expect(!state.hasUnsavedChanges)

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
        #expect(store.state.amount == "33.333333")
        #expect(store.state.canSave)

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

        let request = try #require(captured.value)
        #expect(request.quantity?.amount == "33.333333")
        #expect(request.quantity?.unit == "g")
    }

    @Test func aLogChangedElsewhereKeepsTheDraftUntilReloaded() async {
        func log(notes: String, updatedAt: String) -> DiaryLog {
            DiaryLog(
                id: "log-1", title: "Oats", quantity: NutritionQuantity(amount: "150", unit: "g"),
                notes: notes, updatedAt: updatedAt,
            )
        }
        let sent = LockIsolated<[String?]>([])
        let store = TestStore(initialState: FoodLogEntry.State(
            log: log(notes: "old", updatedAt: "v1"),
            date: date, accountID: "acct-1", sessionGeneration: 42, presentationID: UUID(),
        )) {
            FoodLogEntry()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.logEditorClient = FoodLogEntry.Client(
                fetchUnits: { _ in [] },
                fetchLog: { _, _ in log(notes: "theirs", updatedAt: "v2") },
                updateLog: { _, _, request in
                    sent.withValue { $0.append(request.expectedUpdatedAt) }
                    throw DiaryServiceError.conflict("changed")
                },
                deleteLog: { _, _ in },
            )
        }
        store.exhaustivity = .off

        await store.send(.notesChanged("mine"))
        await store.send(.saveTapped)
        await store.receive(\.saveFailed)
        #expect(store.state.phase == .changedElsewhere)
        #expect(store.state.notes == "mine")

        await store.send(.reloadTapped)
        await store.receive(\.reloadSucceeded)
        #expect(store.state.phase == .editing)
        #expect(store.state.notes == "theirs")
        #expect(!store.state.hasUnsavedChanges)
        await store.receive(.delegate(.reloaded(date: date)))

        await store.send(.notesChanged("mine again"))
        await store.send(.saveTapped)
        await store.receive(\.saveFailed)
        #expect(sent.value == ["v1", "v2"])
    }

    @Test func aLogKeepsTheServersExactVersionTextAndSendsItBack() throws {
        let version = "2026-12-27T09:00:00.123456Z"
        let json = """
        {"id": "log-1", "log_date": "2026-12-27", "device_timezone": null, "meal_slot": null,
         "item": {"type": "ad_hoc", "name": "Toast", "brand": null},
         "quantity": {"amount": "1", "unit": "g"}, "nutrients": [], "notes": null,
         "updated_at": "\(version)"}
        """
        let log = try JSONDecoder().decode(FoodLog.self, from: Data(json.utf8))
        #expect(CalCoStoreMapping.diaryLog(from: log).updatedAt == version)

        func body(_ request: some Encodable) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        }
        #expect(try body(UpdateLogRequest(expectedUpdatedAt: version))["expected_updated_at"] as? String == version)
        #expect(try body(UpdateLogRequest())["expected_updated_at"] == nil)
    }
}
