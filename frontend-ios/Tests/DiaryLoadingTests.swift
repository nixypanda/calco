@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryLoadingTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let generation: UInt64 = 42

    func testKnownPrefsDrivePlaceholderAndClearOnExpiry() async {
        var cache = DiaryEntries.Cache()
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected an initial request token")
        }
        cache = inFlight
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .initialLoading(requestDate: date, token: token),
                sessionGeneration: generation,
                cache: cache,
            ),
        ) {
            DiaryEntries()
        }

        XCTAssertEqual(
            store.state.placeholderPrefs.enabledSlots,
            Set(MealSlot.allCases),
            "The first placeholder must use all five slots.",
        )
        XCTAssertEqual(store.state.placeholderSlots, MealSlot.allCases)

        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let day = DiaryDaySnapshot(
            date: date,
            logs: [],
            goal: DiaryGoalTargets(
                calorieTarget: 2000, proteinTargetG: 150,
                carbsTargetG: 250, fatTargetG: 70,
            ),
            prefs: lunchOnly,
        )
        await store.send(.diaryReceived(
            generation: generation, requestDate: date, token: token, day: day,
        )) {
            $0.phase = .loaded(day: day, activity: .settled)
            $0.cache = inFlight.settling(self.date, token: token, result: .success(day))!
            $0.completedFetchCount = 1
            $0.knownPrefs = lunchOnly
        }
        XCTAssertEqual(store.state.placeholderPrefs.enabledSlots, [.lunch])
        XCTAssertEqual(store.state.placeholderSlots, [.lunch])

        let dinnerOnly = DiaryPrefs(enabledSlots: [.dinner])
        await store.send(.applySavedPreferences(
            generation: generation, prefs: dinnerOnly,
        )) {
            $0.knownPrefs = dinnerOnly
            $0.phase = .loaded(
                day: DiaryDaySnapshot(date: self.date, logs: [], goal: day.goal, prefs: dinnerOnly),
                activity: .settled,
            )
            $0.cache = $0.cache.mapSettled {
                self.withPrefs($0, dinnerOnly)
            }
        }
        XCTAssertEqual(store.state.placeholderPrefs.enabledSlots, [.dinner])
        XCTAssertEqual(store.state.placeholderSlots, [.dinner])

        await store.send(.expireSession) {
            $0.cache = $0.cache.reset()
            $0.phase = .sessionExpired(requestDate: self.date)
            $0.knownPrefs = nil
            $0.mutationNotice = nil
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertEqual(
            store.state.placeholderPrefs.enabledSlots,
            Set(MealSlot.allCases),
            "Sign-out must not leave the previous account's slot structure in the placeholder.",
        )
        XCTAssertEqual(store.state.placeholderSlots, MealSlot.allCases)
    }

    func testChangingDateShowsCachedDayWhileRevalidating() async {
        let fetch = HeldDayFetch()
        let history = date.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [log(id: "today-1")])
        let historyDay = diaryDay(date: history, logs: [log(id: "hist-1")])
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(day: todayDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache()
                    .seed(date, value: todayDay)
                    .seed(history, value: historyDay),
            ),
        ) {
            DiaryEntries()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requested, _ in
                try await fetch.fetch(requested)
            })
        }

        await store.send(.selectDate(history)) {
            var cache = $0.cache.invalidate(history)
            guard let (inFlight, token) = cache.request(history) else {
                XCTFail("Expected the history request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: historyDay,
                activity: .changingDate(from: self.date, requestDate: history, token: token),
            )
            $0.mutationNotice = nil
            $0.pendingMutationNotice = nil
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertEqual(store.state.visibleDay, historyDay,
                       "The cached target must be the visible day immediately.")
        XCTAssertEqual(store.state.visibleDay?.date, history)
        XCTAssertEqual(store.state.completedFetchCount, 0)

        await fetch.waitForCalls(1)
        let recordedCalls = await fetch.recorded
        XCTAssertEqual(recordedCalls, [history])
        guard case let .inFlight(token) = store.state.cache.entry(for: history) else {
            return XCTFail("Expected the authoritative history read to be in flight")
        }
        await fetch.resolve(historyDay)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: history, token: token, day: historyDay,
        )) {
            guard let settledCache = $0.cache.settling(
                history, token: token, result: .success(historyDay),
            ) else {
                XCTFail("Expected the history read to settle")
                return
            }
            $0.cache = settledCache
            $0.phase = .loaded(day: historyDay, activity: .settled)
            $0.knownPrefs = historyDay.prefs
            $0.completedFetchCount = 1
        }
        XCTAssertEqual(store.state.visibleDay, historyDay)
    }

    func testSavedPreferencesWriteThroughCachedDays() async {
        let history = date.addingDays(-1)
        let older = history.addingDays(-1)
        let inFlightDate = older.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [])
        let historyDay = diaryDay(date: history, logs: [])
        var cache = DiaryEntries.Cache()
            .seed(date, value: todayDay)
            .seed(history, value: historyDay)
        cache = cache.invalidate(older)
        guard let (failureInFlight, failureToken) = cache.request(older) else {
            return XCTFail("Expected the failure token")
        }
        guard let settledFailure = failureInFlight.settling(
            older, token: failureToken, result: .failure(.server("offline")),
        ) else {
            return XCTFail("Expected the failure read to settle")
        }
        cache = settledFailure
        guard let (inFlightCache, inFlightToken) = cache.request(inFlightDate) else {
            return XCTFail("Expected the in-flight token")
        }
        cache = inFlightCache
        let generationBefore = cache.generation
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(day: todayDay, activity: .settled),
                sessionGeneration: generation,
                cache: cache,
            ),
        ) {
            DiaryEntries()
        }

        let prefs = DiaryPrefs(enabledSlots: [.lunch, .dinner])
        await store.send(.applySavedPreferences(generation: generation, prefs: prefs)) {
            $0.knownPrefs = prefs
            $0.phase = .loaded(day: self.withPrefs(todayDay, prefs), activity: .settled)
            $0.cache = $0.cache.mapSettled { self.withPrefs($0, prefs) }
        }
        XCTAssertEqual(try? store.state.cache.cached(date)?.get().prefs, prefs)
        XCTAssertEqual(try? store.state.cache.cached(history)?.get().prefs, prefs)
        XCTAssertEqual(store.state.cache.cached(older), .failure(.server("offline")),
                       "A settled failure must not be rewritten as a success.")
        XCTAssertEqual(store.state.cache.entry(for: inFlightDate), .inFlight(inFlightToken))
        XCTAssertEqual(store.state.cache.generation, generationBefore)
        XCTAssertEqual(store.state.knownPrefs, prefs)
    }

    func testSavedGoalWriteThroughCachedDay() async {
        let history = date.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [])
        let historyDay = diaryDay(date: history, logs: [])
        let targets = DiaryGoalTargets(
            calorieTarget: 2230, proteinTargetG: 160, carbsTargetG: 260, fatTargetG: 80,
        )
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(day: todayDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(date, value: todayDay).seed(history, value: historyDay),
            ),
        ) {
            DiaryEntries()
        }

        await store.send(.applySavedGoal(
            generation: generation, targets: targets, effectiveDate: date,
        )) {
            $0.phase = .loaded(day: self.withGoal(todayDay, targets), activity: .settled)
            $0.cache = $0.cache.seed(self.date, value: self.withGoal(todayDay, targets))
        }
        XCTAssertEqual(try? store.state.cache.cached(date)?.get().goal, targets)
        XCTAssertEqual(try? store.state.cache.cached(history)?.get().goal, historyDay.goal,
                       "Only the effective date is rewritten.")
        XCTAssertNil(store.state.pendingGoalOverride)
    }

    func testSavedGoalDoesNotOverwriteInFlightCache() async {
        let todayDay = diaryDay(date: date, logs: [])
        var cache = DiaryEntries.Cache().seed(date, value: todayDay).invalidate(date)
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected an in-flight token")
        }
        cache = inFlight
        let targets = DiaryGoalTargets(calorieTarget: 2230)
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(
                    day: todayDay,
                    activity: .refreshing(requestDate: date, token: token),
                ),
                sessionGeneration: generation,
                cache: cache,
            ),
        ) {
            DiaryEntries()
        }

        await store.send(.applySavedGoal(
            generation: generation, targets: targets, effectiveDate: date,
        )) {
            $0.phase = .loaded(day: self.withGoal(todayDay, targets),
                               activity: .refreshing(requestDate: self.date, token: token))
            $0.pendingGoalOverride = DiaryEntries.PendingGoalOverride(
                targets: targets, date: self.date, activeToken: token,
            )
        }
        XCTAssertEqual(store.state.cache.entry(for: date), .inFlight(token),
                       "The authoritative read must keep its token.")
    }

    func testDisplayedDayForCachedDateFiltersDeletionsAndRejectsMismatchedDate() {
        let date = DiaryDeleteTestFixture.today
        let history = DiaryDeleteTestFixture.history
        let other = history.addingDays(-1)
        let todayDay = diaryDay(date: date, logs: [])
        let historyDay = DiaryDeleteTestFixture.day
        var entries = DiaryEntries.State(
            today: date,
            phase: .loaded(day: historyDay, activity: .settled),
            sessionGeneration: generation,
            cache: DiaryEntries.Cache()
                .seed(date, value: todayDay)
                .seed(history, value: historyDay)
                .seed(other, value: historyDay), // deliberately mismatched date
        )
        entries.phase = .loaded(day: historyDay, activity: .settled)
        var state = DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(
                destinationDate: history, today: date, sessionGeneration: generation,
            ),
        )
        state.deletions.records = [
            .init(id: UUID(0), intent: DiaryDeleteTestFixture.intent(), phase: .undoable),
        ]

        XCTAssertEqual(
            state.displayedDay(for: history)?.logs.map(\.id),
            DiaryDeleteTestFixture.day.logs.dropFirst().map(\.id),
            "The selected day must filter hidden rows.",
        )
        XCTAssertEqual(state.displayedDay(for: date), todayDay,
                       "Another cached date must be returned when selectedDate differs.")
        XCTAssertNil(state.displayedDay(for: other),
                     "A cached value whose snapshot date mismatches its key must not render.")
        XCTAssertNil(state.displayedDay(for: other.addingDays(-3)))

        // During a date change the retained visibleDay is still the previous day.
        var tokenCache = DiaryEntries.Cache()
        guard let (_, token) = tokenCache.request(history) else {
            return XCTFail("Expected a changing-date token")
        }
        var changing = state
        changing.diary.phase = .loaded(
            day: todayDay,
            activity: .changingDate(from: date, requestDate: history, token: token),
        )
        XCTAssertEqual(changing.displayedDay(for: history)?.logs.map(\.id),
                       historyDay.logs.dropFirst().map(\.id),
                       "The cached target, not the retained previous day, must win.")
        changing.diary.cache = changing.diary.cache.invalidate(history)
        XCTAssertNil(changing.displayedDay,
                     "An uncached date change must not return the retained previous day.")
    }

    private func diaryDay(date: LocalDiaryDate, logs: [DiaryLog]) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date,
            logs: logs,
            goal: DiaryGoalTargets(
                calorieTarget: 2000, proteinTargetG: 150,
                carbsTargetG: 250, fatTargetG: 70,
            ),
            prefs: DiaryPrefs(),
        )
    }

    private func log(id: String) -> DiaryLog {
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
