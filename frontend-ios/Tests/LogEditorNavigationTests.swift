@testable import CalCo
import ComposableArchitecture
import Foundation
import XCTest

@MainActor
final class LogEditorNavigationTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let yesterday = LocalDiaryDate(year: 2026, month: 11, day: 16)
    private let baseURL = URL(string: "https://calco.example.com")!

    private func makeIsolatedSubmissionStore() -> LogSubmissionStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("calco-editor-flow-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return LogSubmissionStore(
            persistence: FileLogSubmissionPersistence(directoryURL: directory),
        )
    }

    private func seedUncertainSubmission(
        in store: LogSubmissionStore,
        accountID: String,
    ) throws -> PendingLogSubmission {
        let prepared = try LogCreateRequestBuilder.prepare(
            foodID: "food-1",
            foodName: "Oats",
            date: date,
            mealSlot: .breakfast,
            amount: "150",
            unit: "g",
            notes: "with milk",
            timeZoneIdentifier: "Asia/Kolkata",
            baseURL: baseURL,
            idempotencyKey: UUID().uuidString.lowercased(),
        )
        let entry = try store.reserve(
            accountID: accountID,
            foodName: "Oats",
            draft: prepared.draft,
            request: prepared.request,
            body: prepared.body,
        )
        try store.markUncertain(
            id: entry.id,
            accountID: accountID,
            status: nil,
            message: "offline",
        )
        return try XCTUnwrap(store.entry(id: entry.id, accountID: accountID))
    }

    func testOpenLogEditorKeepsDateAndAddsOneDetailPane() {
        var state = NavigationState(date: yesterday, mealSlot: .breakfast)
        state.openLogEditor(logID: "log-1")

        XCTAssertEqual(state.selectedDate, yesterday)
        XCTAssertEqual(state.mealSlot, .breakfast)
        XCTAssertEqual(state.paneStack, [.diary, .logEditor(logID: "log-1")])
        XCTAssertEqual(state.editingLogID, "log-1")
        XCTAssertEqual(state.primarySection, .diary)
        XCTAssertTrue(state.hasDetail)
    }

    func testBackFromLogEditorReturnsToDiaryKeepingDate() {
        var state = NavigationState(date: yesterday)
        state.openLogEditor(logID: "log-1")

        XCTAssertTrue(state.back())
        XCTAssertEqual(state.paneStack, [.diary])
        XCTAssertEqual(state.selectedDate, yesterday)
    }

    func testLogEditorPaneProjectionIsConsistentAcrossLayouts() {
        var state = NavigationState(date: yesterday)
        state.openLogEditor(logID: "log-1")

        XCTAssertEqual(
            state.visiblePanes(for: .compact),
            [VisiblePane(role: .detail, pane: .logEditor(logID: "log-1"))],
        )
        XCTAssertEqual(
            state.visiblePanes(for: .expanded),
            [
                VisiblePane(role: .main, pane: .diary),
                VisiblePane(role: .detail, pane: .logEditor(logID: "log-1")),
            ],
        )
    }

    func testReselectingOpenEditorPaneIsANoOp() {
        var state = NavigationState(date: yesterday)
        state.openLogEditor(logID: "log-1")
        state.openLogEditor(logID: "log-1")

        XCTAssertEqual(state.paneStack, [.diary, .logEditor(logID: "log-1")])
        XCTAssertEqual(state.selectedDate, yesterday)
    }

    func testEditorJournalBarrierIsAccountScopedAndFailClosed() throws {
        let store = makeIsolatedSubmissionStore()
        let matching = try seedUncertainSubmission(in: store, accountID: "identity-1")
        let other = try seedUncertainSubmission(in: store, accountID: "identity-2")

        try store.invalidateUnresolved(
            accountID: "identity-1",
            foodID: "food-1",
            date: date,
            reason: "session ended",
        )

        let blocked = try XCTUnwrap(store.entry(id: matching.id, accountID: "identity-1"))
        XCTAssertEqual(blocked.state, .invalidated)
        XCTAssertNil(blocked.body)
        let untouched = try XCTUnwrap(store.entry(id: other.id, accountID: "identity-2"))
        XCTAssertEqual(untouched.state, .uncertain)
        XCTAssertNotNil(untouched.body)
    }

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
}
