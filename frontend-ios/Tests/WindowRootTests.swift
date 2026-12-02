@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class WindowRootTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    private func makeStore(
        state: WindowRoot.State? = nil,
    ) -> TestStore<WindowRoot.State, WindowRoot.Action> {
        TestStore(
            initialState: state ?? WindowRoot.State(
                sessionGeneration: 7,
                today: today,
                sessionAccountID: "acct-1",
                settingsID: UUID(0),
            ),
        ) {
            WindowRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.sessionClient = .unimplemented
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                DiaryDaySnapshot(date: requestedDate)
            })
        }
    }

    func testTabSwitchPreservesAllTabNavigationAndUpdatesSearchContext() async {
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
            settingsID: UUID(0),
        )
        let selectedDate = today.addingDays(-2)
        state.diaryTab.diary = DiaryDay.State(date: selectedDate, today: today, sessionGeneration: 7)
        state.diaryTab.path.append(.addFood(FoodSearch.State(
            date: selectedDate,
            mealSlot: .breakfast,
            generation: 7,
        )))
        state.searchTab.search.catalog.phase = .loaded(
            requestID: UUID(1),
            query: "oats",
            scope: .custom,
            results: [FoodSearchResult(id: "food-1", name: "Oats")],
        )
        state.libraryTab.segment = .meals
        state.libraryTab.meals.path.append(.detail(MealShow.State(
            context: state.libraryTab.meals.context,
            mealID: "meal-1",
        )))
        state.settingsTab.path.append(.accountSettings(SettingsApiKeys.State(
            accountID: "acct-1",
            generation: 7,
        )))
        let store = makeStore(state: state)

        await store.send(.selectTab(.search)) {
            $0.selectedTab = .search
        }
        await store.receive { action in
            guard case let .searchTab(.search(.updateContext(date, slot))) = action else { return false }
            return date == selectedDate && slot == nil
        } assert: {
            $0.searchTab.search.catalog.originDate = selectedDate
            $0.searchTab.search.catalog.originMealSlot = nil
            $0.searchTab.search.history.contextDate = selectedDate
            $0.searchTab.search.history.contextMealSlot = nil
            $0.searchTab.search.history.recents = .idle
            $0.searchTab.search.quickAdd.originDate = selectedDate
            $0.searchTab.search.quickAdd.originMealSlot = nil
        }
        XCTAssertEqual(store.state.diaryTab.path.count, 1)
        XCTAssertEqual(store.state.searchTab.search.catalog.query, "oats")
        XCTAssertEqual(store.state.searchTab.search.catalog.scope, .custom)
        XCTAssertEqual(store.state.searchTab.search.catalog.results, [FoodSearchResult(id: "food-1", name: "Oats")])
        XCTAssertEqual(store.state.libraryTab.segment, .meals)
        XCTAssertEqual(store.state.libraryTab.meals.path.count, 1)
        XCTAssertEqual(store.state.settingsTab.path.count, 1)
        await store.send(.selectTab(.library)) {
            $0.selectedTab = .library
        }
        await store.send(.selectTab(.account)) {
            $0.selectedTab = .account
        }
        await store.send(.selectTab(.diary)) {
            $0.selectedTab = .diary
        }
        await store.receive {
            guard case .settingsTab(.clearAPIKeyClipboard) = $0 else { return false }
            return true
        }
        await store.finish()
    }

    func testDiaryOpenSettingsSelectsAccountRootAndClearsClipboardReceipt() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 12)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
            settingsID: UUID(0),
        )
        var apiKeys = SettingsApiKeys.State(accountID: "acct-1", generation: 7)
        apiKeys.clipboardReceipt = receipt
        state.settingsTab.path.append(.accountSettings(apiKeys))
        let store = TestStore(initialState: state) {
            WindowRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.sessionClient = .unimplemented
            $0.apiKeyClient = APIKeyClient(
                listKeys: { _ in [] },
                createKey: { _, _ in throw CancellationError() },
                revokeKey: { _, _ in },
                copySecret: { _, _, _ in nil },
                clearSecret: { value in cleared.withValue { $0.append(value) } },
                isCurrentSession: { _, _ in true },
            )
        }
        await store.send(.diaryTab(.delegate(.openSettings))) {
            $0.selectedTab = .account
            $0.settingsTab.path = StackState()
        }
        XCTAssertTrue(store.state.settingsTab.path.isEmpty)
        XCTAssertNil(store.state.apiKeysClipboardReceipt)
        XCTAssertEqual(cleared.value, [receipt])
        await store.finish()
    }

    func testLeavingSettingsTabClearsOwnedClipboardReceiptAndRetainsPath() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 9)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
            selectedTab: .account,
            settingsID: UUID(0),
        )
        var apiKeys = SettingsApiKeys.State(accountID: "acct-1", generation: 7)
        apiKeys.clipboardReceipt = receipt
        state.settingsTab.path.append(.accountSettings(apiKeys))
        let store = TestStore(initialState: state) {
            WindowRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.sessionClient = .unimplemented
            $0.apiKeyClient = APIKeyClient(
                listKeys: { _ in [] },
                createKey: { _, _ in throw CancellationError() },
                revokeKey: { _, _ in },
                copySecret: { _, _, _ in nil },
                clearSecret: { value in cleared.withValue { $0.append(value) } },
                isCurrentSession: { _, _ in true },
            )
        }

        await store.send(.selectTab(.diary)) {
            $0.selectedTab = .diary
        }
        await store.receive {
            guard case .settingsTab(.clearAPIKeyClipboard) = $0 else { return false }
            return true
        } assert: {
            var child = apiKeys
            child.clipboardReceipt = nil
            $0.settingsTab.path[id: 0] = .accountSettings(child)
        }
        XCTAssertEqual(store.state.settingsTab.path.count, 1)
        XCTAssertNil(store.state.apiKeysClipboardReceipt)
        XCTAssertEqual(cleared.value, [receipt])
        await store.finish()
    }

    func testDiaryMutationFromSearchAndLibraryForwardsExactLogAndDate() async {
        let store = makeStore()
        let date = today.addingDays(-1)
        let log = FoodLog(
            id: "log-from-search",
            logDate: date,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "125", unit: "g"),
            notes: "with milk",
        )
        let delivery = DiaryMutationDelivery(generation: 7, logs: [log])
        await store.send(.searchTab(.delegate(.diaryMutated(delivery))))
        await store.receive {
            guard case let .diaryTab(.applyAuthoritativeMutation(forwarded)) = $0 else { return false }
            return forwarded == delivery
                && forwarded.logs == [log]
                && forwarded.affectedDates == [date]
        }
        await store.receive {
            guard case .diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7)))) = $0 else {
                return false
            }
            return true
        }
        await store.receive {
            guard case .diaryTab(.diary(.diary(.invalidateCachedDay(generation: 7, date: date)))) = $0 else {
                return false
            }
            return true
        } assert: {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(date)
        }
        let diaryLog = CalCoStoreMapping.diaryLog(from: log)
        await store.receive {
            guard case .diaryTab(.diary(.diary(.applySavedLog(
                generation: 7,
                log: diaryLog,
                replacingID: "log-from-search",
                onDate: date,
            )))) = $0 else { return false }
            return true
        } assert: {
            $0.diaryTab.diary.diary.savedLogOverrides[date] = ["log-from-search": diaryLog]
        }

        let libraryLog = FoodLog(
            id: "log-from-library",
            logDate: date,
            mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-2", name: "Pear")),
            quantity: NutritionQuantity(amount: "80", unit: "g"),
        )
        let libraryDelivery = DiaryMutationDelivery(generation: 7, logs: [libraryLog])
        await store.send(.libraryTab(.delegate(.diaryMutated(libraryDelivery))))
        await store.receive {
            guard case let .diaryTab(.applyAuthoritativeMutation(forwarded)) = $0 else { return false }
            return forwarded == libraryDelivery
                && forwarded.logs == [libraryLog]
                && forwarded.affectedDates == [date]
        }
        await store.receive {
            guard case .diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7)))) = $0 else {
                return false
            }
            return true
        }
        await store.receive {
            guard case .diaryTab(.diary(.diary(.invalidateCachedDay(generation: 7, date: date)))) = $0 else {
                return false
            }
            return true
        }
        let libraryDiaryLog = CalCoStoreMapping.diaryLog(from: libraryLog)
        await store.receive {
            guard case .diaryTab(.diary(.diary(.applySavedLog(
                generation: 7,
                log: libraryDiaryLog,
                replacingID: "log-from-library",
                onDate: date,
            )))) = $0 else { return false }
            return true
        } assert: {
            $0.diaryTab.diary.diary.savedLogOverrides[date] = [
                "log-from-search": diaryLog,
                "log-from-library": libraryDiaryLog,
            ]
        }
        await store.finish()
    }

    func testSettingsGoalAndPreferencesWritebackReachesDiary() async {
        let store = makeStore()
        let targets = DiaryGoalTargets(calorieTarget: 2200, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 80)
        let effectiveDate = today.addingDays(1)
        let prefs = DiaryPrefs(enabledSlots: [.breakfast, .dinner])
        await store.send(.settingsTab(.delegate(.goalSaved(targets: targets, effectiveDate: effectiveDate))))
        await store.receive {
            guard case .diaryTab(.applySavedGoal(targets: targets, effectiveDate: effectiveDate)) = $0 else {
                return false
            }
            return true
        }
        await store.receive {
            guard case .diaryTab(.diary(.diary(.applySavedGoal(
                generation: 7,
                targets: targets,
                effectiveDate: effectiveDate,
            )))) = $0 else { return false }
            return true
        }
        await store.send(.settingsTab(.delegate(.preferencesSaved(prefs))))
        await store.receive {
            guard case .diaryTab(.applySavedPreferences(prefs)) = $0 else { return false }
            return true
        }
        await store.receive {
            guard case .diaryTab(.diary(.diary(.applySavedPreferences(generation: 7, prefs: prefs)))) = $0 else {
                return false
            }
            return true
        }
        await store.finish()
    }

    func testTodayChangedFansOutSettingsThenDiaryThenOtherTabs() async {
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
            settingsID: UUID(0),
        )
        state.diaryTab.path.append(.nutrition(NutritionDetails.State(
            date: today,
            today: today,
            sessionGeneration: 7,
        )))
        let store = makeStore(state: state)
        let nextDay = today.addingDays(1)
        await store.send(.todayChanged(nextDay)) {
            $0.today = nextDay
        }
        await store.receive {
            guard case .settingsTab(.todayChanged(nextDay)) = $0 else { return false }
            return true
        }
        await store.receive {
            guard case .diaryTab(.todayChanged(nextDay)) = $0 else { return false }
            return true
        } assert: {
            $0.diaryTab.today = nextDay
        }
        await store.receive {
            guard case .searchTab(.todayChanged(nextDay)) = $0 else { return false }
            return true
        } assert: {
            $0.searchTab.today = nextDay
        }
        await store.receive {
            guard case .libraryTab(.todayChanged(nextDay)) = $0 else { return false }
            return true
        } assert: {
            $0.libraryTab.today = nextDay
        }
        await store.receive {
            guard case .settingsTab(.settings(.todayChanged(nextDay))) = $0 else { return false }
            return true
        } assert: {
            $0.settingsTab.settings.today = nextDay
        }
        await store.receive {
            guard case .diaryTab(.path(.element(
                id: 0,
                action: .nutrition(.todayChanged(nextDay)),
            ))) = $0 else { return false }
            return true
        } assert: {
            $0.diaryTab.path[id: 0] = .nutrition(NutritionDetails.State(
                date: self.today,
                today: nextDay,
                sessionGeneration: 7,
            ))
        }
        await store.receive {
            guard case .diaryTab(.diary(.diary(.foregroundRefresh(newToday: nextDay)))) = $0 else {
                return false
            }
            return true
        } assert: {
            $0.diaryTab.diary.diary.today = nextDay
            var cache = $0.diaryTab.diary.diary.cache.invalidate(nextDay)
            guard let (inFlight, token) = cache.request(nextDay) else {
                XCTFail("Expected the day refresh to create a request")
                return
            }
            cache = inFlight
            $0.diaryTab.diary.diary.cache = cache
            $0.diaryTab.diary.diary.phase = .initialLoading(requestDate: nextDay, token: token)
        }
        await store.receive {
            guard case .diaryTab(.diary(.latest(.contextChanged(date: nextDay, today: nextDay)))) = $0 else {
                return false
            }
            return true
        } assert: {
            $0.diaryTab.diary.latest.destinationDate = nextDay
            $0.diaryTab.diary.latest.today = nextDay
            $0.diaryTab.diary.latest.phase = .idle(destinationDate: nextDay)
        }
        await store.receive {
            guard case let .diaryTab(.diary(.diary(.diaryReceived(
                generation,
                requestDate,
                token,
                day,
            )))) = $0 else { return false }
            guard case let .initialLoading(requestDate: expectedDate, token: expectedToken) =
                store.state.diaryTab.diary.diary.phase
            else {
                return false
            }
            return generation == 7
                && requestDate == nextDay
                && expectedDate == nextDay
                && token == expectedToken
                && day == DiaryDaySnapshot(date: nextDay)
        } assert: {
            let fresh = DiaryDaySnapshot(date: nextDay)
            guard case let .initialLoading(requestDate: expectedDate, token) = $0.diaryTab.diary.diary.phase,
                  expectedDate == nextDay
            else {
                XCTFail("Expected the requested day to be loading")
                return
            }
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.settling(
                nextDay,
                token: token,
                result: .success(fresh),
            ) ?? $0.diaryTab.diary.diary.cache
            $0.diaryTab.diary.diary.phase = .loaded(day: fresh, activity: .settled)
            $0.diaryTab.diary.diary.completedFetchCount += 1
        }
        await store.finish()
        XCTAssertEqual(store.state.today, nextDay)
        XCTAssertEqual(store.state.diaryTab.today, nextDay)
        XCTAssertEqual(store.state.searchTab.today, nextDay)
        XCTAssertEqual(store.state.libraryTab.today, nextDay)
    }

    func testSessionExpiryFromEveryTabBubblesOnce() async {
        let store = makeStore()
        await store.send(.diaryTab(.delegate(.sessionExpired(selectedDate: today))))
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await store.send(.searchTab(.delegate(.sessionExpired)))
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await store.send(.libraryTab(.delegate(.sessionExpired)))
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await store.send(.settingsTab(.delegate(.sessionExpired)))
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await store.finish()
    }
}
