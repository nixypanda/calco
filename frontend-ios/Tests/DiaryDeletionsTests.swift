@testable import CalCo
import ComposableArchitecture
import XCTest

/// Independent ownership gates also acknowledge cancellation, so cleanup tests
/// cannot accidentally leave a transport continuation alive.
actor DiaryDeleteTestGate {
    struct Call: Equatable, Sendable {
        let context: LogUndoClient.RequestContext
        let logID: String
        let date: LocalDiaryDate
    }

    private(set) var calls: [Call] = []
    private(set) var cancelled: Set<UUID> = []
    private var results: [UUID: CheckedContinuation<Result<LogUndoClient.Success, LogUndoClient.Failure>, Never>] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    nonisolated var client: LogUndoClient {
        LogUndoClient { context, id, date in
            await withTaskCancellationHandler {
                await self.enter(Call(context: context, logID: id, date: date))
            } onCancel: {
                Task { await self.cancel(context.ownerID) }
            }
        }
    }

    private func enter(_ call: Call) async -> Result<LogUndoClient.Success, LogUndoClient.Failure> {
        calls.append(call)
        return await withCheckedContinuation { continuation in
            if cancelled.contains(call.context.ownerID) || Task.isCancelled {
                continuation.resume(returning: .failure(.sessionChanged))
            } else {
                results[call.context.ownerID] = continuation
            }
            let ready = waiters.filter { calls.count >= $0.0 }
            waiters.removeAll { calls.count >= $0.0 }
            for waiter in ready {
                waiter.1.resume()
            }
        }
    }

    func waitForCalls(_ count: Int) async {
        guard calls.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func resolve(_ id: UUID, _ result: Result<LogUndoClient.Success, LogUndoClient.Failure>) {
        results.removeValue(forKey: id)?.resume(returning: result)
    }

    private func cancel(_ id: UUID) {
        cancelled.insert(id)
        results.removeValue(forKey: id)?.resume(returning: .failure(.sessionChanged))
        let ready = cancelWaiters.filter { cancelled.count >= $0.0 }
        cancelWaiters.removeAll { cancelled.count >= $0.0 }
        for waiter in ready {
            waiter.1.resume()
        }
    }

    func waitForCancellations(_ count: Int) async {
        guard cancelled.count < count else { return }
        await withCheckedContinuation { cancelWaiters.append((count, $0)) }
    }
}

enum DiaryDeleteTestFixture {
    static let today = LocalDiaryDate(year: 2026, month: 12, day: 3)
    static let history = today.addingDays(-1)
    static let generation: UInt64 = 7
    static let account = "acct-1"

    static var day: DiaryDaySnapshot {
        let names = ["Oats", "Yogurt", "Rice", "Beans", "Pasta", "Sauce", "Apple", "Tea"]
        let slots: [MealSlot] = [.breakfast, .breakfast, .lunch, .lunch, .dinner, .dinner, .snack, .lateNightSnack]
        return DiaryDaySnapshot(
            date: history,
            logs: names.enumerated().map { index, name in
                DiaryLog(
                    id: String(format: "hist-log-%03d", index + 1), mealSlot: slots[index],
                    title: "Historical \(name)", calories: 100, proteinG: 1, carbsG: 20, fatG: 0.5,
                    quantity: NutritionQuantity(amount: "100", unit: "g"),
                    notes: index == 0 ? "Native QA historical breakfast" : index == 7 ? "Retained slot" : nil,
                    itemReference: ItemReference(itemType: .product, id: "food-\(index)"),
                )
            },
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70),
        )
    }

    static func intent(_ index: Int = 0) -> DiaryDeleteIntent {
        let log = day.logs[index]
        return DiaryDeleteIntent(logID: log.id, date: history, foodName: log.title, log: log)
    }

    static var diary: DiaryDay.State {
        var entries = DiaryEntries.State(
            date: history, today: today, sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(history, value: day),
        )
        entries.phase = .loaded(day: day, activity: .settled)
        return DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(destinationDate: history, today: today, sessionGeneration: generation),
            accountID: account,
        )
    }

    @MainActor
    static func assertDisplay(
        _ state: DiaryDay.State, hidden: Set<String>,
        file: StaticString = #filePath, line: UInt = #line,
    ) {
        let logs = state.displayedDay?.logs ?? []
        let expected = day.logs.filter { !hidden.contains($0.id) }
        XCTAssertEqual(logs.map(\.id), expected.map(\.id), file: file, line: line)
        XCTAssertEqual(logs.reduce(0) { $0 + $1.calories }, Double(expected.count * 100), file: file, line: line)
        XCTAssertEqual(logs.reduce(0) { $0 + $1.proteinG }, Double(expected.count), file: file, line: line)
        XCTAssertEqual(logs.reduce(0) { $0 + $1.carbsG }, Double(expected.count * 20), file: file, line: line)
        XCTAssertEqual(logs.reduce(0) { $0 + $1.fatG }, Double(expected.count) * 0.5, file: file, line: line)
        for slot in MealSlot.allCases {
            XCTAssertEqual(
                logs.filter { $0.mealSlot == slot }.reduce(0) { $0 + $1.calories },
                expected.filter { $0.mealSlot == slot }.reduce(0) { $0 + $1.calories },
                file: file, line: line,
            )
        }
    }
}

/// Intercepts genuinely emitted actions before production receives them.
struct DiaryDeleteMailbox<Base: Reducer>: Reducer where Base.Action: Sendable {
    typealias State = Base.State
    enum Action: Sendable {
        case feature(Base.Action)
        case held(Base.Action)
    }

    let base: Base
    let hold: @Sendable (Base.Action) -> Bool

    func reduce(into state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .feature(action):
            base.reduce(into: &state, action: action).map { hold($0) ? .held($0) : .feature($0) }
        case .held:
            .none
        }
    }
}

actor DiaryDeleteReadGate {
    private(set) var dates: [LocalDiaryDate] = []
    private(set) var completed: Set<Int> = []
    private var pending: [Int: CheckedContinuation<DiaryDaySnapshot, Never>] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var completionWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func fetch(_ date: LocalDiaryDate) async -> DiaryDaySnapshot {
        let index = dates.count
        dates.append(date)
        let day: DiaryDaySnapshot = await withCheckedContinuation { continuation in
            pending[index] = continuation
            let ready = waiters.filter { dates.count >= $0.0 }
            waiters.removeAll { dates.count >= $0.0 }
            for waiter in ready {
                waiter.1.resume()
            }
        }
        completed.insert(index)
        completionWaiters.removeValue(forKey: index)?.resume()
        return day
    }

    func waitForCalls(_ count: Int) async {
        guard dates.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func resolve(_ index: Int, day: DiaryDaySnapshot) {
        pending.removeValue(forKey: index)?.resume(returning: day)
    }

    func waitForCompletion(_ index: Int) async {
        guard !completed.contains(index) else { return }
        await withCheckedContinuation { completionWaiters[index] = $0 }
    }
}

/// Exhaustive composed stories share transport and routing assertions, rather
/// than bypassing parent validation by constructing internal request actions.
@MainActor
final class DiaryDeleteWindowStory {
    typealias Fixture = DiaryDeleteTestFixture
    let gate = DiaryDeleteTestGate()
    let reads = DiaryDeleteReadGate()
    let clock = TestClock()
    let store: TestStore<WindowRoot.State, WindowRoot.Action>
    private(set) var nextID = 0
    private var readCount = 0

    init(highlight: String? = nil, failure: DiaryRowFailure? = nil) {
        var state = WindowRoot.State(
            sessionGeneration: 7, today: Fixture.today, sessionAccountID: Fixture.account,
        )
        state.diaryTab.diary = Fixture.diary
        state.diaryTab.diary.rowFailure = failure
        if let highlight {
            state.diaryTab.diary.highlightedLogID = highlight
            state.diaryTab.diary.highlightTargetDate = Fixture.history
            state.diaryTab.diary.highlightRevision = UUID(9999)
        }
        let gate = gate
        let reads = reads
        let clock = clock
        store = TestStore(initialState: state) { WindowRoot() } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in await reads.fetch(date) })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] }, categorySuggestions: { _, _ in [] },
            )
        }
    }

    var diary: DiaryDay.State {
        store.state.diaryTab.diary
    }

    func receiveDay(
        _ expected: DiaryDay.Action,
        assert update: ((inout WindowRoot.State) -> Void)? = nil,
    ) async {
        let matches: (WindowRoot.Action) -> Bool = { action in
            guard case let .diaryTab(.diary(actual)) = action else { return false }
            return actual == expected
        }
        if let update {
            await store.receive(matches, assert: update)
        } else {
            await store.receive(matches)
        }
        assertInvariants()
    }

    func receiveTab(
        _ expected: DiaryTab.Delegate,
        assert update: ((inout WindowRoot.State) -> Void)? = nil,
    ) async {
        let matches: (WindowRoot.Action) -> Bool = { action in
            guard case let .diaryTab(.delegate(actual)) = action else { return false }
            return actual == expected
        }
        if let update {
            await store.receive(matches, assert: update)
        } else {
            await store.receive(matches)
        }
        assertInvariants()
    }

    func assertInvariants(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(diary.deletions.records.filter { $0.phase == .undoable }.count, 1,
                                 file: file, line: line)
        if diary.displayedDay?.date == Fixture.history {
            let hidden = diary.deletions.hiddenLogIDs(on: Fixture.history)
                .union(diary.diary.deletedIDs[Fixture.history] ?? [])
            Fixture.assertDisplay(diary, hidden: hidden, file: file, line: line)
        }
    }

    @discardableResult
    func start(_ index: Int = 0, receiveFeedback: Bool = true) async -> UUID {
        let intent = Fixture.intent(index)
        let id = UUID(nextID)
        nextID += 1
        let old = diary.deletions.undoableID
        if diary.highlightedLogID == intent.logID {
            await store.send(.diaryTab(.diary(.deleteRow(id: intent.logID)))) {
                $0.diaryTab.diary.highlightedLogID = nil
                $0.diaryTab.diary.highlightTargetDate = nil
                $0.diaryTab.diary.highlightRevision = nil
                $0.diaryTab.diary.highlightTimerArmed = false
            }
        } else {
            await store.send(.diaryTab(.diary(.deleteRow(id: intent.logID))))
        }
        assertInvariants()
        await receiveDay(.deletions(.delete(intent))) {
            if let old, let position = $0.diaryTab.diary.deletions.records.firstIndex(where: { $0.id == old }) {
                $0.diaryTab.diary.deletions.records[position].phase = .committing
            }
            $0.diaryTab.diary.deletions.records.append(.init(id: id, intent: intent, phase: .undoable))
        }
        if receiveFeedback {
            await feedback(id: id, intent: intent)
        }
        return id
    }

    func feedback(id: UUID, intent: DiaryDeleteIntent) async {
        let oldToast = store.state.toast
        await receiveDay(.deletions(.delegate(.started(
            id: id, foodName: intent.foodName, logID: intent.logID, date: intent.date,
        ))))
        await receiveDay(.delegate(.deletionStarted(
            id: id, foodName: intent.foodName, logID: intent.logID, date: intent.date,
        )))
        let toastID = UUID(nextID)
        nextID += 1
        await receiveTab(.logDeletePending(
            id: id, foodName: intent.foodName, logID: intent.logID, date: intent.date,
        )) {
            $0.pendingRestoreDeletionID = nil
            $0.toast = LogToast(
                id: toastID, ownerID: id, logID: intent.logID, date: intent.date,
                generation: 7, accountID: Fixture.account,
                foodName: intent.foodName, phase: .shown, kind: .deleted(id),
            )
        }
        if let oldToast, case let .deleted(oldID) = oldToast.kind {
            await receiveDay(.deletions(.commit(oldID)))
        }
    }

    func undo(id: UUID, intent: DiaryDeleteIntent, receiveFeedback: Bool = true) async {
        await store.send(.undoTapped) {
            $0.toast = nil
            $0.pendingRestoreDeletionID = id
        }
        await receiveDay(.deletions(.restore(id))) {
            $0.diaryTab.diary.deletions.records.removeAll { $0.id == id }
        }
        await receiveDay(.deletions(.delegate(.restored(id: id, intent: intent))))
        await receiveDay(.delegate(.deletionRestored(id: id, intent: intent)))
        if receiveFeedback {
            await restoredFeedback(id: id, intent: intent)
        }
    }

    func restoredFeedback(id: UUID, intent: DiaryDeleteIntent) async {
        let toastID = UUID(nextID)
        nextID += 1
        await receiveTab(.logDeleteRestored(id: id, intent: intent)) {
            $0.pendingRestoreDeletionID = nil
            $0.toast = LogToast(
                id: toastID, ownerID: id, logID: intent.logID, date: intent.date,
                generation: 7, accountID: Fixture.account,
                foodName: intent.foodName, phase: .shown, kind: .restored,
            )
        }
    }

    @discardableResult
    func logged() async -> FoodLog {
        let log = FoodLog(
            id: "network-log", logDate: Fixture.today, mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-L", name: "Network Apple")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let toastID = UUID(nextID)
        nextID += 1
        let old = store.state.toast
        await store.send(.logged(log, ownerID: UUID(900))) {
            $0.pendingRestoreDeletionID = nil
            $0.toast = LogToast(
                id: toastID, ownerID: UUID(900), logID: log.id, date: log.logDate,
                generation: 7, accountID: Fixture.account, foodName: log.itemName, phase: .shown,
            )
        }
        if let old, case let .deleted(id) = old.kind {
            await receiveDay(.deletions(.commit(id))) {
                if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: { $0.id == id }),
                   $0.diaryTab.diary.deletions.records[index].phase == .undoable
                {
                    $0.diaryTab.diary.deletions.records[index].phase = .committing
                }
            }
        }
        return log
    }

    @discardableResult
    func networkUndo() async -> UUID {
        let toast = store.state.toast!
        let attemptID = UUID(nextID)
        nextID += 1
        await store.send(.undoTapped) {
            $0.pendingUndo = WindowUndoAttempt(
                id: attemptID,
                context: .init(accountID: Fixture.account, generation: 7, ownerID: toast.ownerID),
                logID: toast.logID, date: toast.date,
            )
            $0.toast = LogToast(
                id: attemptID, ownerID: toast.ownerID, logID: toast.logID, date: toast.date,
                generation: 7, accountID: Fixture.account, foodName: toast.foodName,
                phase: .undoing, kind: toast.kind,
            )
        }
        return attemptID
    }

    func networkResult(id: UUID, log: FoodLog, success: Bool) async {
        let old = store.state.toast
        let result: Result<LogUndoClient.Success, LogUndoClient.Failure> = success
            ? .success(.deleted) : .failure(.requestFailed)
        await gate.resolve(UUID(900), result)
        await store.receive { action in
            guard case let .undoCompleted(actualID, generation, actualResult) = action else { return false }
            return actualID == id && generation == 7 && actualResult == result
        } assert: {
            $0.pendingUndo = nil
        }
        XCTAssertEqual(store.state.toast, old)
        if success {
            let intent = DiaryDeleteIntent(
                logID: log.id, date: log.logDate, foodName: log.itemName,
                log: CalCoStoreMapping.diaryLog(from: log),
            )
            await mutation(id: nil, intent: intent)
        }
    }

    func dismiss(id: UUID) async {
        await store.send(.dismissTapped) { $0.toast = nil; $0.pendingRestoreDeletionID = nil }
        await receiveDay(.deletions(.commit(id))) {
            if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: { $0.id == id }),
               $0.diaryTab.diary.deletions.records[index].phase == .undoable
            {
                $0.diaryTab.diary.deletions.records[index].phase = .committing
            }
        }
    }

    func background(id: UUID?) async {
        if let toast = store.state.toast, case .deleted = toast.kind {
            await store.send(.sceneDidEnterBackground) {
                $0.toast = nil
                $0.pendingRestoreDeletionID = nil
            }
        } else {
            await store.send(.sceneDidEnterBackground)
        }
        await receiveDay(.deletions(.commitUndoable))
        if let id {
            await receiveDay(.deletions(.commit(id))) {
                let index = $0.diaryTab.diary.deletions.records.firstIndex { $0.id == id }!
                $0.diaryTab.diary.deletions.records[index].phase = .committing
            }
        }
    }

    func failure(id: UUID, intent: DiaryDeleteIntent) async {
        await gate.resolve(id, .failure(.requestFailed))
        await receiveDay(.deletions(.completed(id, .failure(.requestFailed)))) {
            $0.diaryTab.diary.deletions.records.removeAll { $0.id == id }
        }
        await receiveDay(.deletions(.delegate(.failed(intent)))) {
            $0.diaryTab.diary.rowFailure = .delete(intent)
        }
    }

    func success(id: UUID, intent: DiaryDeleteIntent, missing: Bool = false, settleRead: Bool = true) async {
        let success: LogUndoClient.Success = missing ? .alreadyMissing : .deleted
        await gate.resolve(id, .success(success))
        await receiveDay(.deletions(.completed(id, .success(success)))) {
            let index = $0.diaryTab.diary.deletions.records.firstIndex { $0.id == id }!
            $0.diaryTab.diary.deletions.records[index].phase = .awaitingApply
        }
        await receiveDay(.deletions(.delegate(.committed(id: id, intent: intent))))
        await receiveDay(.delegate(.deletionCommitted(id: id, intent: intent)))
        await mutation(id: id, intent: intent, settleRead: settleRead)
    }

    func mutation(id: UUID?, intent: DiaryDeleteIntent, settleRead: Bool = true) async {
        let delivery = DiaryMutationDelivery(
            generation: 7, editor: .deleted(id: intent.logID, date: intent.date, notice: nil),
        )
        await store.receive { action in
            guard case let .diaryTab(.applyAuthoritativeMutation(actual)) = action else { return false }
            return actual == delivery
        }
        assertInvariants()
        await receiveDay(.latest(.invalidateCachedSuggestions(generation: 7)))
        await receiveDay(.diary(.invalidateCachedDay(generation: 7, date: intent.date))) {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(intent.date)
        }
        await receiveDay(.diary(.applyDeletedLog(generation: 7, id: intent.logID, onDate: intent.date))) {
            $0.diaryTab.diary.diary.deletedIDs[intent.date, default: []].insert(intent.logID)
            if case let .loaded(day, activity) = $0.diaryTab.diary.diary.phase, day.date == intent.date {
                $0.diaryTab.diary.diary.phase = .loaded(day: DiaryDaySnapshot(
                    date: day.date, logs: day.logs.filter { $0.id != intent.logID }, goal: day.goal, prefs: day.prefs,
                ), activity: activity)
            }
        }
        let isVisible = diary.selectedDate == intent.date
        if isVisible {
            await receiveDay(.diary(.refresh)) { Self.beginRead(&$0.diaryTab.diary.diary) }
            readCount += 1
        }
        if let id {
            XCTAssertTrue(diary.diary.deletedIDs[intent.date]?.contains(intent.logID) == true)
            await receiveDay(.deletions(.settled(id))) {
                $0.diaryTab.diary.deletions.records.removeAll { $0.id == id }
            }
        }
        if isVisible {
            await reads.waitForCalls(readCount)
            if settleRead {
                await finishRead(index: readCount - 1, day: Fixture.day)
            }
        }
        XCTAssertNil(diary.diary.mutationNotice)
    }

    static func beginRead(_ entries: inout DiaryEntries.State) {
        let date = entries.selectedDate
        let (cache, token) = entries.cache.invalidate(date).request(date)!
        entries.cache = cache
        entries.phase = .loaded(
            day: entries.visibleDay!,
            activity: .refreshing(requestDate: date, token: token),
        )
    }

    func refresh() async {
        await store.send(.diaryTab(.diary(.diary(.refresh)))) {
            Self.beginRead(&$0.diaryTab.diary.diary)
        }
        readCount += 1
        await reads.waitForCalls(readCount)
    }

    func select(_ date: LocalDiaryDate, settle: Bool = true) async {
        let previous = diary.selectedDate
        await store.send(.diaryTab(.diary(.diary(.selectDate(date))))) {
            let cachedTarget: DiaryDaySnapshot? = if case let .settled(.success(day)) =
                $0.diaryTab.diary.diary.cache.entry(for: date),
                day.date == date
            {
                day
            } else {
                nil
            }
            let (cache, token) = $0.diaryTab.diary.diary.cache.invalidate(date).request(date)!
            $0.diaryTab.diary.diary.cache = cache
            $0.diaryTab.diary.diary.phase = .loaded(
                day: cachedTarget ?? $0.diaryTab.diary.diary.visibleDay!,
                activity: .changingDate(from: previous, requestDate: date, token: token),
            )
        }
        await receiveDay(.latest(.contextChanged(date: date, today: Fixture.today))) {
            $0.diaryTab.diary.latest.destinationDate = date
            $0.diaryTab.diary.latest.phase = .idle(destinationDate: date)
        }
        readCount += 1
        await reads.waitForCalls(readCount)
        if settle {
            await finishRead(
                index: readCount - 1,
                day: date == Fixture.history ? Fixture.day : DiaryDaySnapshot(date: date),
            )
        }
    }

    func finishRead(index: Int, day: DiaryDaySnapshot) async {
        guard case let .inFlight(token) = diary.diary.cache.entry(for: day.date) else {
            return XCTFail("Missing real read token")
        }
        await reads.resolve(index, day: day)
        await receiveDay(.diary(.diaryReceived(generation: 7, requestDate: day.date, token: token, day: day))) {
            let tombstones = $0.diaryTab.diary.diary.deletedIDs[day.date] ?? []
            let resolved = DiaryDaySnapshot(
                date: day.date, logs: day.logs.filter { !tombstones.contains($0.id) },
                goal: day.goal, prefs: day.prefs,
            )
            let stale = tombstones.intersection(Set(day.logs.map(\.id)))
            $0.diaryTab.diary.diary.deletedIDs[day.date] = stale.isEmpty ? nil : stale
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.settling(
                day.date, token: token, result: .success(resolved),
            )!
            $0.diaryTab.diary.diary.phase = .loaded(day: resolved, activity: .settled)
            $0.diaryTab.diary.diary.completedFetchCount += 1
            $0.diaryTab.diary.diary.knownPrefs = resolved.prefs
        }
    }

    func finishStaleRead(index: Int, token: DiaryEntries.Token, day: DiaryDaySnapshot) async {
        let before = diary
        if case let .inFlight(current) = diary.diary.cache.entry(for: day.date) {
            XCTAssertNotEqual(token, current)
        }
        await reads.resolve(index, day: day)
        await reads.waitForCompletion(index)
        // The real superseded effect is cancelled by the next mutation read.
        // TCA drops its send; exhaustive later receives/finish reject any leak.
        XCTAssertEqual(diary, before, "A retired real transport token changed the newer read or tombstones.")
    }

    func finish() async {
        if store.state.toast != nil {
            await store.send(.dismissTapped) { $0.toast = nil; $0.pendingRestoreDeletionID = nil }
        }
        await store.finish()
    }
}

@MainActor
final class DiaryDeletionsTests: XCTestCase {
    private typealias Fixture = DiaryDeleteTestFixture

    private func store(
        _ gate: DiaryDeleteTestGate, clock: TestClock<Duration> = TestClock(),
    ) -> TestStore<DiaryDeletions.State, DiaryDeletions.Action> {
        TestStore(initialState: DiaryDeletions.State(accountID: Fixture.account, generation: Fixture.generation)) {
            DiaryDeletions()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.logUndoClient = gate.client
            $0.continuousClock = clock
        }
    }

    private func start(
        _ store: TestStore<DiaryDeletions.State, DiaryDeletions.Action>, index: Int, id: UUID,
    ) async {
        let intent = Fixture.intent(index)
        await store.send(.delete(intent)) {
            $0.records.append(.init(id: id, intent: intent, phase: .undoable))
        }
        await store.receive(\.delegate, .started(
            id: id, foodName: intent.foodName, logID: intent.logID, date: intent.date,
        ))
    }

    func testDeleteRestoreCommitAndAwaitingApplyKeepRequestOwnership() async {
        for success in [LogUndoClient.Success.deleted, .alreadyMissing] {
            let gate = DiaryDeleteTestGate()
            let store = store(gate)
            let intent = Fixture.intent()
            await start(store, index: 0, id: UUID(0))
            await store.send(.settled(UUID(0)))
            await store.send(.restore(UUID(0))) { $0.records = [] }
            await store.receive(\.delegate, .restored(id: UUID(0), intent: intent))
            let noCalls = await gate.calls
            XCTAssertTrue(noCalls.isEmpty)
            await start(store, index: 0, id: UUID(1))
            await store.send(.commit(UUID(1))) { $0.records[0].phase = .committing }
            await gate.waitForCalls(1)
            await store.send(.commit(UUID(1)))
            await store.send(.restore(UUID(1)))
            await store.send(.settled(UUID(1)))
            let calls = await gate.calls
            XCTAssertEqual(calls, [.init(
                context: .init(accountID: Fixture.account, generation: 7, ownerID: UUID(1)),
                logID: intent.logID, date: intent.date,
            )])
            await gate.resolve(UUID(1), .success(success))
            await store.receive(.completed(UUID(1), .success(success))) { $0.records[0].phase = .awaitingApply }
            XCTAssertEqual(store.state.hiddenLogIDs(on: Fixture.history), [intent.logID])
            XCTAssertEqual(store.state.busyLogIDs, [intent.logID])
            await store.receive(\.delegate, .committed(id: UUID(1), intent: intent))
            await store.send(.completed(UUID(1), .success(success)))
            await store.send(.commit(UUID(1)))
            await store.send(.restore(UUID(1)))
            await store.send(.settled(UUID(1))) { $0.records = [] }
            await store.finish()
        }
    }

    func testDeleteNowStartsImmediatelyAndFailureDelegatesCapturedIntent() async {
        let gate = DiaryDeleteTestGate()
        let clock = TestClock()
        let store = store(gate, clock: clock)
        let intent = Fixture.intent()
        await store.send(.deleteNow(intent)) {
            $0.records = [.init(id: UUID(0), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(1)
        await store.send(.deleteNow(intent))
        await store.send(.delete(intent))
        await gate.resolve(UUID(0), .failure(.requestFailed))
        await store.receive(.completed(UUID(0), .failure(.requestFailed))) { $0.records = [] }
        await store.receive(\.delegate, .failed(intent))
        await clock.advance(by: .seconds(30))
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 1)
        await store.finish()
        await store.send(.deleteNow(intent)) {
            $0.records = [.init(id: UUID(1), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(2)
        await store.send(.completed(UUID(0), .success(.deleted)))
        await gate.resolve(UUID(1), .success(.deleted))
        await store.receive(.completed(UUID(1), .success(.deleted))) { $0.records[0].phase = .awaitingApply }
        await store.receive(\.delegate, .committed(id: UUID(1), intent: intent))
        await store.send(.settled(UUID(1))) { $0.records = [] }
        await store.finish()
    }

    func testAtomicSecondDeleteAndBackgroundMaintainOneUndoableAfterEveryAction() async {
        let gate = DiaryDeleteTestGate()
        let store = store(gate)
        await start(store, index: 0, id: UUID(0))
        let second = Fixture.intent(1)
        await store.send(.delete(second)) {
            $0.records[0].phase = .committing
            $0.records.append(.init(id: UUID(1), intent: second, phase: .undoable))
        }
        XCTAssertEqual(store.state.undoableID, UUID(1))
        await gate.waitForCalls(1)
        await store.receive(\.delegate, .started(
            id: UUID(1), foodName: second.foodName, logID: second.logID, date: second.date,
        ))
        await store.send(.commitUndoable)
        await store.receive(\.commit, UUID(1)) { $0.records[1].phase = .committing }
        await gate.waitForCalls(2)
        await store.send(.restore(UUID(0)))
        await store.send(.commit(UUID(0)))
        await store.send(.commitUndoable)
        XCTAssertNil(store.state.undoableID)
        await start(store, index: 2, id: UUID(2))
        XCTAssertEqual(store.state.undoableID, UUID(2))
        XCTAssertEqual(store.state.records.map(\.phase), [.committing, .committing, .undoable])
        let calls = await gate.calls
        XCTAssertEqual(Set(calls.map(\.context.ownerID)), [UUID(0), UUID(1)])
        await store.send(.expire) { $0.isStopped = true; $0.records = [] }
        await gate.waitForCancellations(2)
        await store.finish()
    }

    func testExpireIsTerminalForExistingAndAlreadyRoutedDeletes() async {
        let gate = DiaryDeleteTestGate()
        let store = store(gate)
        for index in 0 ..< 3 {
            let intent = Fixture.intent(index)
            await store.send(.deleteNow(intent)) {
                $0.records.append(.init(id: UUID(index), intent: intent, phase: .committing))
            }
        }
        await gate.waitForCalls(3)
        await gate.resolve(UUID(2), .success(.deleted))
        await store.receive(.completed(UUID(2), .success(.deleted))) { $0.records[2].phase = .awaitingApply }
        await store.receive(\.delegate, .committed(id: UUID(2), intent: Fixture.intent(2)))
        await start(store, index: 3, id: UUID(3))
        await store.send(.expire) { $0.isStopped = true; $0.records = [] }
        await gate.waitForCancellations(2)
        await store.send(.delete(Fixture.intent(4)))
        await store.send(.deleteNow(Fixture.intent(5)))
        await store.send(.commit(UUID(0)))
        await store.send(.commitUndoable)
        await store.send(.restore(UUID(3)))
        for result in [
            Result<LogUndoClient.Success, LogUndoClient.Failure>.success(.deleted),
            .failure(.sessionExpired), .failure(.requestFailed),
        ] {
            await store.send(.completed(UUID(0), result))
        }
        await store.send(.settled(UUID(2)))
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 3)
        await store.finish()

        for failure in [LogUndoClient.Failure.sessionChanged, .sessionExpired] {
            let freshGate = DiaryDeleteTestGate()
            let fresh = self.store(freshGate)
            await fresh.send(.deleteNow(Fixture.intent())) {
                $0.records = [.init(id: UUID(0), intent: Fixture.intent(), phase: .committing)]
            }
            await freshGate.waitForCalls(1)
            await freshGate.resolve(UUID(0), .failure(failure))
            await fresh.receive(.completed(UUID(0), .failure(failure))) { $0.records = [] }
            if failure == .sessionExpired {
                await fresh.receive(\.delegate, .sessionExpired(generation: Fixture.generation))
            }
            await fresh.finish()
        }
    }
}
