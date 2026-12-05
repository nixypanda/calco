@testable import CalCo
import ComposableArchitecture
import XCTest

actor DiaryRowActionTestGate {
    struct Call: Equatable, Sendable {
        let context: LogUndoClient.RequestContext
        let move: DiaryMoveIntent?
        let copy: DiaryCopyIntent?
    }

    private(set) var calls: [Call] = []
    private(set) var cancelled: Set<UUID> = []
    private var results: [UUID: CheckedContinuation<Result<FoodLog, DiaryRowActionsClient.Failure>, Never>] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    nonisolated var client: DiaryRowActionsClient {
        DiaryRowActionsClient(
            move: { context, intent in
                await withTaskCancellationHandler {
                    await self.enter(Call(context: context, move: intent, copy: nil))
                } onCancel: {
                    Task { await self.cancel(context.ownerID) }
                }
            },
            copy: { context, intent in
                await withTaskCancellationHandler {
                    await self.enter(Call(context: context, move: nil, copy: intent))
                } onCancel: {
                    Task { await self.cancel(context.ownerID) }
                }
            },
        )
    }

    private func enter(_ call: Call) async -> Result<FoodLog, DiaryRowActionsClient.Failure> {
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

    func resolve(_ id: UUID, _ result: Result<FoodLog, DiaryRowActionsClient.Failure>) {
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

enum DiaryRowActionFixture {
    static let history = DiaryDeleteTestFixture.history
    static let today = DiaryDeleteTestFixture.today
    static let generation = DiaryDeleteTestFixture.generation
    static let account = DiaryDeleteTestFixture.account

    static func move(_ index: Int = 0, toSlot: MealSlot = .lunch) -> DiaryMoveIntent {
        let log = DiaryDeleteTestFixture.day.logs[index]
        return DiaryMoveIntent(
            id: UUID(index),
            logID: log.id,
            date: history,
            foodName: log.title,
            toSlot: toSlot,
        )
    }

    static func copy(_ index: Int = 0, destination: LocalDiaryDate = today) -> DiaryCopyIntent {
        let log = DiaryDeleteTestFixture.day.logs[index]
        return DiaryCopyIntent(
            id: UUID(100 + index),
            sourceLogID: log.id,
            sourceDate: history,
            foodName: log.title,
            destinationDate: destination,
            timeZone: "Europe/London",
            mealSlot: log.mealSlot,
            item: log.itemReference!,
            quantity: log.quantity!,
            notes: log.notes,
            idempotencyKey: "copy-key-\(index)",
        )
    }

    static func returned(_ index: Int = 0, slot: MealSlot? = nil, date: LocalDiaryDate = history) -> FoodLog {
        let log = DiaryDeleteTestFixture.day.logs[index]
        return FoodLog(
            id: log.id,
            logDate: date,
            mealSlot: slot ?? log.mealSlot,
            item: .product(ProductLogItemSnapshot(id: "food-\(index)", name: log.title)),
            quantity: log.quantity ?? NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "100", unit: "kcal"),
                NutrientAmountValue(code: NutrientCodes.proteinG, amount: "1", unit: "g"),
                NutrientAmountValue(code: NutrientCodes.carbsG, amount: "20", unit: "g"),
                NutrientAmountValue(code: NutrientCodes.fatG, amount: "0.5", unit: "g"),
            ],
            notes: log.notes,
        )
    }

    static func created(_ index: Int = 0, date: LocalDiaryDate = today) -> FoodLog {
        FoodLog(
            id: "created-log-\(index)",
            logDate: date,
            mealSlot: DiaryDeleteTestFixture.day.logs[index].mealSlot,
            item: .product(ProductLogItemSnapshot(id: "food-\(index)", name: "Created Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "100", unit: "kcal"),
            ],
        )
    }
}

@MainActor
final class DiaryRowActionsTests: XCTestCase {
    private func makeStore(
        _ gate: DiaryRowActionTestGate,
        clock: TestClock<Duration> = TestClock(),
    ) -> TestStore<DiaryRowActions.State, DiaryRowActions.Action> {
        TestStore(initialState: DiaryRowActions.State(
            accountID: DiaryRowActionFixture.account,
            generation: DiaryRowActionFixture.generation,
        )) {
            DiaryRowActions()
        } withDependencies: {
            $0.continuousClock = clock
            $0.diaryRowActionsClient = gate.client
        }
    }

    func testSingleFlightFailureAndAwaitingApplySettlement() async {
        let gate = DiaryRowActionTestGate()
        let clock = TestClock()
        let store = makeStore(gate, clock: clock)
        let intent = DiaryRowActionFixture.move()
        let source = intent.logID

        await store.send(.move(intent)) {
            $0.inFlight[source] = .init(intent: .move(intent), awaitingApply: false)
        }
        await gate.waitForCalls(1)
        await store.send(.move(intent))
        await store.send(.copy(DiaryRowActionFixture.copy()))
        let held = await gate.calls
        XCTAssertEqual(held.count, 1)

        await gate.resolve(intent.id, .failure(.requestFailed))
        await store.receive(.completed(intentID: intent.id, logID: source, .failure(.requestFailed))) {
            $0.inFlight = [:]
        }
        await store.receive(\.delegate, .failed(.move(intent)))
        await clock.advance(by: .seconds(30))
        let afterFailure = await gate.calls
        XCTAssertEqual(afterFailure.count, 1, "A failure must not auto-retry.")
        XCTAssertTrue(store.state.inFlight.isEmpty)

        await store.send(.move(intent)) {
            $0.inFlight[source] = .init(intent: .move(intent), awaitingApply: false)
        }
        await gate.waitForCalls(2)
        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        await gate.resolve(intent.id, .success(returned))
        await store.receive(.completed(intentID: intent.id, logID: source, .success(returned))) {
            $0.inFlight[source]?.awaitingApply = true
        }
        await store.receive(\.delegate, .moved(returned, intent))
        XCTAssertEqual(store.state.inFlight[source]?.awaitingApply, true)

        await store.send(.move(intent))
        await store.send(.copy(DiaryRowActionFixture.copy()))
        await store.send(.completed(intentID: intent.id, logID: source, .success(returned)))
        await store.send(.settled(logID: "other-log"))
        XCTAssertEqual(store.state.inFlight[source]?.awaitingApply, true)
        let awaiting = await gate.calls
        XCTAssertEqual(awaiting.count, 2, "Repeated entries while awaiting apply must stay single-flight.")
        await store.send(.settled(logID: source)) {
            $0.inFlight = [:]
        }

        let copy = DiaryRowActionFixture.copy(2)
        let copySource = copy.sourceLogID
        await store.send(.copy(copy)) {
            $0.inFlight[copySource] = .init(intent: .copy(copy), awaitingApply: false)
        }
        await gate.waitForCalls(3)
        await store.send(.settled(logID: copySource))
        XCTAssertEqual(store.state.inFlight[copySource]?.awaitingApply, false)
        let created = DiaryRowActionFixture.created(2)
        await gate.resolve(copy.id, .success(created))
        await store.receive(.completed(intentID: copy.id, logID: copySource, .success(created))) {
            $0.inFlight = [:]
        }
        await store.receive(\.delegate, .copied(created, copy))
        await store.send(.completed(intentID: copy.id, logID: copySource, .success(created)))
        XCTAssertTrue(store.state.inFlight.isEmpty)
        await store.finish()
    }

    func testDifferentRowsAndStaleSameSessionCompletionsAreIndependent() async {
        for copyFirst in [true, false] {
            let gate = DiaryRowActionTestGate()
            let store = makeStore(gate)
            let move = DiaryRowActionFixture.move()
            let copy = DiaryRowActionFixture.copy(2)
            await store.send(.move(move)) {
                $0.inFlight[move.logID] = .init(intent: .move(move), awaitingApply: false)
            }
            await store.send(.copy(copy)) {
                $0.inFlight[copy.sourceLogID] = .init(intent: .copy(copy), awaitingApply: false)
            }
            await gate.waitForCalls(2)

            let movedLog = DiaryRowActionFixture.returned(slot: .lunch)
            await gate.resolve(move.id, .success(movedLog))
            await store.receive(.completed(intentID: move.id, logID: move.logID, .success(movedLog))) {
                $0.inFlight[move.logID]?.awaitingApply = true
            }
            await store.receive(\.delegate, .moved(movedLog, move))

            let created = DiaryRowActionFixture.created(2)
            await store.send(.settled(logID: move.logID)) {
                $0.inFlight[move.logID] = nil
            }

            let freshBase = DiaryRowActionFixture.move()
            let fresh = DiaryMoveIntent(
                id: UUID(50),
                logID: freshBase.logID,
                date: freshBase.date,
                foodName: freshBase.foodName,
                toSlot: freshBase.toSlot,
            )
            await store.send(.move(fresh)) {
                $0.inFlight[fresh.logID] = .init(intent: .move(fresh), awaitingApply: false)
            }
            await gate.waitForCalls(3)

            let stale = DiaryRowActionFixture.returned(slot: .lunch)
            await store.send(.completed(intentID: move.id, logID: move.logID, .success(stale)))
            await store.send(.completed(intentID: fresh.id, logID: "hist-log-004", .success(stale)))
            XCTAssertEqual(store.state.inFlight[fresh.logID]?.intent, .move(fresh))
            let stillHeld = await gate.calls
            XCTAssertEqual(stillHeld.count, 3)

            if copyFirst {
                await gate.resolve(copy.id, .success(created))
                await store.receive(.completed(intentID: copy.id, logID: copy.sourceLogID, .success(created))) {
                    $0.inFlight[copy.sourceLogID] = nil
                }
                await store.receive(\.delegate, .copied(created, copy))
                XCTAssertEqual(store.state.inFlight[fresh.logID]?.awaitingApply, false)
            }
            await gate.resolve(fresh.id, .success(stale))
            await store.receive(.completed(intentID: fresh.id, logID: fresh.logID, .success(stale))) {
                $0.inFlight[fresh.logID]?.awaitingApply = true
            }
            await store.receive(\.delegate, .moved(stale, fresh))
            XCTAssertEqual(store.state.inFlight[fresh.logID]?.awaitingApply, true)
            await store.send(.settled(logID: fresh.logID)) {
                $0.inFlight[fresh.logID] = nil
            }
            if !copyFirst {
                XCTAssertNotNil(store.state.inFlight[copy.sourceLogID])
                await gate.resolve(copy.id, .success(created))
                await store.receive(.completed(intentID: copy.id, logID: copy.sourceLogID, .success(created))) {
                    $0.inFlight[copy.sourceLogID] = nil
                }
                await store.receive(\.delegate, .copied(created, copy))
            }
            let cancellations = await gate.cancelled
            XCTAssertTrue(cancellations.isEmpty, "Settling one row must not cancel another source.")
            await store.finish()
        }
    }

    func testExpireIsTerminalForQueuedRequestsAndLateCompletions() async {
        let gate = DiaryRowActionTestGate()
        let store = makeStore(gate)
        let move = DiaryRowActionFixture.move()
        let copy = DiaryRowActionFixture.copy(2)
        let settledMove = DiaryRowActionFixture.move(4, toSlot: .dinner)
        await store.send(.move(move)) {
            $0.inFlight[move.logID] = .init(intent: .move(move), awaitingApply: false)
        }
        await store.send(.copy(copy)) {
            $0.inFlight[copy.sourceLogID] = .init(intent: .copy(copy), awaitingApply: false)
        }
        await store.send(.move(settledMove)) {
            $0.inFlight[settledMove.logID] = .init(intent: .move(settledMove), awaitingApply: false)
        }
        await gate.waitForCalls(3)
        let returned = DiaryRowActionFixture.returned(4, slot: .dinner)
        await gate.resolve(settledMove.id, .success(returned))
        await store.receive(.completed(
            intentID: settledMove.id, logID: settledMove.logID, .success(returned),
        )) {
            $0.inFlight[settledMove.logID]?.awaitingApply = true
        }
        await store.receive(\.delegate, .moved(returned, settledMove))

        await store.send(.expire) {
            $0.isStopped = true
            $0.inFlight = [:]
        }
        await gate.waitForCancellations(2)
        await store.send(.move(move))
        await store.send(.copy(copy))
        await store.send(.completed(intentID: move.id, logID: move.logID, .success(returned)))
        for result in [
            Result<FoodLog, DiaryRowActionsClient.Failure>.success(returned),
            .failure(.sessionExpired), .failure(.requestFailed), .failure(.sessionChanged),
        ] {
            await store.send(.completed(intentID: settledMove.id, logID: settledMove.logID, result))
        }
        await store.send(.settled(logID: settledMove.logID))
        XCTAssertTrue(store.state.inFlight.isEmpty)
        XCTAssertTrue(store.state.isStopped)
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 3, "Queued actions must not start after expiry.")
        await store.finish()

        let fresh = DiaryRowActions.State(
            accountID: DiaryRowActionFixture.account,
            generation: DiaryRowActionFixture.generation,
        )
        XCTAssertFalse(fresh.isStopped, "Only a fresh session State resets the terminal flag.")

        for (failure, expectedDelegate) in [
            (DiaryRowActionsClient.Failure.sessionExpired,
             DiaryRowActions.DelegateExpectation.sessionExpired),
            (.requestFailed, .failed),
            (.sessionChanged, nil),
        ] as [(DiaryRowActionsClient.Failure, DiaryRowActions.DelegateExpectation?)] {
            let freshGate = DiaryRowActionTestGate()
            let freshStore = makeStore(freshGate)
            let intent = DiaryRowActionFixture.move()
            await freshStore.send(.move(intent)) {
                $0.inFlight[intent.logID] = .init(intent: .move(intent), awaitingApply: false)
            }
            await freshGate.waitForCalls(1)
            await freshGate.resolve(intent.id, .failure(failure))
            await freshStore.receive(.completed(
                intentID: intent.id, logID: intent.logID, .failure(failure),
            )) {
                $0.inFlight = [:]
            }
            switch expectedDelegate {
            case .sessionExpired:
                await freshStore.receive(\.delegate, .sessionExpired(
                    generation: DiaryRowActionFixture.generation,
                ))
            case .failed:
                await freshStore.receive(\.delegate, .failed(.move(intent)))
            case nil:
                break
            }
            await freshStore.finish()
        }
    }
}

extension DiaryRowActions {
    enum DelegateExpectation {
        case sessionExpired
        case failed
    }
}

/// Composed WindowRoot story for move/copy row actions. Parent entries are sent
/// through DiaryTab/DiaryDay exactly as the view sends them; the child client is
/// the held transport.
@MainActor
final class DiaryRowActionWindowStory {
    typealias Fixture = DiaryDeleteTestFixture
    let gate = DiaryRowActionTestGate()
    let deleteGate = DiaryDeleteTestGate()
    let reads = DiaryDeleteReadGate()
    let clock = TestClock()
    let store: TestStore<WindowRoot.State, WindowRoot.Action>
    var nextID = 0
    private var readCount = 0
    private var requestCount = 0

    init(
        today: LocalDiaryDate = Fixture.today,
        diary: DiaryDay.State? = nil,
        failure: DiaryRowFailure? = nil,
        highlight: String? = nil,
    ) {
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: Fixture.account,
        )
        state.diaryTab.diary = diary ?? Fixture.diary
        state.diaryTab.diary.rowFailure = failure
        if let highlight {
            state.diaryTab.diary.highlightedLogID = highlight
            state.diaryTab.diary.highlightTargetDate = Fixture.history
            state.diaryTab.diary.highlightRevision = UUID(9999)
        }
        let gate = gate
        let deleteGate = deleteGate
        let reads = reads
        let clock = clock
        store = TestStore(initialState: state) { WindowRoot() } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = deleteGate.client
            $0.diaryRowActionsClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in await reads.fetch(date) })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] }, categorySuggestions: { _, _ in [] },
            )
        }
    }

    var diary: DiaryDay.State {
        store.state.diaryTab.diary
    }

    @discardableResult
    func move(_ index: Int = 0, to slot: MealSlot = .lunch) async -> DiaryMoveIntent {
        let log = Fixture.day.logs[index]
        let intent = DiaryMoveIntent(
            id: UUID(nextID),
            logID: log.id,
            date: Fixture.history,
            foodName: log.title,
            toSlot: slot,
        )
        nextID += 1
        await store.send(.diaryTab(.diary(.moveRow(id: log.id, toSlot: slot))))
        await receiveDay(.rowActions(.move(intent))) {
            $0.diaryTab.diary.rowActions.inFlight[log.id] = .init(
                intent: .move(intent), awaitingApply: false,
            )
        }
        requestCount += 1
        await gate.waitForCalls(requestCount)
        return intent
    }

    @discardableResult
    func copy(_ index: Int = 0, destination: LocalDiaryDate? = nil) async -> DiaryCopyIntent {
        let log = Fixture.day.logs[index]
        let intent = DiaryCopyIntent(
            id: UUID(nextID),
            sourceLogID: log.id,
            sourceDate: Fixture.history,
            foodName: log.title,
            destinationDate: destination ?? diary.today,
            timeZone: TimeZone.current.identifier,
            mealSlot: log.mealSlot,
            item: log.itemReference!,
            quantity: log.quantity!,
            notes: log.notes,
            idempotencyKey: UUID(nextID + 1).uuidString.lowercased(),
        )
        nextID += 2
        await store.send(.diaryTab(.diary(.copyRow(id: log.id))))
        await receiveDay(.rowActions(.copy(intent))) {
            $0.diaryTab.diary.rowActions.inFlight[log.id] = .init(
                intent: .copy(intent), awaitingApply: false,
            )
        }
        requestCount += 1
        await gate.waitForCalls(requestCount)
        return intent
    }

    func receiveDay(
        _ expected: DiaryDay.Action,
        assert update: ((inout WindowRoot.State) -> Void)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) async {
        let matches: (WindowRoot.Action) -> Bool = { action in
            guard case let .diaryTab(.diary(actual)) = action else { return false }
            return actual == expected
        }
        if let update {
            await store.receive(matches, assert: update, file: file, line: line)
        } else {
            await store.receive(matches, file: file, line: line)
        }
    }

    func receiveTab(
        _ expected: DiaryTab.Delegate,
        assert update: ((inout WindowRoot.State) -> Void)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) async {
        let matches: (WindowRoot.Action) -> Bool = { action in
            guard case let .diaryTab(.delegate(actual)) = action else { return false }
            return actual == expected
        }
        if let update {
            await store.receive(matches, assert: update, file: file, line: line)
        } else {
            await store.receive(matches, file: file, line: line)
        }
    }

    func receiveMutation(_ delivery: DiaryMutationDelivery) async {
        let matches: (WindowRoot.Action) -> Bool = { action in
            guard case let .diaryTab(.applyAuthoritativeMutation(actual)) = action else { return false }
            return actual == delivery
        }
        await store.receive(matches)
    }

    static func applySaved(
        _ diary: inout DiaryDay.State,
        log: DiaryLog,
        replacingID: String,
        onDate: LocalDiaryDate,
    ) {
        var overrides = diary.diary.savedLogOverrides[onDate] ?? [:]
        overrides.removeValue(forKey: replacingID)
        overrides[log.id] = log
        diary.diary.savedLogOverrides[onDate] = overrides
        if var tombstones = diary.diary.deletedIDs[onDate] {
            tombstones.remove(log.id)
            diary.diary.deletedIDs[onDate] = tombstones.isEmpty ? nil : tombstones
        }
        if diary.diary.selectedDate == onDate,
           let visible = diary.diary.visibleDay,
           visible.date == onDate
        {
            var logs = visible.logs
            if let index = logs.firstIndex(where: { $0.id == replacingID || $0.id == log.id }) {
                logs[index] = log
            } else {
                logs.append(log)
            }
            let updated = DiaryDaySnapshot(
                date: visible.date, logs: logs, goal: visible.goal, prefs: visible.prefs,
            )
            if case let .loaded(_, activity) = diary.diary.phase {
                diary.diary.phase = .loaded(day: updated, activity: activity)
            }
        }
        if case let .settled(.success(cachedDay)) = diary.diary.cache.entry(for: onDate) {
            var logs = cachedDay.logs
            if let index = logs.firstIndex(where: { $0.id == replacingID || $0.id == log.id }) {
                logs[index] = log
            } else {
                logs.append(log)
            }
            let updated = DiaryDaySnapshot(
                date: cachedDay.date, logs: logs, goal: cachedDay.goal, prefs: cachedDay.prefs,
            )
            diary.diary.cache = diary.diary.cache.invalidate(onDate)
            diary.diary.cache = diary.diary.cache.seed(onDate, value: updated)
        }
    }

    func finishMove(
        _ intent: DiaryMoveIntent,
        returned: FoodLog,
        settleRead: Bool = true,
        highlight: Bool = true,
    ) async {
        await gate.resolve(intent.id, .success(returned))
        await receiveDay(.rowActions(.completed(
            intentID: intent.id, logID: intent.logID, .success(returned),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.logID]?.awaitingApply = true
        }
        await receiveDay(.rowActions(.delegate(.moved(returned, intent))))
        await receiveDay(.delegate(.logMoved(returned, toSlot: intent.toSlot)))
        await receiveMutation(DiaryMutationDelivery(generation: 7, logs: [returned]))
        if highlight {
            let revision = UUID(nextID)
            nextID += 1
            await receiveDay(.highlightLog(id: returned.id, date: returned.logDate)) {
                $0.diaryTab.diary.highlightedLogID = returned.id
                $0.diaryTab.diary.highlightTargetDate = returned.logDate
                $0.diaryTab.diary.highlightRevision = revision
                $0.diaryTab.diary.highlightTimerArmed = false
            }
        }
        await receiveTab(.logMoved(returned, toSlot: intent.toSlot)) {
            let toastID = UUID(self.nextID)
            let ownerID = UUID(self.nextID + 1)
            self.nextID += 2
            $0.toast = LogToast(
                id: toastID, ownerID: ownerID, logID: returned.id, date: returned.logDate,
                generation: 7, accountID: Fixture.account, foodName: returned.itemName,
                phase: .shown, kind: .moved(intent.toSlot),
            )
        }
        await receiveDay(.latest(.invalidateCachedSuggestions(generation: 7)))
        await receiveDay(.diary(.invalidateCachedDay(generation: 7, date: intent.date))) {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(intent.date)
        }
        let mapped = CalCoStoreMapping.diaryLog(from: returned)
        await receiveDay(.diary(.applySavedLog(
            generation: 7, log: mapped, replacingID: returned.id, onDate: returned.logDate,
        ))) {
            Self.applySaved(
                &$0.diaryTab.diary, log: mapped, replacingID: returned.id, onDate: returned.logDate,
            )
        }
        await receiveDay(.diary(.refresh)) { DiaryDeleteWindowStory.beginRead(&$0.diaryTab.diary.diary) }
        readCount += 1
        await receiveDay(.rowActions(.settled(logID: intent.logID))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.logID] = nil
        }
        if settleRead {
            await reads.waitForCalls(readCount)
            await finishRead(day: Self.movedDay(returned, replacing: intent.logID))
        }
    }

    func finishCopy(
        _ intent: DiaryCopyIntent,
        created: FoodLog = DiaryRowActionFixture.created(),
    ) async {
        await gate.resolve(intent.id, .success(created))
        await receiveDay(.rowActions(.completed(
            intentID: intent.id, logID: intent.sourceLogID, .success(created),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.sourceLogID] = nil
        }
        await receiveDay(.rowActions(.delegate(.copied(created, intent))))
        await receiveDay(.delegate(.logCopied(created)))
        await receiveMutation(DiaryMutationDelivery(generation: 7, logs: [created]))
        await receiveTab(.logCopied(created)) {
            let toastID = UUID(self.nextID)
            let ownerID = UUID(self.nextID + 1)
            self.nextID += 2
            $0.toast = LogToast(
                id: toastID, ownerID: ownerID, logID: created.id, date: created.logDate,
                generation: 7, accountID: Fixture.account, foodName: created.itemName,
                phase: .shown, kind: .copied,
            )
        }
        await receiveDay(.latest(.invalidateCachedSuggestions(generation: 7)))
        await receiveDay(.diary(.invalidateCachedDay(generation: 7, date: intent.destinationDate))) {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(intent.destinationDate)
        }
        let mapped = CalCoStoreMapping.diaryLog(from: created)
        await receiveDay(.diary(.applySavedLog(
            generation: 7, log: mapped, replacingID: created.id, onDate: created.logDate,
        ))) {
            Self.applySaved(
                &$0.diaryTab.diary, log: mapped, replacingID: created.id, onDate: created.logDate,
            )
        }
    }

    static func movedDay(_ returned: FoodLog, replacing id: String) -> DiaryDaySnapshot {
        let mapped = CalCoStoreMapping.diaryLog(from: returned)
        var logs = Fixture.day.logs
        if let index = logs.firstIndex(where: { $0.id == id }) {
            logs[index] = mapped
        }
        return DiaryDaySnapshot(date: Fixture.history, logs: logs, goal: Fixture.day.goal, prefs: Fixture.day.prefs)
    }

    func countStartedRead() {
        readCount += 1
    }

    func finishRead(day: DiaryDaySnapshot) async {
        guard case let .inFlight(token) = diary.diary.cache.entry(for: day.date) else {
            return XCTFail("Missing real read token")
        }
        await reads.resolve(readCount - 1, day: day)
        await receiveDay(.diary(.diaryReceived(generation: 7, requestDate: day.date, token: token, day: day))) {
            let tombstones = $0.diaryTab.diary.diary.deletedIDs[day.date] ?? []
            var overrides = $0.diaryTab.diary.diary.savedLogOverrides[day.date] ?? [:]
            let fetchedIDs = Set(day.logs.map(\.id))
            overrides = overrides.filter { fetchedIDs.contains($0.key) }
            var resolvedLogs = day.logs.filter { !tombstones.contains($0.id) }
            for index in resolvedLogs.indices {
                let row = resolvedLogs[index]
                guard let saved = overrides[row.id] else { continue }
                if saved == row {
                    overrides.removeValue(forKey: row.id)
                } else {
                    resolvedLogs[index] = saved
                }
            }
            let resolved = DiaryDaySnapshot(
                date: day.date, logs: resolvedLogs, goal: day.goal, prefs: day.prefs,
            )
            $0.diaryTab.diary.diary.savedLogOverrides[day.date] = overrides.isEmpty ? nil : overrides
            $0.diaryTab.diary.diary.deletedIDs[day.date] = tombstones.isDisjoint(with: fetchedIDs)
                ? nil : tombstones.intersection(fetchedIDs)
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.settling(
                day.date, token: token, result: .success(resolved),
            )!
            $0.diaryTab.diary.diary.phase = .loaded(day: resolved, activity: .settled)
            $0.diaryTab.diary.diary.completedFetchCount += 1
            $0.diaryTab.diary.diary.knownPrefs = resolved.prefs
        }
    }

    @discardableResult
    func delete(_ index: Int = 0, feedback: Bool = true) async -> (id: UUID, intent: DiaryDeleteIntent) {
        let intent = Fixture.intent(index)
        let id = UUID(nextID)
        nextID += 1
        await store.send(.diaryTab(.diary(.deleteRow(id: intent.logID))))
        await receiveDay(.deletions(.delete(intent))) {
            $0.diaryTab.diary.deletions.records.append(.init(id: id, intent: intent, phase: .undoable))
        }
        if feedback {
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
        }
        return (id, intent)
    }

    func completeDeletion(
        _ id: UUID,
        intent: DiaryDeleteIntent,
        missing: Bool = false,
    ) async {
        let success: LogUndoClient.Success = missing ? .alreadyMissing : .deleted
        await deleteGate.resolve(id, .success(success))
        await receiveDay(.deletions(.completed(id, .success(success)))) {
            if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: { $0.id == id }) {
                $0.diaryTab.diary.deletions.records[index].phase = .awaitingApply
            }
        }
        await receiveDay(.deletions(.delegate(.committed(id: id, intent: intent))))
        await receiveDay(.delegate(.deletionCommitted(id: id, intent: intent)))
        await receiveMutation(DiaryMutationDelivery(
            generation: 7,
            editor: .deleted(id: intent.logID, date: intent.date, notice: nil),
        ))
        await receiveDay(.latest(.invalidateCachedSuggestions(generation: 7)))
        await receiveDay(.diary(.invalidateCachedDay(generation: 7, date: intent.date))) {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(intent.date)
        }
        await receiveDay(.diary(.applyDeletedLog(
            generation: 7, id: intent.logID, onDate: intent.date,
        ))) {
            $0.diaryTab.diary.diary.deletedIDs[intent.date, default: []].insert(intent.logID)
            if case let .loaded(day, activity) = $0.diaryTab.diary.diary.phase, day.date == intent.date {
                $0.diaryTab.diary.diary.phase = .loaded(day: DiaryDaySnapshot(
                    date: day.date,
                    logs: day.logs.filter { $0.id != intent.logID },
                    goal: day.goal,
                    prefs: day.prefs,
                ), activity: activity)
            }
        }
        await receiveDay(.diary(.refresh)) { DiaryDeleteWindowStory.beginRead(&$0.diaryTab.diary.diary) }
        readCount += 1
        await receiveDay(.deletions(.settled(id))) {
            $0.diaryTab.diary.deletions.records.removeAll { $0.id == id }
        }
        await reads.waitForCalls(readCount)
        let visibleDay = Fixture.day
        await finishRead(day: DiaryDaySnapshot(
            date: visibleDay.date,
            logs: visibleDay.logs.filter { $0.id != intent.logID },
            goal: visibleDay.goal,
            prefs: visibleDay.prefs,
        ))
    }

    func dismissDeletedToast(id: UUID) async {
        await store.send(.dismissTapped) { $0.toast = nil; $0.pendingRestoreDeletionID = nil }
        await receiveDay(.deletions(.commit(id))) {
            if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: { $0.id == id }) {
                $0.diaryTab.diary.deletions.records[index].phase = .committing
            }
        }
    }

    func loadIfNeeded() async {
        await store.send(.diaryTab(.diary(.diary(.loadIfNeeded)))) {
            DiaryDeleteWindowStory.beginRead(&$0.diaryTab.diary.diary)
        }
        readCount += 1
        await reads.waitForCalls(readCount)
    }

    func refresh() async {
        await store.send(.diaryTab(.diary(.diary(.refresh)))) {
            DiaryDeleteWindowStory.beginRead(&$0.diaryTab.diary.diary)
        }
        readCount += 1
        await reads.waitForCalls(readCount)
    }

    func select(_ date: LocalDiaryDate, settle: Bool = true) async {
        let previous = diary.selectedDate
        await store.send(.diaryTab(.diary(.diary(.selectDate(date))))) {
            if case .inFlight = $0.diaryTab.diary.diary.cache.entry(for: previous) {
                $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(previous)
            }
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
        await receiveDay(.latest(.contextChanged(date: date, today: diary.today))) {
            $0.diaryTab.diary.latest.destinationDate = date
            $0.diaryTab.diary.latest.phase = .idle(destinationDate: date)
        }
        readCount += 1
        await reads.waitForCalls(readCount)
        if settle {
            await finishRead(day: date == Fixture.history
                ? Fixture.day
                : DiaryDaySnapshot(date: date))
        }
    }

    func finish() async {
        await store.finish()
    }
}
