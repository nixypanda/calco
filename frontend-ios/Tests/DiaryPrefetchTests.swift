@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

/// Pins T6b neighbour prefetching: the C9 trigger, the target window, token
/// bookkeeping, cancellation on navigation/mutation/expiry, and the failure and
/// 401 backoff rules.
@MainActor
@Suite(.isolatedDependencies)
final class DiaryPrefetchTests {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let middle = LocalDiaryDate(year: 2026, month: 11, day: 15)
    private let prev = LocalDiaryDate(year: 2026, month: 11, day: 14)
    private let next = LocalDiaryDate(year: 2026, month: 11, day: 16)
    private let far = LocalDiaryDate(year: 2026, month: 11, day: 12)
    private let generation: UInt64 = 42

    private func day(_ date: LocalDiaryDate, prefs: DiaryPrefs = DiaryPrefs()) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date,
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70),
            prefs: prefs,
        )
    }

    private func log(_ id: String) -> DiaryLog {
        DiaryLog(
            id: id, mealSlot: .breakfast, title: id, calories: 100,
            proteinG: 1, carbsG: 20, fatG: 0.5,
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

    private func lastCallIndex(_ fetch: DayFetchStub, _ date: LocalDiaryDate) async -> Int? {
        let calls = await fetch.calls
        return calls.lastIndex { $0.date == date }
    }

    /// Cancellation runs from the task's handler, so wait for it to land.
    private func waitUntilCancelled(
        _ fetch: DayFetchStub,
        _ dates: [LocalDiaryDate],
        sourceLocation: SourceLocation = #_sourceLocation,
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
        Issue.record("Timed out waiting for prefetch cancellation", sourceLocation: sourceLocation)
    }

    private func sendPrefetchNeighbours(
        _ store: TestStoreOf<DiaryEntries>,
        dates: [LocalDiaryDate],
    ) async {
        await store.send(.prefetchNeighbours) { state in
            var tokens: [LocalDiaryDate: DiaryEntries.Token] = [:]
            for date in dates {
                guard let (cache, token) = state.cache.request(date) else {
                    Issue.record("Expected a prefetch token for \(date)")
                    return
                }
                state.cache = cache
                tokens[date] = token
            }
            state.prefetching = tokens
        }
    }

    /// As `sendPrefetchNeighbours`, but for the effect a settle emits.
    private func receivePrefetchNeighbours(
        _ store: TestStoreOf<DiaryEntries>,
        dates: [LocalDiaryDate],
    ) async {
        await store.receive(.prefetchNeighbours) { state in
            var tokens: [LocalDiaryDate: DiaryEntries.Token] = [:]
            for date in dates {
                guard let (cache, token) = state.cache.request(date) else {
                    Issue.record("Expected a prefetch token for \(date)")
                    return
                }
                state.cache = cache
                tokens[date] = token
            }
            state.prefetching = tokens
        }
    }

    private func resolvePrefetch(
        _ fetch: DayFetchStub,
        _ store: TestStoreOf<DiaryEntries>,
        date: LocalDiaryDate,
        token: DiaryEntries.Token,
        fetched: DiaryDaySnapshot,
        settled: DiaryDaySnapshot? = nil,
    ) async {
        guard let index = await lastCallIndex(fetch, date) else {
            Issue.record("Expected the prefetch read for \(date)")
            return
        }
        await fetch.resolve(index, with: fetched)
        await store.receive(.prefetchReceived(date: date, token: token, day: fetched)) { state in
            state.prefetching.removeValue(forKey: date)
            state.cache = state.cache.settling(
                date, token: token, result: .success(settled ?? fetched),
            ) ?? state.cache
        }
    }

    private func failPrefetch(
        _ fetch: DayFetchStub,
        _ store: TestStoreOf<DiaryEntries>,
        date: LocalDiaryDate,
        token: DiaryEntries.Token,
        error: DiaryServiceError,
        expectBackoff: Bool = false,
    ) async {
        guard let index = await lastCallIndex(fetch, date) else {
            Issue.record("Expected the prefetch read for \(date)")
            return
        }
        await fetch.fail(index, with: error)
        await store.receive(.prefetchFailed(date: date, token: token, error: error)) { state in
            state.prefetching.removeValue(forKey: date)
            state.cache = state.cache.invalidate(date)
            if expectBackoff {
                state.prefetchBackoff = true
            }
        }
    }

    /// Drives an idle store through its first load into the settled state.
    private func loadAndSettle(
        _ fetch: DayFetchStub,
        _ store: TestStoreOf<DiaryEntries>,
        date: LocalDiaryDate,
        day: DiaryDaySnapshot,
    ) async {
        await store.send(.loadIfNeeded) { state in
            guard let (cache, token) = state.cache.request(date) else {
                Issue.record("Expected the authoritative request token")
                return
            }
            state.cache = cache
            state.phase = .initialLoading(requestDate: date, token: token)
        }
        guard let token = inFlightToken(store.state.cache, date) else {
            Issue.record("Expected the authoritative read to be in flight")
            return
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: day)
        await settleReceived(store, date: date, token: token, day: day)
    }

    private func settleReceived(
        _ store: TestStoreOf<DiaryEntries>,
        date: LocalDiaryDate,
        token: DiaryEntries.Token,
        day: DiaryDaySnapshot,
        clearBackoff: Bool = false,
    ) async {
        await store.receive(.diaryReceived(generation: generation, requestDate: date, token: token, day: day)) {
            $0.cache = $0.cache.settling(date, token: token, result: .success(day)) ?? $0.cache
            $0.phase = .loaded(day: day, activity: .settled)
            $0.knownPrefs = day.prefs
            $0.completedFetchCount = 1
            if clearBackoff {
                $0.prefetchBackoff = false
            }
        }
    }

    private func sendRefresh(
        _ store: TestStoreOf<DiaryEntries>,
        _ action: DiaryEntries.Action,
        day: DiaryDaySnapshot,
    ) async {
        await store.send(action) {
            guard let (inFlight, token) = $0.cache.invalidate(self.middle).request(self.middle) else {
                Issue.record("Expected the refresh token")
                return
            }
            $0.cache = inFlight
            $0.phase = .loaded(day: day, activity: .refreshing(requestDate: self.middle, token: token))
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
    }

    // MARK: - Trigger and targets

    @Test func p1SettlePrefetchesBothNeighboursOnce() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            DiaryEntries.State(today: today, phase: .idle(requestDate: middle), sessionGeneration: generation),
            fetch: fetch,
        )
        await loadAndSettle(fetch, store, date: middle, day: day(middle))
        let settled = store.state

        await receivePrefetchNeighbours(store, dates: [prev, next])
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch.waitForCalls(3)

        // A second trigger while both are tracked must not duplicate either read.
        await store.send(.prefetchNeighbours)
        #expect(store.state.prefetching == [prev: prevToken, next: nextToken])

        let calls = await fetch.calls
        #expect(calls.count == 3)
        #expect(Set(calls.dropFirst().map(\.date)) == Set([prev, next]))
        #expect(calls.dropFirst().map(\.generation) == [generation, generation])
        #expect(store.state.phase == settled.phase)
        #expect(store.state.completedFetchCount == settled.completedFetchCount)

        await resolvePrefetch(fetch, store, date: prev, token: prevToken, fetched: day(prev))
        await resolvePrefetch(fetch, store, date: next, token: nextToken, fetched: day(next))
        #expect((try? store.state.cache.cached(prev)?.get()) == day(prev))
        #expect((try? store.state.cache.cached(next)?.get()) == day(next))
    }

    @Test func p3ClampsAtToday() async {
        let fetch = DayFetchStub()
        let farDay = day(far)
        let store = makeStore(
            DiaryEntries.State(
                today: today,
                phase: .loaded(day: farDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(far, value: farDay),
            ),
            fetch: fetch,
        )

        // Selecting beyond Today clamps the request to Today.
        await store.send(.selectDate(today.addingDays(2))) {
            var cache = $0.cache.invalidateWhere {
                ![self.today.addingDays(-1), self.today, self.today.addingDays(1)].contains($0)
            }
            guard let (inFlight, token) = cache.request(self.today) else {
                Issue.record("Expected the clamped request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: farDay,
                activity: .changingDate(from: self.far, requestDate: self.today, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        #expect(store.state.cache.entry(for: far) == .notRequested)
        guard let authoritative = inFlightToken(store.state.cache, today) else {
            Issue.record("Expected the clamped read to be in flight")
            return
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: day(today))
        await settleReceived(store, date: today, token: authoritative, day: day(today))

        // At Today only the previous day is prefetched; tomorrow never is.
        let yesterday = today.addingDays(-1)
        await receivePrefetchNeighbours(store, dates: [yesterday])
        guard let token = store.state.prefetching[yesterday] else {
            Issue.record("Expected the previous-day prefetch to be tracked")
            return
        }
        await fetch.waitForCalls(2)
        let calls = await fetch.calls
        #expect(Set(calls.map(\.date)) == Set([today, yesterday]))
        await resolvePrefetch(fetch, store, date: yesterday, token: token, fetched: day(yesterday))
    }

    @Test func p4ForwardNeighbourAtYesterday() async {
        let fetch = DayFetchStub()
        let yesterday = today.addingDays(-1)
        let store = makeStore(
            DiaryEntries.State(today: today, phase: .idle(requestDate: yesterday), sessionGeneration: generation),
            fetch: fetch,
        )
        await loadAndSettle(fetch, store, date: yesterday, day: day(yesterday))

        // Yesterday's forward neighbour is today itself: exactly today is in bounds.
        await receivePrefetchNeighbours(store, dates: [yesterday.addingDays(-1), today])
        guard let todayToken = store.state.prefetching[today],
              let backToken = store.state.prefetching[yesterday.addingDays(-1)]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch.waitForCalls(3)
        let calls = await fetch.calls
        #expect(Set(calls.map(\.date)) == Set([yesterday, yesterday.addingDays(-1), today]))

        await resolvePrefetch(
            fetch,
            store,
            date: yesterday.addingDays(-1),
            token: backToken,
            fetched: day(yesterday.addingDays(-1)),
        )
        await resolvePrefetch(fetch, store, date: today, token: todayToken, fetched: day(today))
    }

    // MARK: - Skips settled and dirty targets

    @Test func p5SkipsSettledAndDirtyNeighbours() async {
        let saved = log("saved-1")
        let scenarios: [(
            DiaryEntries.Cache,
            [LocalDiaryDate: [String: DiaryLog]],
            [LocalDiaryDate: Set<String>],
            LocalDiaryDate,
        )] = [
            // prev already settled: only next is read.
            (DiaryEntries.Cache().seed(middle, value: day(middle)).seed(prev, value: day(prev)), [:], [:], next),
            // prev has a saved override: only next is read.
            (DiaryEntries.Cache().seed(middle, value: day(middle)), [prev: [saved.id: saved]], [:], next),
            // next has a tombstone: only prev is read.
            (DiaryEntries.Cache().seed(middle, value: day(middle)), [:], [next: ["deleted-1"]], prev),
        ]
        for (cache, overrides, deleted, expectedDate) in scenarios {
            let fetch = DayFetchStub()
            let store = makeStore(
                loadedMiddleState(cache: cache, savedLogOverrides: overrides, deletedIDs: deleted),
                fetch: fetch,
            )
            await sendPrefetchNeighbours(store, dates: [expectedDate])
            guard let token = store.state.prefetching[expectedDate] else {
                Issue.record("Expected the \(expectedDate) prefetch to be tracked")
                return
            }
            await fetch.waitForCalls(1)
            let calls = await fetch.calls
            #expect(calls.map(\.date) == [expectedDate])
            await resolvePrefetch(fetch, store, date: expectedDate, token: token, fetched: day(expectedDate))
        }
    }

    // MARK: - Failure and 401

    @Test func p6FailureIsSilentAndSiblingSettlesIndependently() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch.waitForCalls(2)
        let before = store.state

        await failPrefetch(fetch, store, date: prev, token: prevToken, error: .server("boom"))
        #expect(!store.state.prefetchBackoff)
        #expect(store.state.phase == before.phase)
        #expect(store.state.completedFetchCount == before.completedFetchCount)
        let callsAfterFailure = await fetch.calls
        #expect(callsAfterFailure.count == 2, "A failed prefetch must not retry itself")

        await resolvePrefetch(fetch, store, date: next, token: nextToken, fetched: day(next))
        #expect(store.state.prefetching.isEmpty)
        #expect((try? store.state.cache.cached(next)?.get()) == day(next))
        #expect(store.state.cache.entry(for: prev) == .notRequested)

        // A mismatched payload (for `next`, requested for `prev`) is released,
        // not cached, and leaves the visible phase untouched.
        await sendPrefetchNeighbours(store, dates: [prev])
        guard let mismatchToken = store.state.prefetching[prev] else {
            Issue.record("Expected the previous neighbour prefetch to be tracked")
            return
        }
        let phaseBeforeMismatch = store.state.phase
        await fetch.waitForCalls(3)
        guard let mismatchIndex = await lastCallIndex(fetch, prev) else {
            Issue.record("Expected the previous neighbour read")
            return
        }
        await fetch.resolve(mismatchIndex, with: day(next))
        await store.receive(.prefetchReceived(date: prev, token: mismatchToken, day: day(next))) {
            $0.prefetching = [:]
            $0.cache = $0.cache.invalidate(self.prev)
        }
        #expect(store.state.cache.entry(for: prev) == .notRequested)
        #expect(store.state.cache.cached(prev) == nil)
        #expect(store.state.phase == phaseBeforeMismatch)
    }

    @Test func p7UnauthorizedPrefetchBacksOffWithoutExpiringSession() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch.waitForCalls(2)
        await resolvePrefetch(fetch, store, date: next, token: nextToken, fetched: day(next))
        await failPrefetch(fetch, store, date: prev, token: prevToken, error: .unauthorized, expectBackoff: true)

        #expect(store.state.prefetchBackoff)
        #expect(store.state.prefetching.isEmpty)
        #expect(store.state.cache.entry(for: prev) == .notRequested)
        #expect(store.state.phase == .loaded(day: middleDay, activity: .settled))

        // Backoff blocks new prefetches until an authoritative read succeeds.
        let callsAfter401 = await fetch.calls
        await store.send(.prefetchNeighbours)
        let callsWhileBackedOff = await fetch.calls
        #expect(callsWhileBackedOff.count == callsAfter401.count)

        // A refresh settles from .refreshing, so it clears backoff without
        // retriggering the prefetch in the same turn.
        await sendRefresh(store, .refresh, day: middleDay)
        guard let refreshToken = inFlightToken(store.state.cache, middle) else {
            Issue.record("Expected the refresh to be in flight")
            return
        }
        await fetch.waitForCalls(3)
        guard let refreshIndex = await lastCallIndex(fetch, middle) else {
            Issue.record("Expected the refresh read")
            return
        }
        await fetch.resolve(refreshIndex, with: middleDay)
        await settleReceived(store, date: middle, token: refreshToken, day: middleDay, clearBackoff: true)
        #expect(!store.state.prefetchBackoff)

        await sendPrefetchNeighbours(store, dates: [prev])
        guard let retriedToken = store.state.prefetching[prev] else {
            Issue.record("Expected the retried prefetch to be tracked")
            return
        }
        await fetch.waitForCalls(4)
        await resolvePrefetch(fetch, store, date: prev, token: retriedToken, fetched: day(prev))
    }

    // MARK: - Swipe onto an in-flight prefetched date

    @Test func p8SwipeOntoInFlightPrefetchedDateDoesNotWedge() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let nextDay = day(next)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        await fetch.waitForCalls(2)

        await store.send(.selectDate(next)) {
            var cache = $0.cache
                .invalidate(self.next)
                .invalidate(self.prev)
                .invalidateWhere {
                    ![self.next.addingDays(-1), self.next, self.next.addingDays(1)].contains($0)
                }
            guard let (inFlight, token) = cache.request(self.next) else {
                Issue.record("Expected the authoritative next-day token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.prefetching = [:]
            $0.phase = .loaded(
                day: middleDay,
                activity: .changingDate(from: self.middle, requestDate: self.next, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        #expect(store.state.prefetching.isEmpty)
        await waitUntilCancelled(fetch, [prev, next])

        guard let authoritative = inFlightToken(store.state.cache, next) else {
            Issue.record("The authoritative read must own the entry after the swipe")
            return
        }
        await fetch.waitForCalls(3)
        guard let nextIndex = await lastCallIndex(fetch, next) else {
            Issue.record("Expected the authoritative next-day read")
            return
        }
        let callsBefore = await fetch.calls
        #expect(callsBefore.count == 3, "The swipe must start exactly one new read")
        await fetch.resolve(nextIndex, with: nextDay)
        await settleReceived(store, date: next, token: authoritative, day: nextDay)

        // The settle prefetches the forward neighbour; drain it without
        // re-pinning the bookkeeping P1 owns.
        store.exhaustivity = .off
        await fetch.waitForCalls(4)
        await fetch.resolve(3, with: day(next.addingDays(1)))
        await store.finish()
    }

    @Test func p8bSwipeAfterPrefetchCompletionShowsCachedTargetThenRevalidates() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let nextDay = day(next)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        guard let nextToken = store.state.prefetching[next] else {
            Issue.record("Expected both neighbour prefetches to be tracked")
            return
        }
        await fetch.waitForCalls(2)
        await resolvePrefetch(fetch, store, date: next, token: nextToken, fetched: nextDay)

        await store.send(.selectDate(next)) {
            var cache = $0.cache.invalidate(self.prev)
            cache = cache.invalidateWhere {
                ![self.next.addingDays(-1), self.next, self.next.addingDays(1)].contains($0)
            }
            cache = cache.invalidate(self.next)
            guard let (inFlight, token) = cache.request(self.next) else {
                Issue.record("Expected the authoritative next-day token")
                return
            }
            $0.cache = inFlight
            $0.prefetching = [:]
            $0.phase = .loaded(
                day: nextDay,
                activity: .changingDate(from: self.middle, requestDate: self.next, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        // The cached target is shown immediately, then revalidated.
        if case let .loaded(day, activity) = store.state.phase {
            #expect(day == nextDay)
            guard case .changingDate = activity else {
                Issue.record("Expected changingDate while revalidating")
                return
            }
        } else {
            Issue.record("Expected a loaded page during revalidation")
        }
        guard let authoritative = inFlightToken(store.state.cache, next) else {
            Issue.record("The authoritative read must own the entry after the swipe")
            return
        }
        await fetch.waitForCalls(3)
        guard let nextIndex = await lastCallIndex(fetch, next) else {
            Issue.record("Expected the authoritative next-day read")
            return
        }
        await fetch.resolve(nextIndex, with: nextDay)
        await settleReceived(store, date: next, token: authoritative, day: nextDay)
        store.exhaustivity = .off
        await fetch.waitForCalls(4)
        await fetch.resolve(3, with: day(next.addingDays(1)))
        await store.finish()
    }

    // MARK: - Mutation invalidates the neighbour

    @Test func mutationRetiresPrefetchAndRejectsLateCompletion() async {
        let saved = log("saved-1")

        // Invalidating a day cancels its prefetch; a late completion is rejected.
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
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
        #expect(store.state.cache.entry(for: prev) == .notRequested)
        #expect(store.state.cache.cached(prev) == nil)
        #expect(store.state.savedLogOverrides[prev] == [saved.id: saved])
        #expect(store.state.phase == beforeLate.phase)
        await resolvePrefetch(fetch, store, date: next, token: nextToken, fetched: day(next))

        // applySavedLog/applyDeletedLog retire their own date's prefetch directly.
        let fetch2 = DayFetchStub()
        let store2 = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch2,
        )
        await sendPrefetchNeighbours(store2, dates: [prev, next])
        guard let prevToken2 = store2.state.prefetching[prev],
              let nextToken2 = store2.state.prefetching[next]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch2.waitForCalls(2)
        await store2.send(.applySavedLog(
            generation: generation, log: saved, replacingID: "missing", onDate: prev,
        )) {
            $0.prefetching = [self.next: nextToken2]
            $0.cache = $0.cache.invalidate(self.prev)
            $0.savedLogOverrides[self.prev] = [saved.id: saved]
        }
        await store2.send(.applyDeletedLog(generation: generation, id: "gone-1", onDate: next)) {
            $0.prefetching = [:]
            $0.cache = $0.cache.invalidate(self.next)
            $0.deletedIDs[self.next] = ["gone-1"]
        }
        await waitUntilCancelled(fetch2, [prev, next])
        await store2.send(.prefetchReceived(date: prev, token: prevToken2, day: day(prev)))
        await store2.send(.prefetchReceived(date: next, token: nextToken2, day: day(next)))
        #expect(store2.state.cache.entry(for: prev) == .notRequested)
        #expect(store2.state.cache.entry(for: next) == .notRequested)
        #expect(store2.state.cache.cached(prev) == nil)
        #expect(store2.state.cache.cached(next) == nil)
        #expect(store2.state.savedLogOverrides[prev] == [saved.id: saved])
        #expect(store2.state.deletedIDs[next] == ["gone-1"])
        await store2.finish()
    }

    // MARK: - Preferences save during prefetch

    @Test func p10aPrefsSaveDuringPrefetchUsesKnownPrefs() async {
        let fetch = DayFetchStub()
        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(
                cache: DiaryEntries.Cache().seed(middle, value: middleDay).seed(next, value: day(next)),
            ),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev])
        guard let prevToken = store.state.prefetching[prev] else {
            Issue.record("Expected the previous neighbour prefetch to be tracked")
            return
        }
        await fetch.waitForCalls(1)

        await store.send(.applySavedPreferences(generation: generation, prefs: lunchOnly)) {
            $0.knownPrefs = lunchOnly
            $0.phase = .loaded(day: self.withPrefs(middleDay, lunchOnly), activity: .settled)
            $0.cache = $0.cache.mapSettled { self.withPrefs($0, lunchOnly) }
        }

        // The in-flight fetch returns the old prefs; the settle must rewrite
        // them from knownPrefs and must not overwrite knownPrefs itself.
        let fetched = day(prev)
        await resolvePrefetch(
            fetch,
            store,
            date: prev,
            token: prevToken,
            fetched: fetched,
            settled: withPrefs(fetched, lunchOnly),
        )
        #expect((try? store.state.cache.cached(prev)?.get().prefs) == lunchOnly)
        #expect(store.state.knownPrefs == lunchOnly)
    }

    // MARK: - Disabled

    @Test func p11DisabledIssuesNoPrefetchAndDoesNotPrune() async {
        #expect(!DiaryPrefetch.isEnabled(environment: ["CALCO_DIARY_PREFETCH": "0"]))
        #expect(DiaryPrefetch.isEnabled(environment: [:]))
        #expect(DiaryPrefetch.isEnabled(environment: ["CALCO_DIARY_PREFETCH": "1"]))

        let fetch = DayFetchStub()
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
        await loadAndSettle(fetch, store, date: today, day: day(today))
        await store.finish()
        #expect(store.state.prefetching.isEmpty)
        let calls = await fetch.calls
        #expect(calls.map(\.date) == [today])
        #expect((try? store.state.cache.cached(far)?.get()) == farDay)
    }

    // MARK: - Session expiry

    @Test func p12SessionExpiryCancelsAllPrefetches() async {
        let fetch = DayFetchStub()
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: day(middle))),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        guard let prevToken = store.state.prefetching[prev] else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch.waitForCalls(2)
        // A prefetch 401 backs the switch off; expireSession must clear it.
        await failPrefetch(fetch, store, date: prev, token: prevToken, error: .unauthorized, expectBackoff: true)
        #expect(store.state.prefetchBackoff)

        await store.send(.expireSession) {
            $0.cache = $0.cache.reset()
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
            $0.knownPrefs = nil
            $0.phase = .sessionExpired(requestDate: self.middle)
            $0.prefetching = [:]
            $0.prefetchBackoff = false
        }
        await waitUntilCancelled(fetch, [next])
        #expect(!store.state.prefetchBackoff)

        await store.send(.prefetchReceived(date: prev, token: prevToken, day: day(prev)))
        #expect(store.state.prefetching.isEmpty)
        #expect(store.state.cache.entry(for: prev) == .notRequested)
        #expect(store.state.phase == .sessionExpired(requestDate: middle))
        await store.finish()
    }

    @Test func p22ForegroundMidnightRolloverRetiresPrefetchesInFlight() async {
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
        await sendPrefetchNeighbours(store, dates: [oldNeighbour])
        await fetch.waitForCalls(1)

        await store.send(.foregroundRefresh(newToday: newToday)) {
            $0.today = newToday
            var cache = $0.cache.invalidate(oldNeighbour)
            cache = cache.invalidateWhere {
                ![newToday.addingDays(-1), newToday, newToday.addingDays(1)].contains($0)
            }
            guard let (inFlight, token) = cache.request(newToday) else {
                Issue.record("Expected the rollover read token")
                return
            }
            $0.cache = inFlight
            $0.prefetching = [:]
            $0.phase = .initialLoading(requestDate: newToday, token: token)
        }
        await waitUntilCancelled(fetch, [oldNeighbour])
        guard let authoritative = inFlightToken(store.state.cache, newToday) else {
            Issue.record("Expected the rollover read to be in flight")
            return
        }
        await fetch.waitForCalls(2)
        guard let index = await lastCallIndex(fetch, newToday) else {
            Issue.record("Expected the rollover read")
            return
        }
        await fetch.resolve(index, with: day(newToday))
        await settleReceived(store, date: newToday, token: authoritative, day: day(newToday))
        // Today is already cached, so the settle prefetch has nothing to read.
        await store.receive(.prefetchNeighbours)
        await store.finish()
    }

    // MARK: - Prune

    @Test func p15PrunesCacheToSelectedWindowOnDateChange() async {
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
                    .seed(next, value: nextDay),
            ),
            fetch: fetch,
        )

        await store.send(.selectDate(next)) {
            var cache = $0.cache.invalidateWhere {
                ![self.next.addingDays(-1), self.next, self.next.addingDays(1)].contains($0)
            }
            cache = cache.invalidate(self.next)
            guard let (inFlight, token) = cache.request(self.next) else {
                Issue.record("Expected the next-day request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: nextDay,
                activity: .changingDate(from: self.middle, requestDate: self.next, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        #expect(store.state.cache.entry(for: middle.addingDays(-3)) == .notRequested)
        #expect(store.state.cache.entry(for: middle.addingDays(3)) == .notRequested)
        #expect((try? store.state.cache.cached(middle)?.get()) == middleDay)

        guard let authoritative = inFlightToken(store.state.cache, next) else {
            Issue.record("Expected the next-day read to be in flight")
            return
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: nextDay)
        await settleReceived(store, date: next, token: authoritative, day: nextDay)

        await receivePrefetchNeighbours(store, dates: [next.addingDays(1)])
        guard let forwardToken = store.state.prefetching[next.addingDays(1)] else {
            Issue.record("Expected the forward neighbour prefetch to be tracked")
            return
        }
        await fetch.waitForCalls(2)
        await resolvePrefetch(
            fetch, store, date: next.addingDays(1), token: forwardToken, fetched: day(next.addingDays(1)),
        )
        #expect(store.state.cache.entry(for: next) == .settled(.success(nextDay)))
    }

    // MARK: - Pull refresh does not prefetch

    @Test func p16aPullRefreshDoesNotPrefetch() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await sendRefresh(store, .pullRefresh(id: UUID()), day: middleDay)
        guard let token = inFlightToken(store.state.cache, middle) else {
            Issue.record("Expected the pull read to be in flight")
            return
        }
        await fetch.waitForCalls(1)
        await fetch.resolve(0, with: middleDay)
        await settleReceived(store, date: middle, token: token, day: middleDay)
        await store.finish()
        #expect(store.state.prefetching.isEmpty)
    }

    // MARK: - Prefetch lifecycle during a visible read

    @Test func p19PrefetchCompletionDuringRefreshingDoesNotDisturbVisibleRead() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )

        await sendRefresh(store, .refresh, day: middleDay)
        guard let authoritative = inFlightToken(store.state.cache, middle) else {
            Issue.record("Expected the refresh read to be in flight")
            return
        }
        await fetch.waitForCalls(1)

        await sendPrefetchNeighbours(store, dates: [prev, next])
        guard let prevToken = store.state.prefetching[prev],
              let nextToken = store.state.prefetching[next]
        else {
            Issue.record("Both neighbour prefetches must be tracked")
            return
        }
        await fetch.waitForCalls(3)

        await resolvePrefetch(fetch, store, date: prev, token: prevToken, fetched: day(prev))
        #expect(
            store.state.phase ==
                .loaded(day: middleDay, activity: .refreshing(requestDate: middle, token: authoritative)),
            "A prefetch completion must not disturb the visible read",
        )

        guard let refreshIndex = await lastCallIndex(fetch, middle) else {
            Issue.record("Expected the refresh read")
            return
        }
        await fetch.resolve(refreshIndex, with: middleDay)
        await settleReceived(store, date: middle, token: authoritative, day: middleDay)

        await resolvePrefetch(fetch, store, date: next, token: nextToken, fetched: day(next))
    }

    @Test func p21UnauthorizedAuthoritativeReadCancelsAllPrefetches() async {
        let fetch = DayFetchStub()
        let middleDay = day(middle)
        let store = makeStore(
            loadedMiddleState(cache: DiaryEntries.Cache().seed(middle, value: middleDay)),
            fetch: fetch,
        )
        await sendPrefetchNeighbours(store, dates: [prev, next])
        await fetch.waitForCalls(2)

        await sendRefresh(store, .refresh, day: middleDay)
        guard let refreshToken = inFlightToken(store.state.cache, middle) else {
            Issue.record("Expected the refresh to be in flight")
            return
        }
        await fetch.waitForCalls(3)
        guard let refreshIndex = await lastCallIndex(fetch, middle) else {
            Issue.record("Expected the refresh read")
            return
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
            $0.knownPrefs = nil
            $0.phase = .sessionExpired(requestDate: self.middle)
        }
        await store.receive(.delegate(.sessionExpired(selectedDate: middle, generation: generation)))
        await waitUntilCancelled(fetch, [prev, next])
        #expect(store.state.prefetching.isEmpty)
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
                Issue.record("Timed out waiting for \(count) diary reads; got \(calls.count)")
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
