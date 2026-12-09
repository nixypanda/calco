@testable import CalCo
import ComposableArchitecture
import XCTest

/// Pins the reducer invariants behind the `.refreshable` workaround in
/// `DiaryDay.Content`: a pull must stay pending until its own authoritative GET
/// settles, and completions from a stale generation, date or session must not
/// clear that indicator or count as a fetch.
@MainActor
final class DiaryRefreshCancellationTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 16)
    private let generation: UInt64 = 42

    private func log(id: String = "log-1", amount: String) -> DiaryLog {
        DiaryLog(id: id, mealSlot: .breakfast, title: "Oats", quantity: NutritionQuantity(amount: amount, unit: "g"))
    }

    private func day(_ date: LocalDiaryDate, logs: [DiaryLog]) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date, logs: logs,
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 200, fatTargetG: 70),
            prefs: DiaryPrefs(),
        )
    }

    private func makeStore(
        phase: DiaryEntries.Phase,
        cache: DiaryEntries.Cache,
        client: DiaryEntries.Client? = nil,
    ) -> TestStoreOf<DiaryEntries> {
        let state = DiaryEntries.State(today: date, phase: phase, sessionGeneration: generation, cache: cache)
        if let client {
            return TestStore(initialState: state) { DiaryEntries() } withDependencies: { $0.diaryClient = client }
        }
        return TestStore(initialState: state) { DiaryEntries() }
    }

    private func sendPullRefresh(
        _ store: TestStoreOf<DiaryEntries>,
        id: UUID,
        initialDay: DiaryDaySnapshot,
    ) async {
        await store.send(.pullRefresh(id: id)) {
            var cache = $0.cache.invalidate(self.date)
            guard let (inFlight, token) = cache.request(self.date) else {
                XCTFail("Expected a pull request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(day: initialDay, activity: .refreshing(requestDate: self.date, token: token))
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
    }

    private func settleReceived(
        _ store: TestStoreOf<DiaryEntries>,
        date: LocalDiaryDate,
        token: DiaryEntries.Token,
        day: DiaryDaySnapshot,
        viaReceive: Bool = true,
    ) async {
        let action = DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: token, day: day,
        )
        let assertState: (inout DiaryEntries.State) -> Void = {
            $0.completedFetchCount += 1
            $0.cache = $0.cache.settling(date, token: token, result: .success(day)) ?? $0.cache
            $0.phase = .loaded(day: day, activity: .settled)
            $0.knownPrefs = day.prefs
        }
        // Tests with a live fetch effect must receive its action; tests that
        // constructed the in-flight state directly have no effect outstanding
        // and must send the completion instead.
        if viaReceive {
            await store.receive(action, assert: assertState)
        } else {
            await store.send(action, assert: assertState)
        }
    }

    private func waitUntilFinished(_ finished: LockIsolated<Bool>, yields: Int = 200) async {
        for _ in 0 ..< yields where !finished.value {
            await Task.yield()
        }
    }

    func testPullRefreshStaysPendingThroughStaleGenerationAndDateCompletions() async {
        let initialDay = day(date, logs: [log(amount: "150")])
        let freshDay = day(date, logs: [log(amount: "200")])
        var cache = DiaryEntries.Cache().seed(date, value: initialDay).invalidate(date)
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected a pull-refresh request token")
        }
        cache = inFlight
        let store = makeStore(
            phase: .loaded(day: initialDay, activity: .refreshing(requestDate: date, token: token)),
            cache: cache,
        )

        await store.send(.diaryReceived(generation: generation + 1, requestDate: date, token: token, day: freshDay))
        await store.send(.diaryFailed(generation: generation, requestDate: otherDate, token: token, error: .cancelled))
        XCTAssertEqual(store.state.completedFetchCount, 0)
        XCTAssertEqual(
            store.state.phase,
            .loaded(day: initialDay, activity: .refreshing(requestDate: date, token: token)),
        )
        guard case let .inFlight(active) = store.state.cache.entry(for: date) else {
            return XCTFail("Stale completions must not release the in-flight pull")
        }
        XCTAssertEqual(active, token)

        await settleReceived(store, date: date, token: token, day: freshDay, viaReceive: false)
        XCTAssertEqual(store.state.completedFetchCount, 1)
    }

    func testDateChangeDropsStalePullCompletionAndKeepsNewDatePending() async {
        let initialDay = day(date, logs: [log(amount: "150")])
        let otherDay = day(otherDate, logs: [log(amount: "50")])
        var cache = DiaryEntries.Cache().seed(date, value: initialDay).invalidate(date).invalidate(otherDate)
        guard let (oldInFlight, oldToken) = cache.request(date) else {
            return XCTFail("Expected a token for the superseded pull")
        }
        cache = oldInFlight
        var changed = cache.invalidate(date)
        guard let (newInFlight, newToken) = changed.request(otherDate) else {
            return XCTFail("Expected a token for the newly selected date")
        }
        changed = newInFlight
        let store = makeStore(
            phase: .loaded(
                day: initialDay,
                activity: .changingDate(from: date, requestDate: otherDate, token: newToken),
            ),
            cache: changed,
        )

        await store.send(.diaryReceived(generation: generation, requestDate: date, token: oldToken, day: initialDay))
        await store.send(.diaryFailed(generation: generation, requestDate: date, token: oldToken, error: .cancelled))
        XCTAssertEqual(store.state.completedFetchCount, 0)
        XCTAssertEqual(
            store.state.phase,
            .loaded(day: initialDay, activity: .changingDate(from: date, requestDate: otherDate, token: newToken)),
        )

        await settleReceived(store, date: otherDate, token: newToken, day: otherDay, viaReceive: false)
        XCTAssertEqual(store.state.completedFetchCount, 1)
    }

    func testCanceledObserverDoesNotCancelValidPullRead() async {
        let pullID = UUID()
        DiaryRefreshWaiter.shared.register(id: pullID)
        let initialDay = day(date, logs: [log(amount: "150")])
        let freshDay = day(date, logs: [log(amount: "200")])
        let fetch = ControlledPullFetch()
        let store = makeStore(
            phase: .loaded(day: initialDay, activity: .settled),
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
            client: DiaryEntries.Client(fetchDay: { _, _ in try await fetch.fetch() }),
        )

        await sendPullRefresh(store, id: pullID, initialDay: initialDay)
        guard case let .inFlight(token) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected the pull's in-flight token")
        }

        let observer = Task { await DiaryRefreshWaiter.shared.wait(id: pullID) }
        await Task.yield()
        observer.cancel()

        await fetch.release(freshDay)
        await settleReceived(store, date: date, token: token, day: freshDay)
        await observer.value
        let wasCancelled = await fetch.wasCancelled()
        XCTAssertFalse(wasCancelled, "Cancelling the refreshable observer must not cancel the authoritative read")
        XCTAssertEqual(store.state.completedFetchCount, 1)
    }

    func testDateChangeSettlesStalePullWaiterWithoutSpillover() async {
        let staleID = UUID()
        let siblingID = UUID()
        DiaryRefreshWaiter.shared.register(id: staleID)
        DiaryRefreshWaiter.shared.register(id: siblingID)
        let initialDay = day(date, logs: [log(amount: "150")])
        let otherDay = day(otherDate, logs: [log(amount: "50")])
        let oldFetch = ControlledPullFetch()
        let newFetch = ControlledPullFetch()
        let store = makeStore(
            phase: .loaded(day: initialDay, activity: .settled),
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
            client: DiaryEntries.Client(fetchDay: { requestedDate, _ in
                if requestedDate == self.date {
                    return try await oldFetch.fetch()
                }
                return try await newFetch.fetch()
            }),
        )

        await sendPullRefresh(store, id: staleID, initialDay: initialDay)
        guard case .inFlight = store.state.cache.entry(for: date) else {
            return XCTFail("Expected the stale pull's token")
        }

        await store.send(.selectDate(otherDate)) {
            var cache = $0.cache.invalidate(self.date)
            guard let (inFlight, token) = cache.request(self.otherDate) else {
                XCTFail("Expected a token for the newly selected date")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: initialDay,
                activity: .changingDate(from: self.date, requestDate: self.otherDate, token: token),
            )
            $0.mutationNotice = nil
            $0.pendingMutationNotice = nil
        }
        guard case let .inFlight(newToken) = store.state.cache.entry(for: otherDate) else {
            return XCTFail("Expected the newly selected date's token")
        }

        let staleFinished = LockIsolated(false)
        let staleWaiter = Task {
            await DiaryRefreshWaiter.shared.wait(id: staleID)
            staleFinished.withValue { $0 = true }
        }
        await waitUntilFinished(staleFinished)
        XCTAssertTrue(staleFinished.value, "A cancelled stale pull must settle its waiter")

        let siblingFinished = LockIsolated(false)
        let siblingWaiter = Task {
            await DiaryRefreshWaiter.shared.wait(id: siblingID)
            siblingFinished.withValue { $0 = true }
        }
        await waitUntilFinished(siblingFinished, yields: 50)
        XCTAssertFalse(siblingFinished.value, "Settling the stale pull must not settle an unrelated waiter")
        DiaryRefreshWaiter.shared.settle(id: siblingID)
        await waitUntilFinished(siblingFinished)
        XCTAssertTrue(siblingFinished.value)
        staleWaiter.cancel()
        siblingWaiter.cancel()

        // The cancelled stale read resumes with CancellationError from the
        // fixture, so no success action is outstanding for it. The new date's
        // read is still live and must settle normally.
        await newFetch.release(otherDay)
        await settleReceived(store, date: otherDate, token: newToken, day: otherDay)
        await store.finish()
    }

    func testSessionExpirySettlesPullWaiterAndDropsPreResetCompletion() async {
        let pullID = UUID()
        DiaryRefreshWaiter.shared.register(id: pullID)
        let initialDay = day(date, logs: [log(amount: "150")])
        let staleDay = day(date, logs: [log(id: "stale", amount: "999")])
        let fetch = ControlledPullFetch()
        let store = makeStore(
            phase: .loaded(day: initialDay, activity: .settled),
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
            client: DiaryEntries.Client(fetchDay: { _, _ in try await fetch.fetch() }),
        )

        await sendPullRefresh(store, id: pullID, initialDay: initialDay)
        guard case let .inFlight(token) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected the pull's token")
        }
        await store.send(.expireSession) {
            $0.cache = $0.cache.reset()
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
            $0.mutationNotice = nil
            $0.phase = .sessionExpired(requestDate: self.date)
        }

        let finished = LockIsolated(false)
        let waiter = Task {
            await DiaryRefreshWaiter.shared.wait(id: pullID)
            finished.withValue { $0 = true }
        }
        await waitUntilFinished(finished)
        XCTAssertTrue(finished.value, "Session teardown must release the pull waiter")
        waiter.cancel()

        // A completion from before the reset must not resurrect the day.
        await store.send(.diaryReceived(generation: generation, requestDate: date, token: token, day: staleDay))
        XCTAssertEqual(store.state.completedFetchCount, 0)
        XCTAssertEqual(store.state.phase, .sessionExpired(requestDate: date))

        // The cancelled read resumes with CancellationError from the fixture,
        // leaving no parked continuation or outstanding action.
        await store.finish()
    }
}

/// A fetch that parks until released and records whether the caller was
/// cancelled, so observer cancellation can be distinguished from domain
/// cancellation of the read effect.
private actor ControlledPullFetch {
    private var waiters: [Int: CheckedContinuation<DiaryDaySnapshot, Error>] = [:]
    private var nextIndex = 0
    private var isOpen = false
    private var releasedDay: DiaryDaySnapshot?
    private var cancellationObserved = false

    func fetch() async throws -> DiaryDaySnapshot {
        let index = nextIndex
        nextIndex += 1
        return try await withTaskCancellationHandler {
            if isOpen, let releasedDay {
                return releasedDay
            }
            return try await withCheckedThrowingContinuation { continuation in
                waiters[index] = continuation
                if cancellationObserved {
                    waiters[index] = nil
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { await self.cancelAll() }
        }
    }

    func release(_ day: DiaryDaySnapshot) {
        isOpen = true
        releasedDay = day
        let pending = waiters.values
        waiters.removeAll()
        pending.forEach { $0.resume(returning: day) }
    }

    func cancelAll() {
        cancellationObserved = true
        let pending = waiters.values
        waiters.removeAll()
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }

    func wasCancelled() -> Bool {
        cancellationObserved
    }
}
