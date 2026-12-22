@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

// Shared diary-delete test support (moved out of DiaryDeletionsTests so
// AppRootTests, DiaryTabTests, DiaryLoadingTests, WindowRootTests and
// DiaryRowActionsTests keep compiling against the same fixtures).
//
// Final public surface (post feedback/undo removal):
//
// - DiaryDeleteTestGate (actor): `client`, `calls`, `cancelled`,
//   `waitForCalls(_:)`, `waitForCall(ownerID:)` (waits until a call with
//   that owner ID has entered; robust to manually driven extra calls),
//   `resolve(_:_:)`, `waitForCancellations(_:)`.
// - DiaryDeleteTestFixture: `today`, `history`, `generation`, `account`,
//   `day`, `intent(_:)`, `diary`, `assertDisplay(_:hidden:sourceLocation:)`.
// - DiaryDeleteMailbox<Base>: Base-action interceptor with
//   `Action.feature` / `Action.held`; used to capture emitted actions.
// - DiaryDeleteReadGate (actor): `dates`, `completed`, `fetch(_:)`,
//   `waitForCalls(_:)`, `resolve(_:day:)`, `waitForCompletion(_:)`.
// - DiaryDeleteWindowStory (@MainActor): `gate`, `reads`, `clock`, `store`,
//   `nextID` (private(set); mirrors the .incrementing UUID sequence),
//   `diary`, `init(highlight:failure:)`,
//   `receiveDay(_:assert:)`, `assertInvariants()`,
//   `start(_:) -> UUID`, `failure(id:intent:)`,
//   `success(id:intent:missing:settleRead:)`,
//   `mutation(id:intent:settleRead:)`, static `beginRead(_:)`,
//   `refresh()`, `select(_:settle:)`, `finishRead(index:day:)`,
//   `finishStaleRead(index:token:day:)`, `finish()`.
//   `start()` now drives an immediate delete: it sends `.deleteRow` and
//   expects `.deletions(.deleteNow(intent))` with a `.committing` record,
//   then waits for the transport call. The old feedback helpers
//   (feedback, undo, restoredFeedback, logged, networkUndo, networkResult,
//   dismiss, background) are gone; `finish()` is just `store.finish()`.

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

    func waitForCall(ownerID: UUID) async {
        while !calls.contains(where: { $0.context.ownerID == ownerID }) {
            await waitForCalls(calls.count + 1)
        }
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
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        let logs = state.displayedDay?.logs ?? []
        let expected = day.logs.filter { !hidden.contains($0.id) }
        #expect(logs.map(\.id) == expected.map(\.id), sourceLocation: sourceLocation)
        #expect(logs.reduce(0) { $0 + $1.calories } == Double(expected.count * 100), sourceLocation: sourceLocation)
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

    private func receiveMatching(
        _ matches: @escaping (WindowRoot.Action) -> Bool,
        assert update: ((inout WindowRoot.State) -> Void)? = nil,
    ) async {
        if let update {
            await store.receive(matches, assert: update)
        } else {
            await store.receive(matches)
        }
        assertInvariants()
    }

    func receiveDay(
        _ expected: DiaryDay.Action,
        assert update: ((inout WindowRoot.State) -> Void)? = nil,
    ) async {
        await receiveMatching({ action in
            guard case let .diaryTab(.diary(actual)) = action else { return false }
            return actual == expected
        }, assert: update)
    }

    func assertInvariants(sourceLocation: SourceLocation = #_sourceLocation) {
        if diary.displayedDay?.date == Fixture.history {
            let hidden = diary.deletions.hiddenLogIDs(on: Fixture.history)
                .union(diary.diary.deletedIDs[Fixture.history] ?? [])
            Fixture.assertDisplay(diary, hidden: hidden, sourceLocation: sourceLocation)
        }
    }

    @discardableResult
    func start(_ index: Int = 0) async -> UUID {
        let intent = Fixture.intent(index)
        let id = UUID(nextID)
        nextID += 1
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
        await receiveDay(.deletions(.deleteNow(intent))) {
            $0.diaryTab.diary.deletions.records.append(.init(id: id, intent: intent, phase: .committing))
        }
        await gate.waitForCall(ownerID: id)
        return id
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
            generation: 7, editor: .deleted(id: intent.logID, date: intent.date),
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
            #expect(diary.diary.deletedIDs[intent.date]?.contains(intent.logID) == true)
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
            Issue.record("Missing real read token")
            return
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
            #expect(token != current)
        }
        await reads.resolve(index, day: day)
        await reads.waitForCompletion(index)
        // The real superseded effect is cancelled by the next mutation read.
        // TCA drops its send; exhaustive later receives/finish reject any leak.
        #expect(diary == before, "A retired real transport token changed the newer read or tombstones.")
    }

    func finish() async {
        await store.finish()
    }
}
