@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class DiaryLoadingTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let generation: UInt64 = 42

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
            $0.cache = $0.cache.settling(date, token: token, result: .success(day)) ?? $0.cache
            $0.phase = .loaded(day: day, activity: .settled)
            $0.knownPrefs = day.prefs
            $0.completedFetchCount += 1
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

    @Test func knownPrefsDrivePlaceholderAndClearOnExpiry() async {
        var cache = DiaryEntries.Cache()
        guard let (inFlight, token) = cache.request(date) else {
            Issue.record("Expected an initial request token")
            return
        }
        cache = inFlight
        let store = makeStore(
            phase: .initialLoading(requestDate: date, token: token),
            cache: cache,
        )
        #expect(store.state.placeholderPrefs.enabledSlots == Set(MealSlot.allCases))
        #expect(store.state.placeholderSlots == MealSlot.allCases)

        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let day = DiaryDaySnapshot(
            date: date, logs: [],
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70),
            prefs: lunchOnly,
        )
        await settleReceived(store, date: date, token: token, day: day, viaReceive: false)
        #expect(store.state.placeholderPrefs.enabledSlots == [.lunch])
        #expect(store.state.placeholderSlots == [.lunch])

        let dinnerOnly = DiaryPrefs(enabledSlots: [.dinner])
        await store.send(.applySavedPreferences(generation: generation, prefs: dinnerOnly)) {
            $0.knownPrefs = dinnerOnly
            $0.phase = .loaded(day: self.withPrefs(day, dinnerOnly), activity: .settled)
            $0.cache = $0.cache.mapSettled { self.withPrefs($0, dinnerOnly) }
        }
        #expect(store.state.placeholderPrefs.enabledSlots == [.dinner])
        #expect(store.state.placeholderSlots == [.dinner])

        await store.send(.expireSession) {
            $0.cache = $0.cache.reset()
            $0.phase = .sessionExpired(requestDate: self.date)
            $0.knownPrefs = nil
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        #expect(
            store.state.placeholderPrefs.enabledSlots == Set(MealSlot.allCases),
            "Sign-out must not leave the previous account's slot structure in the placeholder.",
        )
        #expect(store.state.placeholderSlots == MealSlot.allCases)
    }

    @Test func changingDateShowsCachedDayWhileRevalidating() async {
        let fetch = HeldDayFetch()
        let history = date.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [log(id: "today-1")])
        let historyDay = diaryDay(date: history, logs: [log(id: "hist-1")])
        let store = makeStore(
            phase: .loaded(day: todayDay, activity: .settled),
            cache: DiaryEntries.Cache().seed(date, value: todayDay).seed(history, value: historyDay),
            client: DiaryEntries.Client(fetchDay: { requested, _ in try await fetch.fetch(requested) }),
        )

        await store.send(.selectDate(history)) {
            var cache = $0.cache.invalidate(history)
            guard let (inFlight, token) = cache.request(history) else {
                Issue.record("Expected the history request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: historyDay,
                activity: .changingDate(from: self.date, requestDate: history, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        #expect(
            store.state.visibleDay == historyDay,
            "The cached target must be the visible day immediately.",
        )
        #expect(store.state.completedFetchCount == 0)

        await fetch.waitForCalls(1)
        let recordedFetches = await fetch.recorded
        #expect(recordedFetches == [history])
        guard case let .inFlight(token) = store.state.cache.entry(for: history) else {
            Issue.record("Expected the authoritative history read to be in flight")
            return
        }
        await fetch.resolve(historyDay)
        await settleReceived(store, date: history, token: token, day: historyDay)
    }

    @Test func savedPreferencesWriteThroughCachedDays() async {
        let history = date.addingDays(-1)
        let older = history.addingDays(-1)
        let inFlightDate = older.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [])
        let historyDay = diaryDay(date: history, logs: [])
        var cache = DiaryEntries.Cache().seed(date, value: todayDay).seed(history, value: historyDay)
        cache = cache.invalidate(older)
        guard let (failureInFlight, failureToken) = cache.request(older) else {
            Issue.record("Expected the failure token")
            return
        }
        guard let settledFailure = failureInFlight.settling(
            older, token: failureToken, result: .failure(.server("offline")),
        ) else {
            Issue.record("Expected the failure read to settle")
            return
        }
        cache = settledFailure
        guard let (inFlightCache, inFlightToken) = cache.request(inFlightDate) else {
            Issue.record("Expected the in-flight token")
            return
        }
        cache = inFlightCache
        let generationBefore = cache.generation
        let store = makeStore(phase: .loaded(day: todayDay, activity: .settled), cache: cache)

        let prefs = DiaryPrefs(enabledSlots: [.lunch, .dinner])
        await store.send(.applySavedPreferences(generation: generation, prefs: prefs)) {
            $0.knownPrefs = prefs
            $0.phase = .loaded(day: self.withPrefs(todayDay, prefs), activity: .settled)
            $0.cache = $0.cache.mapSettled { self.withPrefs($0, prefs) }
        }
        #expect((try? store.state.cache.cached(date)?.get().prefs) == prefs)
        #expect((try? store.state.cache.cached(history)?.get().prefs) == prefs)
        #expect(
            store.state.cache.cached(older) == .failure(.server("offline")),
            "A settled failure must not be rewritten as a success.",
        )
        #expect(store.state.cache.entry(for: inFlightDate) == .inFlight(inFlightToken))
        #expect(store.state.cache.generation == generationBefore)
    }

    @Test func savedGoalWritesThroughSettledDayButNotInFlightRead() async {
        let targets = DiaryGoalTargets(calorieTarget: 2230, proteinTargetG: 160, carbsTargetG: 260, fatTargetG: 80)
        let todayDay = diaryDay(date: date, logs: [])
        let history = date.addingDays(-1)
        let historyDay = diaryDay(date: history, logs: [])

        // Settled effective day is rewritten; other settled days are not.
        let settledStore = makeStore(
            phase: .loaded(day: todayDay, activity: .settled),
            cache: DiaryEntries.Cache().seed(date, value: todayDay).seed(history, value: historyDay),
        )
        await settledStore.send(.applySavedGoal(generation: generation, targets: targets, effectiveDate: date)) {
            $0.phase = .loaded(day: self.withGoal(todayDay, targets), activity: .settled)
            $0.cache = $0.cache.seed(self.date, value: self.withGoal(todayDay, targets))
        }
        #expect((try? settledStore.state.cache.cached(date)?.get().goal) == targets)
        #expect(
            (try? settledStore.state.cache.cached(history)?.get().goal) == historyDay.goal,
            "Only the effective date is rewritten.",
        )

        // An in-flight authoritative read keeps its token and parks the goal.
        var cache = DiaryEntries.Cache().seed(date, value: todayDay).invalidate(date)
        guard let (inFlight, token) = cache.request(date) else {
            Issue.record("Expected an in-flight token")
            return
        }
        cache = inFlight
        let inFlightTargets = DiaryGoalTargets(calorieTarget: 2230)
        let inFlightStore = makeStore(
            phase: .loaded(day: todayDay, activity: .refreshing(requestDate: date, token: token)),
            cache: cache,
        )
        await inFlightStore.send(.applySavedGoal(
            generation: generation, targets: inFlightTargets, effectiveDate: date,
        )) {
            $0.phase = .loaded(
                day: self.withGoal(todayDay, inFlightTargets),
                activity: .refreshing(requestDate: self.date, token: token),
            )
            $0.pendingGoalOverride = DiaryEntries.PendingGoalOverride(
                targets: inFlightTargets, date: self.date, activeToken: token,
            )
        }
        #expect(
            inFlightStore.state.cache.entry(for: date) == .inFlight(token),
            "The authoritative read must keep its token.",
        )
    }

    @Test func displayedDayForCachedDateFiltersDeletionsAndRejectsMismatchedDate() {
        let date = DiaryDeleteTestFixture.today
        let history = DiaryDeleteTestFixture.history
        let other = history.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [])
        let historyDay = DiaryDeleteTestFixture.day
        let entries = DiaryEntries.State(
            today: date,
            phase: .loaded(day: historyDay, activity: .settled),
            sessionGeneration: generation,
            cache: DiaryEntries.Cache()
                .seed(date, value: todayDay)
                .seed(history, value: historyDay)
                .seed(other, value: historyDay), // deliberately mismatched date
        )
        var state = DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(destinationDate: history, today: date, sessionGeneration: generation),
        )
        state.deletions.records = [
            .init(id: UUID(0), intent: DiaryDeleteTestFixture.intent(), phase: .committing),
        ]

        #expect(
            state.displayedDay(for: history)?.logs.map(\.id) ==
                DiaryDeleteTestFixture.day.logs.dropFirst().map(\.id),
            "The selected day must filter hidden rows.",
        )
        #expect(
            state.displayedDay(for: date) == todayDay,
            "Another cached date must be returned when selectedDate differs.",
        )
        #expect(
            state.displayedDay(for: other) == nil,
            "A cached value whose snapshot date mismatches its key must not render.",
        )

        // During a date change the cached target wins over the retained previous day.
        var tokenCache = DiaryEntries.Cache()
        guard let (_, token) = tokenCache.request(history) else {
            Issue.record("Expected a changing-date token")
            return
        }
        var changing = state
        changing.diary.phase = .loaded(
            day: todayDay,
            activity: .changingDate(from: date, requestDate: history, token: token),
        )
        #expect(
            changing.displayedDay(for: history)?.logs.map(\.id) ==
                historyDay.logs.dropFirst().map(\.id),
            "The cached target, not the retained previous day, must win.",
        )
        changing.diary.cache = changing.diary.cache.invalidate(history)
        #expect(
            changing.displayedDay == nil,
            "An uncached date change must not return the retained previous day.",
        )
        #expect(changing.showsDayPlaceholder)

        changing.diary.phase = .loaded(
            day: todayDay, activity: .refreshing(requestDate: history, token: token),
        )
        #expect(changing.showsDayPlaceholder, "Retrying a failed day has nothing to show yet.")
        changing.diary.phase = .loaded(
            day: todayDay, activity: .refreshing(requestDate: date, token: token),
        )
        #expect(!changing.showsDayPlaceholder, "Refreshing the visible day keeps it on screen.")
    }

    private func diaryDay(date: LocalDiaryDate, logs: [DiaryLog]) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date, logs: logs,
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70),
            prefs: DiaryPrefs(),
        )
    }

    private func log(id: String) -> DiaryLog {
        DiaryLog(
            id: id, mealSlot: .breakfast, title: id, calories: 100, proteinG: 1, carbsG: 20, fatG: 0.5,
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
    }

    private func withPrefs(_ day: DiaryDaySnapshot, _ prefs: DiaryPrefs) -> DiaryDaySnapshot {
        DiaryDaySnapshot(date: day.date, logs: day.logs, goal: day.goal, prefs: prefs)
    }

    private func withGoal(_ day: DiaryDaySnapshot, _ goal: DiaryGoalTargets) -> DiaryDaySnapshot {
        DiaryDaySnapshot(date: day.date, logs: day.logs, goal: goal, prefs: day.prefs)
    }
}

private actor HeldDayFetch {
    private var continuation: CheckedContinuation<DiaryDaySnapshot, Error>?
    private var calls: [LocalDiaryDate] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fetch(_ date: LocalDiaryDate) async throws -> DiaryDaySnapshot {
        calls.append(date)
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func waitForCalls(_ count: Int) async {
        while calls.count < count {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    func resolve(_ day: DiaryDaySnapshot) {
        continuation?.resume(returning: day)
        continuation = nil
    }

    var recorded: [LocalDiaryDate] {
        calls
    }
}
