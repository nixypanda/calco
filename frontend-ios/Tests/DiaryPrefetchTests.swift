@testable import CalCo
import ComposableArchitecture
import XCTest

/// Pins T6b neighbour prefetching: the C9 trigger, the target window, token
/// bookkeeping, cancellation on navigation/mutation/expiry, and the failure and
/// 401 backoff rules.
@MainActor
final class DiaryPrefetchTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let middle = LocalDiaryDate(year: 2026, month: 11, day: 15)
    private let prev = LocalDiaryDate(year: 2026, month: 11, day: 14)
    private let next = LocalDiaryDate(year: 2026, month: 11, day: 16)
    private let far = LocalDiaryDate(year: 2026, month: 11, day: 12)
    private let generation: UInt64 = 42

    private func day(_ date: LocalDiaryDate, prefs: DiaryPrefs = DiaryPrefs()) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date,
            goal: DiaryGoalTargets(
                calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70,
            ),
            prefs: prefs,
        )
    }

    private func log(_ id: String) -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: .breakfast,
            title: id,
            calories: 100,
            proteinG: 1,
            carbsG: 20,
            fatG: 0.5,
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
    }

    private func withPrefs(_ day: DiaryDaySnapshot, _ prefs: DiaryPrefs) -> DiaryDaySnapshot {
        DiaryDaySnapshot(date: day.date, logs: day.logs, goal: day.goal, prefs: prefs)
    }

    /// A loaded, settled middle day with `middle` already cached.
    private func loadedMiddleState(
        cache: DiaryEntries.Cache,
        knownPrefs: DiaryPrefs? = nil,
        savedLogOverrides: [LocalDiaryDate: [String: DiaryLog]] = [:],
        deletedIDs: [LocalDiaryDate: Set<String>] = [:],
    ) -> DiaryEntries.State {
        DiaryEntries.State(
            today: today,
            phase: .loaded(day: day(middle), activity: .settled),
            sessionGeneration: generation,
            cache: cache,
            savedLogOverrides: savedLogOverrides,
            deletedIDs: deletedIDs,
            knownPrefs: knownPrefs,
        )
    }

    private func makeStore(
        _ state: DiaryEntries.State,
        fetch: DayFetchStub,
        prefetch: Bool = true,
    ) -> TestStoreOf<DiaryEntries> {
        TestStore(initialState: state) {
            DiaryEntries()
        } withDependencies: {
            $0.diaryClient = fetch.client()
            $0.diaryPrefetch = DiaryPrefetch(isEnabled: prefetch)
        }
    }

    private func inFlightToken(_ cache: DiaryEntries.Cache, _ date: LocalDiaryDate) -> DiaryEntries.Token? {
        guard case let .inFlight(token) = cache.entry(for: date) else { return nil }
        return token
    }

    private func callIndex(_ fetch: DayFetchStub, _ date: LocalDiaryDate) async -> Int? {
        let calls = await fetch.calls
        return calls.firstIndex { $0.date == date }
    }

    /// The newest read for a date; used when an earlier read for the same date
    /// was cancelled (e.g. a prefetch retired by a swipe or a retry).
    private func lastCallIndex(_ fetch: DayFetchStub, _ date: LocalDiaryDate) async -> Int? {
        let calls = await fetch.calls
        return calls.lastIndex { $0.date == date }
    }

    /// Cancellation runs from the task's handler, so wait for it to land.
    private func waitUntilCancelled(
        _ fetch: DayFetchStub,
        _ dates: [LocalDiaryDate],
        file: StaticString = #filePath,
        line: UInt = #line,
    ) async {
        for _ in 0 ..< 1000 {
            let calls = await fetch.calls
            var allCancelled = true
            for date in dates {
                guard let index = calls.firstIndex(where: { $0.date == date }) else {
                    allCancelled = false
                    break
                }
                let cancelled = await fetch.wasCancelled(index)
                if !cancelled {
                    allCancelled = false
                    break
                }
            }
            if allCancelled {
                return
            }
            await Task.yield()
        }
        XCTFail("Timed out waiting for prefetch cancellation", file: file, line: line)
    }

    // MARK: - P1-P4: trigger and targets

    func testP1SettlePrefetchesBothNeighboursOnce() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .idle(requestDate: middle),
                sessionGeneration: generation,
            ),
            fetch: fetch,
        )

        await store.send(.loadIfNeeded) {
            guard let (cache, token) = $0.cache.request(self.middle) else {
                return XCTFail("Expected the authoritative request token")
            }
            $0.cache = cache
            $0.phase = .initialLoading(requestDate: self.middle, token: token)
        }
        guard let authoritative = inFlightToken(store.state.cache, middle) else {
            return XCTFail("Expected the authoritative read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: middleDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: middle, token: authoritative, day: middleDay,
        )) {
            $0.cache = $0.cache.settling(
                self.middle, token: authoritative, result: .success(middleDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: middleDay, activity: .settled)
            $0.knownPrefs = middleDay.prefs
            $0.completedFetchCount = 1
        }
        let settled = store.state

        await store.receive(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(3)
        let calls = await fetch.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(Set(calls.dropFirst().map(\.date)), Set([prev, next]))
        XCTAssertEqual(calls.dropFirst().map(\.generation), [generation, generation])
        XCTAssertEqual(store.state.phase, settled.phase)
        XCTAssertEqual(store.state.completedFetchCount, settled.completedFetchCount)
        XCTAssertEqual(store.state.mutationNotice, settled.mutationNotice)
        XCTAssertEqual(store.state.pendingGoalOverride, settled.pendingGoalOverride)
        XCTAssertEqual(store.state.pendingPrefsOverride, settled.pendingPrefsOverride)

        guard let prevIndex = await callIndex(fetch, prev) else {
            return XCTFail("Expected the previous neighbour read")
        }
        await fetch.resolve(prevIndex, with: day(prev))
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: day(prev))) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.settling(
                self.prev, token: prevToken, result: .success(self.day(self.prev)),
            ) ?? $0.cache
        }
        guard let nextIndex = await callIndex(fetch, next) else {
            return XCTFail("Expected the next neighbour read")
        }
        await fetch.resolve(nextIndex, with: day(next))
        await store.receive(.prefetchReceived(date: next, token: nextToken, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next, token: nextToken, result: .success(self.day(self.next)),
            ) ?? $0.cache
        }
        XCTAssertEqual(try? store.state.cache.cached(prev)?.get(), day(prev))
        XCTAssertEqual(try? store.state.cache.cached(next)?.get(), day(next))
    }

    func testP2InitialLoadPrefetchesPreviousDay() async {
        let fetch = DayFetchStub()
        let todayDay = day(today)
        let yesterday = today.addingDays(-1)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .idle(requestDate: today),
                sessionGeneration: generation,
            ),
            fetch: fetch,
        )

        await store.send(.loadIfNeeded) {
            guard let (cache, token) = $0.cache.request(self.today) else {
                return XCTFail("Expected the authoritative request token")
            }
            $0.cache = cache
            $0.phase = .initialLoading(requestDate: self.today, token: token)
        }
        guard let authoritative = inFlightToken(store.state.cache, today) else {
            return XCTFail("Expected the authoritative read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: todayDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: today, token: authoritative, day: todayDay,
        )) {
            $0.cache = $0.cache.settling(
                self.today, token: authoritative, result: .success(todayDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: todayDay, activity: .settled)
            $0.knownPrefs = todayDay.prefs
            $0.completedFetchCount = 1
        }

        await store.receive(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(yesterday) else {
                return XCTFail("Expected the previous-day token")
            }
            $0.cache = cache
            $0.prefetching = [yesterday: token]
        }
        guard let prefetchToken = store.state.prefetching[yesterday] else {
            return XCTFail("Expected the previous-day prefetch to be tracked")
        }
        await fetch.waitForCalls(2)
        let calls = await fetch.calls
        XCTAssertEqual(calls.map(\.date), [today, yesterday])
        XCTAssertFalse(calls.contains { $0.date == self.today.addingDays(1) })
        await fetch.resolve(1, with: day(yesterday))
        await store.receive(.prefetchReceived(date: yesterday, token: prefetchToken, day: day(yesterday))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                yesterday, token: prefetchToken, result: .success(self.day(yesterday)),
            ) ?? $0.cache
        }
    }

    func testP3ClampsAtToday() async {
        let fetch = DayFetchStub()
        let farDay = day(far)
        let todayDay = day(today)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .loaded(day: farDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(far, value: farDay),
            ),
            fetch: fetch,
        )

        await store.send(.selectDate(today.addingDays(2))) {
            var cache = $0.cache.invalidateWhere {
                ![
                    self.today.addingDays(-1),
                    self.today,
                    self.today.addingDays(1),
                ].contains($0)
            }
            guard let (inFlight, token) = cache.request(self.today) else {
                return XCTFail("Expected the clamped request token")
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: farDay,
                activity: .changingDate(from: self.far, requestDate: self.today, token: token),
            )
            $0.mutationNotice = nil
            $0.pendingMutationNotice = nil
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertEqual(store.state.cache.entry(for: far), .notRequested)
        guard let authoritative = inFlightToken(store.state.cache, today) else {
            return XCTFail("Expected the clamped read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: todayDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: today, token: authoritative, day: todayDay,
        )) {
            $0.cache = $0.cache.settling(
                self.today, token: authoritative, result: .success(todayDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: todayDay, activity: .settled)
            $0.knownPrefs = todayDay.prefs
            $0.completedFetchCount = 1
        }

        let yesterday = today.addingDays(-1)
        await store.receive(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(yesterday) else {
                return XCTFail("Expected the previous-day token")
            }
            $0.cache = cache
            $0.prefetching = [yesterday: token]
        }
        await fetch.waitForCalls(2)
        let calls = await fetch.calls
        XCTAssertEqual(Set(calls.map(\.date)), Set([today, yesterday]))
        XCTAssertFalse(calls.contains { $0.date == self.today.addingDays(1) })
        guard let prefetchToken = store.state.prefetching[yesterday] else {
            return XCTFail("Expected the previous-day prefetch to be tracked")
        }
        await fetch.resolve(1, with: day(yesterday))
        await store.receive(.prefetchReceived(date: yesterday, token: prefetchToken, day: day(yesterday))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                yesterday, token: prefetchToken, result: .success(self.day(yesterday)),
            ) ?? $0.cache
        }
    }

    func testP4ForwardNeighbourAtYesterday() async {
        let fetch = DayFetchStub()
        let yesterday = today.addingDays(-1)
        let yesterdayDay = day(yesterday)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .idle(requestDate: yesterday),
                sessionGeneration: generation,
            ),
            fetch: fetch,
        )

        await store.send(.loadIfNeeded) {
            guard let (cache, token) = $0.cache.request(yesterday) else {
                return XCTFail("Expected the authoritative request token")
            }
            $0.cache = cache
            $0.phase = .initialLoading(requestDate: yesterday, token: token)
        }
        guard let authoritative = inFlightToken(store.state.cache, yesterday) else {
            return XCTFail("Expected the authoritative read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: yesterdayDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: yesterday, token: authoritative, day: yesterdayDay,
        )) {
            $0.cache = $0.cache.settling(
                yesterday, token: authoritative, result: .success(yesterdayDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: yesterdayDay, activity: .settled)
            $0.knownPrefs = yesterdayDay.prefs
            $0.completedFetchCount = 1
        }

        await store.receive(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(yesterday.addingDays(-1)) else {
                return XCTFail("Expected the backward neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.today) else {
                return XCTFail("Expected the forward neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [yesterday.addingDays(-1): prevToken, self.today: nextToken]
        }
        await fetch.waitForCalls(3)
        let calls = await fetch.calls
        XCTAssertEqual(Set(calls.map(\.date)), Set([yesterday, yesterday.addingDays(-1), today]))
        guard let prefetchToken = store.state.prefetching[today],
              let backToken = store.state.prefetching[yesterday.addingDays(-1)]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        guard let backIndex = await callIndex(fetch, yesterday.addingDays(-1)),
              let forwardIndex = await callIndex(fetch, today)
        else {
            return XCTFail("Expected both neighbour reads")
        }
        await fetch.resolve(backIndex, with: day(yesterday.addingDays(-1)))
        await store.receive(.prefetchReceived(
            date: yesterday.addingDays(-1), token: backToken, day: day(yesterday.addingDays(-1)),
        )) {
            $0.prefetching = [self.today: prefetchToken]
            $0.cache = $0.cache.settling(
                yesterday.addingDays(-1), token: backToken,
                result: .success(self.day(yesterday.addingDays(-1))),
            ) ?? $0.cache
        }
        await fetch.resolve(forwardIndex, with: day(today))
        await store.receive(.prefetchReceived(date: today, token: prefetchToken, day: day(today))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.today, token: prefetchToken, result: .success(self.day(self.today)),
            ) ?? $0.cache
        }
    }

    // MARK: - P5: skips settled and dirty targets

    func testP5aSkipsSettledNeighbour() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache()
                    .seed(middle, value: day(middle))
                    .seed(prev, value: day(prev)),
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.next: token]
        }
        guard let token = store.state.prefetching[next] else {
            return XCTFail("Expected the next neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)
        let calls = await fetch.calls
        XCTAssertEqual(calls.map(\.date), [next])
        await fetch.resolve(0, with: day(next))
        await store.receive(.prefetchReceived(date: next, token: token, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next, token: token, result: .success(self.day(self.next)),
            ) ?? $0.cache
        }
    }

    func testP5bSkipsNeighbourWithSavedLogOverride() async {
        let fetch = DayFetchStub()
        let saved = log("saved-1")
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: day(middle)),
                savedLogOverrides: [prev: [saved.id: saved]],
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.next: token]
        }
        guard let token = store.state.prefetching[next] else {
            return XCTFail("Expected the next neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)
        let calls = await fetch.calls
        XCTAssertEqual(calls.map(\.date), [next])
        await fetch.resolve(0, with: day(next))
        await store.receive(.prefetchReceived(date: next, token: token, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next, token: token, result: .success(self.day(self.next)),
            ) ?? $0.cache
        }
    }

    func testP5cSkipsNeighbourWithDeletedID() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: day(middle)),
                deletedIDs: [next: ["deleted-1"]],
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let token = store.state.prefetching[prev] else {
            return XCTFail("Expected the previous neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)
        let calls = await fetch.calls
        XCTAssertEqual(calls.map(\.date), [prev])
        await fetch.resolve(0, with: day(prev))
        await store.receive(.prefetchReceived(date: prev, token: token, day: day(prev))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.prev, token: token, result: .success(self.day(self.prev)),
            ) ?? $0.cache
        }
    }

    // MARK: - P6-P7: failure and 401

    func testP6FailureIsSilentAndReleasesItsToken() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(2)
        let before = store.state
        guard let prevIndex = await callIndex(fetch, prev) else {
            return XCTFail("Expected the previous neighbour read")
        }
        await fetch.fail(prevIndex, with: DiaryServiceError.server("boom"))
        await store.receive(.prefetchFailed(date: prev, token: prevToken, error: .server("boom"))) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.invalidate(self.prev)
        }
        XCTAssertFalse(store.state.prefetchBackoff)
        XCTAssertEqual(store.state.phase, before.phase)
        XCTAssertEqual(store.state.completedFetchCount, before.completedFetchCount)
        XCTAssertEqual(store.state.mutationNotice, before.mutationNotice)
        let callsAfterFailure = await fetch.calls
        XCTAssertEqual(callsAfterFailure.count, 2, "A failed prefetch must not retry itself")

        guard let nextIndex = await callIndex(fetch, next) else {
            return XCTFail("Expected the next neighbour read")
        }
        await fetch.resolve(nextIndex, with: day(next))
        await store.receive(.prefetchReceived(date: next, token: nextToken, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next, token: nextToken, result: .success(self.day(self.next)),
            ) ?? $0.cache
        }
    }

    private func startMiddlePrefetchesAndFailPrevWith401(
        fetch: DayFetchStub,
        store: TestStoreOf<DiaryEntries>,
    ) async -> (prevToken: DiaryEntries.Token, nextToken: DiaryEntries.Token)? {
        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            XCTFail("Both neighbour prefetches must be tracked")
            return nil
        }
        await fetch.waitForCalls(2)
        guard let nextIndex = await callIndex(fetch, next) else {
            XCTFail("Expected the next neighbour read")
            return nil
        }
        await fetch.resolve(nextIndex, with: day(next))
        await store.receive(.prefetchReceived(date: next, token: nextToken, day: day(next))) {
            $0.prefetching = [self.prev: prevToken]
            $0.cache = $0.cache.settling(
                self.next, token: nextToken, result: .success(self.day(self.next)),
            ) ?? $0.cache
        }
        guard let prevIndex = await callIndex(fetch, prev) else {
            XCTFail("Expected the previous neighbour read")
            return nil
        }
        await fetch.fail(prevIndex, with: DiaryServiceError.unauthorized)
        await store.receive(.prefetchFailed(date: prev, token: prevToken, error: .unauthorized)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.invalidate(self.prev)
            $0.prefetchBackoff = true
        }
        return (prevToken, nextToken)
    }

    func testP7UnauthorizedPrefetchBacksOffWithoutExpiringSession() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        let started = await startMiddlePrefetchesAndFailPrevWith401(fetch: fetch, store: store)
        guard started != nil else { return }
        XCTAssertTrue(store.state.prefetchBackoff)
        XCTAssertEqual(store.state.cache.entry(for: prev), .notRequested)
        XCTAssertEqual(store.state.phase, .loaded(day: middleDay, activity: .settled))

        // Backoff blocks new prefetches until an authoritative read succeeds.
        let callsAfter401 = await fetch.calls
        await store.send(.prefetchNeighbours)
        let callsWhileBackedOff = await fetch.calls
        XCTAssertEqual(callsWhileBackedOff.count, callsAfter401.count)

        // A refresh settles from .refreshing, so it clears backoff without
        // retriggering the prefetch in the same turn.
        await store.send(.refresh) {
            guard let (inFlight, token) = $0.cache.invalidate(self.middle).request(self.middle) else {
                return XCTFail("Expected the refresh token")
            }
            $0.cache = inFlight
            $0.phase = .loaded(
                day: middleDay,
                activity: .refreshing(requestDate: self.middle, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        guard let refreshToken = inFlightToken(store.state.cache, middle) else {
            return XCTFail("Expected the refresh to be in flight")
        }
        await fetch.waitForCalls(3)
        guard let refreshIndex = await lastCallIndex(fetch, middle) else {
            return XCTFail("Expected the refresh read")
        }
        await fetch.resolve(refreshIndex, with: middleDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: middle, token: refreshToken, day: middleDay,
        )) {
            $0.cache = $0.cache.settling(
                self.middle, token: refreshToken, result: .success(middleDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: middleDay, activity: .settled)
            $0.knownPrefs = middleDay.prefs
            $0.completedFetchCount = 1
            $0.prefetchBackoff = false
        }
        XCTAssertFalse(store.state.prefetchBackoff)

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the retried previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let retriedToken = store.state.prefetching[prev] else {
            return XCTFail("Expected the retried prefetch to be tracked")
        }
        await fetch.waitForCalls(4)
        guard let retriedIndex = await lastCallIndex(fetch, prev) else {
            return XCTFail("Expected the retried previous neighbour read")
        }
        await fetch.resolve(retriedIndex, with: day(prev))
        await store.receive(.prefetchReceived(date: prev, token: retriedToken, day: day(prev))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.prev, token: retriedToken, result: .success(self.day(self.prev)),
            ) ?? $0.cache
        }
    }

    // MARK: - P8: swipe onto an in-flight prefetched date

    func testP8SwipeOntoInFlightPrefetchedDateDoesNotWedge() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let nextDay = day(next)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        await fetch.waitForCalls(2)

        await store.send(.selectDate(next)) {
            var cache = $0.cache
                .invalidate(self.next)
                .invalidate(self.prev)
                .invalidateWhere {
                    ![
                        self.next.addingDays(-1),
                        self.next,
                        self.next.addingDays(1),
                    ].contains($0)
                }
            guard let (inFlight, token) = cache.request(self.next) else {
                return XCTFail("Expected the authoritative next-day token")
            }
            cache = inFlight
            $0.cache = cache
            $0.prefetching = [:]
            $0.phase = .loaded(
                day: middleDay,
                activity: .changingDate(
                    from: self.middle, requestDate: self.next, token: token,
                ),
            )
            $0.mutationNotice = nil
            $0.pendingMutationNotice = nil
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertTrue(store.state.prefetching.isEmpty)
        await waitUntilCancelled(fetch, [prev, next])

        guard let authoritative = inFlightToken(store.state.cache, next) else {
            return XCTFail("The authoritative read must own the entry after the swipe")
        }
        await fetch.waitForCalls(3)
        guard let nextIndex = await lastCallIndex(fetch, next) else {
            return XCTFail("Expected the authoritative next-day read")
        }
        let callsBefore = await fetch.calls
        XCTAssertEqual(callsBefore.count, 3, "The swipe must start exactly one new read")
        await fetch.resolve(nextIndex, with: nextDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: next, token: authoritative, day: nextDay,
        )) {
            $0.cache = $0.cache.settling(
                self.next, token: authoritative, result: .success(nextDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: nextDay, activity: .settled)
            $0.knownPrefs = nextDay.prefs
            $0.completedFetchCount = 1
        }

        await store.receive(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.next.addingDays(1)) else {
                return XCTFail("Expected the forward neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.next.addingDays(1): token]
        }
        guard let forwardToken = store.state.prefetching[next.addingDays(1)] else {
            return XCTFail("Expected the forward neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(4)
        guard let forwardIndex = await callIndex(fetch, next.addingDays(1)) else {
            return XCTFail("Expected the forward neighbour read")
        }
        await fetch.resolve(forwardIndex, with: day(next.addingDays(1)))
        await store.receive(.prefetchReceived(
            date: next.addingDays(1), token: forwardToken, day: day(next.addingDays(1)),
        )) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next.addingDays(1), token: forwardToken,
                result: .success(self.day(self.next.addingDays(1))),
            ) ?? $0.cache
        }
        await store.finish()
    }

    func testP8bSwipeAfterPrefetchCompletionShowsCachedTargetThenRevalidates() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let nextDay = day(next)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let nextToken = store.state.prefetching[next],
              let prevToken = store.state.prefetching[prev]
        else {
            return XCTFail("Expected both neighbour prefetches to be tracked")
        }
        await fetch.waitForCalls(2)
        guard let nextPrefetchIndex = await callIndex(fetch, next) else {
            return XCTFail("Expected the next neighbour read")
        }
        await fetch.resolve(nextPrefetchIndex, with: nextDay)
        await store.receive(.prefetchReceived(date: next, token: nextToken, day: nextDay)) {
            $0.prefetching = [self.prev: prevToken]
            $0.cache = $0.cache.settling(
                self.next, token: nextToken, result: .success(nextDay),
            ) ?? $0.cache
        }

        await store.send(.selectDate(next)) {
            var cache = $0.cache.invalidate(self.prev)
            cache = cache.invalidateWhere {
                ![
                    self.next.addingDays(-1), self.next, self.next.addingDays(1),
                ].contains($0)
            }
            cache = cache.invalidate(self.next)
            guard let (inFlight, token) = cache.request(self.next) else {
                return XCTFail("Expected the authoritative next-day token")
            }
            $0.cache = inFlight
            $0.prefetching = [:]
            $0.phase = .loaded(
                day: nextDay,
                activity: .changingDate(from: self.middle, requestDate: self.next, token: token),
            )
            $0.mutationNotice = nil
            $0.pendingMutationNotice = nil
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        // The cached target is shown immediately, then revalidated.
        if case let .loaded(day, activity) = store.state.phase {
            XCTAssertEqual(day, nextDay)
            guard case .changingDate = activity else {
                return XCTFail("Expected changingDate while revalidating")
            }
        } else {
            XCTFail("Expected a loaded page during revalidation")
        }
        guard let authoritative = inFlightToken(store.state.cache, next) else {
            return XCTFail("The authoritative read must own the entry after the swipe")
        }
        await fetch.waitForCalls(3)
        guard let nextIndex = await lastCallIndex(fetch, next) else {
            return XCTFail("Expected the authoritative next-day read")
        }
        await fetch.resolve(nextIndex, with: nextDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: next, token: authoritative, day: nextDay,
        )) {
            $0.cache = $0.cache.settling(
                self.next, token: authoritative, result: .success(nextDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: nextDay, activity: .settled)
            $0.knownPrefs = nextDay.prefs
            $0.completedFetchCount = 1
        }
        // The settle prefetches for the next day; let it finish silently since
        // P8 already covers that bookkeeping.
        store.exhaustivity = .off
        await fetch.waitForCalls(4)
        await fetch.resolve(3, with: day(next.addingDays(1)))
        await store.finish()
    }

    // MARK: - P9: mutation invalidates the neighbour

    func testP9MutationInvalidatesNeighbourAndRejectsLateCompletion() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let saved = log("saved-1")
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(2)

        await store.send(.invalidateCachedDay(generation: generation, date: prev)) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.invalidate(self.prev)
        }
        await waitUntilCancelled(fetch, [prev])

        await store.send(.applySavedLog(
            generation: generation, log: saved, replacingID: "missing", onDate: prev,
        )) {
            $0.savedLogOverrides[self.prev] = [saved.id: saved]
        }
        let beforeLate = store.state
        await store.send(.prefetchReceived(date: prev, token: prevToken, day: day(prev)))
        XCTAssertEqual(store.state.cache.entry(for: prev), .notRequested)
        XCTAssertNil(store.state.cache.cached(prev))
        XCTAssertEqual(store.state.savedLogOverrides[prev], [saved.id: saved])
        XCTAssertEqual(store.state.phase, beforeLate.phase)

        guard let nextIndex = await callIndex(fetch, next) else {
            return XCTFail("Expected the next neighbour read")
        }
        await fetch.resolve(nextIndex, with: day(next))
        await store.receive(.prefetchReceived(date: next, token: nextToken, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next, token: nextToken, result: .success(self.day(self.next)),
            ) ?? $0.cache
        }
    }

    /// Added after the mutation proof: P9 invalidates the day first, so it
    /// cannot see `applySavedLog`/`applyDeletedLog` retiring an in-flight
    /// prefetch on their own date.
    func testP9bMutationRetiresThatDatesPrefetch() async {
        let fetch = DayFetchStub()
        let saved = log("saved-1")
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(2)

        await store.send(.applySavedLog(
            generation: generation, log: saved, replacingID: "missing", onDate: prev,
        )) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.invalidate(self.prev)
            $0.savedLogOverrides[self.prev] = [saved.id: saved]
        }
        await store.send(.applyDeletedLog(generation: generation, id: "gone-1", onDate: next)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.invalidate(self.next)
            $0.deletedIDs[self.next] = ["gone-1"]
        }
        await waitUntilCancelled(fetch, [prev, next])

        await store.send(.prefetchReceived(date: prev, token: prevToken, day: day(prev)))
        await store.send(.prefetchReceived(date: next, token: nextToken, day: day(next)))
        XCTAssertEqual(store.state.cache.entry(for: prev), .notRequested)
        XCTAssertEqual(store.state.cache.entry(for: next), .notRequested)
        XCTAssertNil(store.state.cache.cached(prev))
        XCTAssertNil(store.state.cache.cached(next))
        XCTAssertEqual(store.state.savedLogOverrides[prev], [saved.id: saved])
        XCTAssertEqual(store.state.deletedIDs[next], ["gone-1"])
        await store.finish()
    }

    // MARK: - P10: preferences save during prefetch

    func testP10aPrefsSaveDuringPrefetchUsesKnownPrefs() async {
        let fetch = DayFetchStub()
        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: middleDay).seed(next, value: day(next)),
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let prevToken = store.state.prefetching[prev] else {
            return XCTFail("Expected the previous neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)

        await store.send(.applySavedPreferences(generation: generation, prefs: lunchOnly)) {
            $0.knownPrefs = lunchOnly
            $0.phase = .loaded(day: self.withPrefs(middleDay, lunchOnly), activity: .settled)
            $0.cache = $0.cache.mapSettled { self.withPrefs($0, lunchOnly) }
        }
        let afterSave = store.state

        let fetched = day(prev)
        await fetch.resolve(0, with: fetched)
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: fetched)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.prev, token: prevToken,
                result: .success(self.withPrefs(fetched, lunchOnly)),
            ) ?? $0.cache
        }
        XCTAssertEqual(try? store.state.cache.cached(prev)?.get().prefs, lunchOnly)
        XCTAssertEqual(store.state.knownPrefs, lunchOnly)
        XCTAssertEqual(store.state.phase, afterSave.phase)
    }

    func testP10bPrefsSaveAfterPrefetchWritesThrough() async {
        let fetch = DayFetchStub()
        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: middleDay).seed(next, value: day(next)),
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let prevToken = store.state.prefetching[prev] else {
            return XCTFail("Expected the previous neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)
        let fetched = day(prev)
        await fetch.resolve(0, with: fetched)
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: fetched)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.prev, token: prevToken, result: .success(fetched),
            ) ?? $0.cache
        }

        await store.send(.applySavedPreferences(generation: generation, prefs: lunchOnly)) {
            $0.knownPrefs = lunchOnly
            $0.phase = .loaded(day: self.withPrefs(middleDay, lunchOnly), activity: .settled)
            $0.cache = $0.cache.mapSettled { self.withPrefs($0, lunchOnly) }
        }
        XCTAssertEqual(try? store.state.cache.cached(prev)?.get().prefs, lunchOnly)
        XCTAssertEqual(store.state.knownPrefs, lunchOnly)
        XCTAssertEqual(store.state.phase, .loaded(day: withPrefs(middleDay, lunchOnly), activity: .settled))
    }

    // MARK: - P11: disabled

    func testP11DisabledIssuesNoPrefetchAndDoesNotPrune() async {
        let fetch = DayFetchStub()
        let todayDay = day(today)
        let farDay = day(far)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .idle(requestDate: today),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(far, value: farDay),
            ),
            fetch: fetch,
            prefetch: false,
        )

        await store.send(.loadIfNeeded) {
            guard let (cache, token) = $0.cache.request(self.today) else {
                return XCTFail("Expected the authoritative request token")
            }
            $0.cache = cache
            $0.phase = .initialLoading(requestDate: self.today, token: token)
        }
        guard let authoritative = inFlightToken(store.state.cache, today) else {
            return XCTFail("Expected the authoritative read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: todayDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: today, token: authoritative, day: todayDay,
        )) {
            $0.cache = $0.cache.settling(
                self.today, token: authoritative, result: .success(todayDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: todayDay, activity: .settled)
            $0.knownPrefs = todayDay.prefs
            $0.completedFetchCount = 1
        }
        await store.finish()
        XCTAssertTrue(store.state.prefetching.isEmpty)
        let calls = await fetch.calls
        XCTAssertEqual(calls.map(\.date), [today])
        XCTAssertEqual(try? store.state.cache.cached(far)?.get(), farDay)
    }

    func testP11EnvironmentSwitchIsOffOnlyForExactlyZero() {
        XCTAssertFalse(DiaryPrefetch.isEnabled(environment: ["CALCO_DIARY_PREFETCH": "0"]))
        XCTAssertTrue(DiaryPrefetch.isEnabled(environment: [:]))
        XCTAssertTrue(DiaryPrefetch.isEnabled(environment: ["CALCO_DIARY_PREFETCH": "1"]))
    }

    // MARK: - P12: session expiry

    func testP12SessionExpiryCancelsAllPrefetches() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(2)
        guard let prevIndex = await callIndex(fetch, prev) else {
            return XCTFail("Expected the previous neighbour read")
        }
        // A prefetch 401 backs the switch off; expireSession must clear it.
        await fetch.fail(prevIndex, with: DiaryServiceError.unauthorized)
        await store.receive(.prefetchFailed(date: prev, token: prevToken, error: .unauthorized)) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.invalidate(self.prev)
            $0.prefetchBackoff = true
        }
        XCTAssertTrue(store.state.prefetchBackoff)

        await store.send(.expireSession) {
            $0.cache = $0.cache.reset()
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
            $0.mutationNotice = nil
            $0.knownPrefs = nil
            $0.phase = .sessionExpired(requestDate: self.middle)
            $0.prefetching = [:]
            $0.prefetchBackoff = false
        }
        await waitUntilCancelled(fetch, [next])
        XCTAssertFalse(store.state.prefetchBackoff)

        await store.send(.prefetchReceived(date: prev, token: prevToken, day: day(prev)))
        XCTAssertTrue(store.state.prefetching.isEmpty)
        XCTAssertEqual(store.state.cache.entry(for: prev), .notRequested)
        XCTAssertEqual(store.state.phase, .sessionExpired(requestDate: middle))
        await store.finish()
    }

    func testP22ForegroundMidnightRolloverRetiresPrefetchesInFlight() async {
        let fetch = DayFetchStub()
        let todayDay = day(today)
        let newToday = today.addingDays(1)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .loaded(day: todayDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(today, value: todayDay),
            ),
            fetch: fetch,
        )
        let oldNeighbour = today.addingDays(-1)
        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(oldNeighbour) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [oldNeighbour: token]
        }
        await fetch.waitForCalls(1)

        await store.send(.foregroundRefresh(newToday: newToday)) {
            $0.today = newToday
            $0.mutationNotice = nil
            var cache = $0.cache.invalidate(oldNeighbour)
            cache = cache.invalidateWhere {
                ![
                    newToday.addingDays(-1), newToday, newToday.addingDays(1),
                ].contains($0)
            }
            guard let (inFlight, token) = cache.request(newToday) else {
                return XCTFail("Expected the rollover read token")
            }
            $0.cache = inFlight
            $0.prefetching = [:]
            $0.phase = .initialLoading(requestDate: newToday, token: token)
        }
        await waitUntilCancelled(fetch, [oldNeighbour])
        guard let authoritative = inFlightToken(store.state.cache, newToday) else {
            return XCTFail("Expected the rollover read to be in flight")
        }
        await fetch.waitForCalls(2)
        guard let index = await lastCallIndex(fetch, newToday) else {
            return XCTFail("Expected the rollover read")
        }
        await fetch.resolve(index, with: day(newToday))
        await store.receive(.diaryReceived(
            generation: generation, requestDate: newToday, token: authoritative, day: day(newToday),
        )) {
            $0.cache = $0.cache.settling(
                newToday, token: authoritative, result: .success(self.day(newToday)),
            ) ?? $0.cache
            $0.phase = .loaded(day: self.day(newToday), activity: .settled)
            $0.knownPrefs = self.day(newToday).prefs
            $0.completedFetchCount = 1
        }
        // Today is already cached, so the settle prefetch has nothing to read.
        await store.receive(.prefetchNeighbours)
        await store.finish()
    }

    // MARK: - P13-P14: completion payload rules

    func testP13PrefetchDoesNotUpdateKnownPrefs() async {
        let fetch = DayFetchStub()
        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let dinnerOnly = DiaryPrefs(enabledSlots: [.dinner])
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: day(middle)).seed(next, value: day(next)),
                knownPrefs: lunchOnly,
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let prevToken = store.state.prefetching[prev] else {
            return XCTFail("Expected the previous neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)
        let fetched = day(prev, prefs: dinnerOnly)
        await fetch.resolve(0, with: fetched)
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: fetched)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.prev, token: prevToken,
                result: .success(self.withPrefs(fetched, lunchOnly)),
            ) ?? $0.cache
        }
        XCTAssertEqual(try? store.state.cache.cached(prev)?.get().prefs, lunchOnly)
        XCTAssertEqual(store.state.knownPrefs, lunchOnly)
    }

    func testP14MismatchedPayloadIsReleasedNotCached() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: day(middle)).seed(next, value: day(next)),
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let prevToken = store.state.prefetching[prev] else {
            return XCTFail("Expected the previous neighbour prefetch to be tracked")
        }
        let before = store.state
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: day(next))
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.invalidate(self.prev)
        }
        XCTAssertEqual(store.state.cache.entry(for: prev), .notRequested)
        XCTAssertNil(store.state.cache.cached(prev))
        XCTAssertEqual(store.state.phase, before.phase)
    }

    // MARK: - P15: prune

    func testP15PrunesCacheToSelectedWindowOnDateChange() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let nextDay = day(next)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .loaded(day: middleDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache()
                    .seed(middle.addingDays(-3), value: day(middle.addingDays(-3)))
                    .seed(middle.addingDays(3), value: day(middle.addingDays(3)))
                    .seed(middle, value: middleDay)
                    // The selected date itself is inside the window: its
                    // settled entry is what keeps a cached date change instant.
                    .seed(next, value: nextDay),
            ),
            fetch: fetch,
        )

        await store.send(.selectDate(next)) {
            var cache = $0.cache.invalidateWhere {
                ![
                    self.next.addingDays(-1),
                    self.next,
                    self.next.addingDays(1),
                ].contains($0)
            }
            cache = cache.invalidate(self.next)
            guard let (inFlight, token) = cache.request(self.next) else {
                return XCTFail("Expected the next-day request token")
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: nextDay,
                activity: .changingDate(from: self.middle, requestDate: self.next, token: token),
            )
            $0.mutationNotice = nil
            $0.pendingMutationNotice = nil
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertEqual(store.state.cache.entry(for: middle.addingDays(-3)), .notRequested)
        XCTAssertEqual(store.state.cache.entry(for: middle.addingDays(3)), .notRequested)
        XCTAssertEqual(try? store.state.cache.cached(middle)?.get(), middleDay)

        guard let authoritative = inFlightToken(store.state.cache, next) else {
            return XCTFail("Expected the next-day read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: nextDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: next, token: authoritative, day: nextDay,
        )) {
            $0.cache = $0.cache.settling(
                self.next, token: authoritative, result: .success(nextDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: nextDay, activity: .settled)
            $0.knownPrefs = nextDay.prefs
            $0.completedFetchCount = 1
        }

        await store.receive(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.next.addingDays(1)) else {
                return XCTFail("Expected the forward neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.next.addingDays(1): token]
        }
        guard let forwardToken = store.state.prefetching[next.addingDays(1)] else {
            return XCTFail("Expected the forward neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(2)
        await fetch.resolve(1, with: day(next.addingDays(1)))
        await store.receive(.prefetchReceived(
            date: next.addingDays(1), token: forwardToken, day: day(next.addingDays(1)),
        )) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next.addingDays(1), token: forwardToken,
                result: .success(self.day(self.next.addingDays(1))),
            ) ?? $0.cache
        }
        XCTAssertEqual(store.state.cache.entry(for: next), .settled(.success(nextDay)))
    }

    // MARK: - P16: pull refresh and retry do not prefetch

    func testP16aPullRefreshDoesNotPrefetch() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await store.send(.pullRefresh(id: UUID())) {
            guard let (inFlight, token) = $0.cache.invalidate(self.middle).request(self.middle) else {
                return XCTFail("Expected the pull request token")
            }
            $0.cache = inFlight
            $0.phase = .loaded(
                day: middleDay,
                activity: .refreshing(requestDate: self.middle, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        guard let token = inFlightToken(store.state.cache, middle) else {
            return XCTFail("Expected the pull read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: middleDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: middle, token: token, day: middleDay,
        )) {
            $0.cache = $0.cache.settling(
                self.middle, token: token, result: .success(middleDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: middleDay, activity: .settled)
            $0.knownPrefs = middleDay.prefs
            $0.completedFetchCount = 1
        }
        await store.finish()
        XCTAssertTrue(store.state.prefetching.isEmpty)
    }

    func testP16bRetryFromLoadedFailureDoesNotPrefetch() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        var scratch = DiaryEntries.Cache()
        guard let (_, failureToken) = scratch.request(middle) else {
            return XCTFail("Expected a scratch token")
        }
        scratch = scratch.invalidate(middle)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .loaded(
                    day: middleDay,
                    activity: .failure(requestDate: middle, token: failureToken, message: "offline"),
                ),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(middle, value: middleDay),
            ),
            fetch: fetch,
        )

        await store.send(.retry) {
            guard let (inFlight, token) = $0.cache.invalidate(self.middle).request(self.middle) else {
                return XCTFail("Expected the retry token")
            }
            $0.cache = inFlight
            $0.phase = .loaded(
                day: middleDay,
                activity: .refreshing(requestDate: self.middle, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        guard let token = inFlightToken(store.state.cache, middle) else {
            return XCTFail("Expected the retry read to be in flight")
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: middleDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: middle, token: token, day: middleDay,
        )) {
            $0.cache = $0.cache.settling(
                self.middle, token: token, result: .success(middleDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: middleDay, activity: .settled)
            $0.knownPrefs = middleDay.prefs
            $0.completedFetchCount = 1
        }
        await store.finish()
        XCTAssertTrue(store.state.prefetching.isEmpty)
    }

    // MARK: - P17-P19: independent prefetch lifecycles

    func testP17TrackedPrefetchIsNotDuplicated() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: day(middle)).seed(next, value: day(next)),
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (cache, token) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            $0.cache = cache
            $0.prefetching = [self.prev: token]
        }
        guard let token = store.state.prefetching[prev] else {
            return XCTFail("Expected the previous neighbour prefetch to be tracked")
        }
        await fetch.waitForCalls(1)

        await store.send(.prefetchNeighbours)
        XCTAssertEqual(store.state.prefetching[prev], token)
        let calls = await fetch.calls
        XCTAssertEqual(calls.count, 1, "A tracked prefetch must not be duplicated")

        await fetch.resolve(0, with: day(prev))
        await store.receive(.prefetchReceived(date: prev, token: token, day: day(prev))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.prev, token: token, result: .success(self.day(self.prev)),
            ) ?? $0.cache
        }
    }

    func testP18TwoPrefetchesSettleIndependently() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(2)
        guard let prevIndex = await callIndex(fetch, prev),
              let nextIndex = await callIndex(fetch, next)
        else {
            return XCTFail("Expected both neighbour reads")
        }

        await fetch.resolve(prevIndex, with: day(prev))
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: day(prev))) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.settling(
                self.prev, token: prevToken, result: .success(self.day(self.prev)),
            ) ?? $0.cache
        }
        await fetch.fail(nextIndex, with: DiaryServiceError.networkUnavailable)
        await store.receive(.prefetchFailed(
            date: next, token: nextToken, error: .networkUnavailable,
        )) {
            $0.prefetching = [:]
            $0.cache = $0.cache.invalidate(self.next)
        }
        XCTAssertTrue(store.state.prefetching.isEmpty)
        XCTAssertEqual(try? store.state.cache.cached(prev)?.get(), day(prev))
        XCTAssertEqual(store.state.cache.entry(for: next), .notRequested)
    }

    func testP19PrefetchCompletionDuringRefreshingDoesNotDisturbVisibleRead() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let prevDay = day(prev)
        let nextDay = day(next)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await store.send(.refresh) {
            guard let (inFlight, token) = $0.cache.invalidate(self.middle).request(self.middle) else {
                return XCTFail("Expected the refresh token")
            }
            $0.cache = inFlight
            $0.phase = .loaded(
                day: middleDay,
                activity: .refreshing(requestDate: self.middle, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        guard let authoritative = inFlightToken(store.state.cache, middle) else {
            return XCTFail("Expected the refresh read to be in flight")
        }
        await fetch.waitForCalls(1)

        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            return XCTFail("Both neighbour prefetches must be tracked")
        }
        await fetch.waitForCalls(3)

        guard let prevIndex = await callIndex(fetch, prev) else {
            return XCTFail("Expected the previous neighbour read")
        }
        await fetch.resolve(prevIndex, with: prevDay)
        await store.receive(.prefetchReceived(date: prev, token: prevToken, day: prevDay)) {
            $0.prefetching = [self.next: nextToken]
            $0.cache = $0.cache.settling(
                self.prev, token: prevToken, result: .success(prevDay),
            ) ?? $0.cache
        }
        XCTAssertEqual(
            store.state.phase,
            .loaded(
                day: middleDay,
                activity: .refreshing(requestDate: middle, token: authoritative),
            ),
            "A prefetch completion must not disturb the visible read",
        )

        let refreshIndex = await fetch.calls.firstIndex { $0.date == self.middle } ?? 0
        await fetch.resolve(refreshIndex, with: middleDay)
        await store.receive(.diaryReceived(
            generation: generation, requestDate: middle, token: authoritative, day: middleDay,
        )) {
            $0.cache = $0.cache.settling(
                self.middle, token: authoritative, result: .success(middleDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: middleDay, activity: .settled)
            $0.knownPrefs = middleDay.prefs
            $0.completedFetchCount = 1
        }

        guard let nextIndex = await callIndex(fetch, next) else {
            return XCTFail("Expected the next neighbour read")
        }
        await fetch.resolve(nextIndex, with: nextDay)
        await store.receive(.prefetchReceived(date: next, token: nextToken, day: nextDay)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.settling(
                self.next, token: nextToken, result: .success(nextDay),
            ) ?? $0.cache
        }
    }

    // MARK: - P20: no session delegate from a prefetch

    func testP20UnauthorizedPrefetchSendsNoSessionDelegate() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        let started = await startMiddlePrefetchesAndFailPrevWith401(fetch: fetch, store: store)
        guard started != nil else { return }
        if case .sessionExpired = store.state.phase {
            XCTFail("A prefetch 401 must never expire the session")
        }
        XCTAssertEqual(store.state.phase, .loaded(day: middleDay, activity: .settled))
        XCTAssertTrue(store.state.prefetchBackoff)
        XCTAssertTrue(store.state.prefetching.isEmpty)
        await store.finish()
    }

    func testP21UnauthorizedAuthoritativeReadCancelsAllPrefetches() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        await store.send(.prefetchNeighbours) {
            guard let (withPrev, prevToken) = $0.cache.request(self.prev) else {
                return XCTFail("Expected the previous neighbour token")
            }
            guard let (withNext, nextToken) = withPrev.request(self.next) else {
                return XCTFail("Expected the next neighbour token")
            }
            $0.cache = withNext
            $0.prefetching = [self.prev: prevToken, self.next: nextToken]
        }
        await fetch.waitForCalls(2)

        await store.send(.refresh) {
            guard let (inFlight, token) = $0.cache.invalidate(self.middle).request(self.middle) else {
                return XCTFail("Expected the refresh token")
            }
            $0.cache = inFlight
            $0.phase = .loaded(
                day: middleDay,
                activity: .refreshing(requestDate: self.middle, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        guard let refreshToken = inFlightToken(store.state.cache, middle) else {
            return XCTFail("Expected the refresh to be in flight")
        }
        await fetch.waitForCalls(3)
        guard let refreshIndex = await lastCallIndex(fetch, middle) else {
            return XCTFail("Expected the refresh read")
        }
        await fetch.fail(refreshIndex, with: DiaryServiceError.unauthorized)
        await store.receive(.diaryFailed(
            generation: generation,
            requestDate: middle,
            token: refreshToken,
            error: .unauthorized,
        )) {
            $0.prefetching = [:]
            $0.prefetchBackoff = false
            $0.cache = $0.cache.reset()
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
            $0.mutationNotice = nil
            $0.knownPrefs = nil
            $0.phase = .sessionExpired(requestDate: self.middle)
        }
        await store.receive(.delegate(.sessionExpired(
            selectedDate: middle, generation: generation,
        )))
        await waitUntilCancelled(fetch, [prev, next])
        XCTAssertTrue(store.state.prefetching.isEmpty)
        await store.finish()
    }

    func testP19NeverPrefetchesABeyondTodayTarget() async {
        let fetch = DayFetchStub()
        let future = today.addingDays(2)
        let futureDay = day(future)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .loaded(day: futureDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(future, value: futureDay),
            ),
            fetch: fetch,
        )

        await store.send(.prefetchNeighbours)
        XCTAssertTrue(store.state.prefetching.isEmpty)
        let calls = await fetch.calls
        XCTAssertTrue(calls.isEmpty, "Prefetched beyond Today: \(calls.map(\.date))")
        await store.finish()
    }
}

/// Parks every fetch until the test resolves it, and records whether the
/// caller was cancelled, so prefetch cancellation is observable.
actor DayFetchStub {
    struct Call: Equatable, Sendable {
        let date: LocalDiaryDate
        let generation: UInt64
    }

    private(set) var calls: [Call] = []
    private var pending: [Int: CheckedContinuation<DiaryDaySnapshot, Error>] = [:]
    private var cancelled: Set<Int> = []

    nonisolated func client() -> DiaryEntries.Client {
        DiaryEntries.Client { [self] date, generation in
            try await fetch(date, generation)
        }
    }

    func fetch(_ date: LocalDiaryDate, _ generation: UInt64) async throws -> DiaryDaySnapshot {
        let index = calls.count
        calls.append(Call(date: date, generation: generation))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelled.contains(index) {
                    continuation.resume(throwing: CancellationError())
                } else {
                    pending[index] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(index) }
        }
    }

    /// Waits for `count` reads, but never forever: a regression that drops a
    /// call must fail the test instead of hanging the suite.
    func waitForCalls(_ count: Int, timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while calls.count < count {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for \(count) diary reads; got \(calls.count)")
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func resolve(_ index: Int, with day: DiaryDaySnapshot) {
        pending.removeValue(forKey: index)?.resume(returning: day)
    }

    func fail(_ index: Int, with error: Error) {
        pending.removeValue(forKey: index)?.resume(throwing: error)
    }

    func cancel(_ index: Int) {
        cancelled.insert(index)
        pending.removeValue(forKey: index)?.resume(throwing: CancellationError())
    }

    func wasCancelled(_ index: Int) -> Bool {
        cancelled.contains(index)
    }
}
