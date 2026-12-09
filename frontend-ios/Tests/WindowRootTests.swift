@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class WindowRootTests: XCTestCase {
    private struct UndoCall: Equatable, Sendable {
        let context: LogUndoClient.RequestContext
        let logID: String
        let date: LocalDiaryDate
    }

    private actor UndoGate {
        private var recordedCalls: [UndoCall] = []
        private var hasEntered = false
        private var entryContinuation: CheckedContinuation<Void, Never>?
        private var resultContinuation: CheckedContinuation<
            Result<LogUndoClient.Success, LogUndoClient.Failure>,
            Never,
        >?

        func delete(_ call: UndoCall) async -> Result<LogUndoClient.Success, LogUndoClient.Failure> {
            recordedCalls.append(call)
            hasEntered = true
            entryContinuation?.resume()
            entryContinuation = nil
            return await withCheckedContinuation { resultContinuation = $0 }
        }

        func waitForEntry() async {
            guard !hasEntered else { return }
            await withCheckedContinuation { entryContinuation = $0 }
        }

        func resolve(_ result: Result<LogUndoClient.Success, LogUndoClient.Failure>) {
            resultContinuation?.resume(returning: result)
            resultContinuation = nil
        }

        func calls() -> [UndoCall] {
            recordedCalls
        }
    }

    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    func testCameraPreparationCancelledOnTabLeaveAndSettingsOpen() async throws {
        do {
            let clock = TestClock()
            var state = WindowRoot.State(sessionGeneration: 7, today: today, selectedTab: .search)
            state.searchTab.search.catalog.phase = .idle(query: "", scope: .barcode, results: [])
            let store = makeStore(state: state)
            store.dependencies.barcodeCameraClient = BarcodeCameraClient {
                try? await clock.sleep(for: .seconds(50))
                return .ready
            }
            await store.send(.searchTab(.search(.barcode(.scanTapped)))) {
                $0.searchTab.search.barcode = .init(camera: .preparing(sessionID: UUID(0)), sessionGeneration: 7)
            }
            await store.send(.selectTab(.library)) {
                $0.selectedTab = .library
                $0.searchTab.search.barcode = .init(sessionGeneration: 7)
            }
            await store.send(.searchTab(.search(.barcode(.cameraPrepared(.ready, sessionID: UUID(0))))))
            await store.finish()
        }
        do {
            let clock = TestClock()
            var state = WindowRoot.State(sessionGeneration: 7, today: today)
            var search = FoodSearch.State(date: today, mealSlot: .breakfast, generation: 7)
            search.catalog.phase = .idle(query: "", scope: .barcode, results: [])
            state.diaryTab.path.append(.addFood(search))
            let id = try XCTUnwrap(state.diaryTab.path.ids.last)
            let store = makeStore(state: state)
            store.dependencies.barcodeCameraClient = BarcodeCameraClient {
                try? await clock.sleep(for: .seconds(50))
                return .ready
            }
            await store.send(.diaryTab(.path(.element(id: id, action: .addFood(.barcode(.scanTapped)))))) {
                $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(
                    camera: .preparing(sessionID: UUID(0)), sessionGeneration: 7,
                )
            }
            await store.send(.diaryTab(.delegate(.openSettings(.goals)))) {
                $0.selectedTab = .account
                $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(sessionGeneration: 7)
            }
            await store.receive {
                guard case .settingsTab(.open(.goals)) = $0 else { return false }
                return true
            } assert: {
                $0.settingsTab.path[id: 1] = .goals(GoalSettings.State(
                    accountID: "", today: self.today, sessionGeneration: 7, id: UUID(1),
                ))
            }
            await store.finish()
        }
    }

    func testSelectingAnotherTabCancelsTypedSearchLookupAndRejectsOldHit() async throws {
        let clock = TestClock()
        let hit = try barcodeLookupFixture()
        let code = "0123456789012"
        var state = WindowRoot.State(sessionGeneration: 7, today: today, selectedTab: .search)
        state.searchTab.search.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
        let store = makeStore(state: state)
        store.dependencies.barcodeClient = BarcodeClient { _ in
            try await clock.sleep(for: .seconds(50))
            return hit
        }
        await store.send(.searchTab(.search(.queryChanged(code)))) {
            $0.searchTab.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.searchTab(.search(.searchSubmitted))) {
            $0.searchTab.search.barcode = .init(
                barcodeInput: code, lookup: .lookingUp(requestID: UUID(0), barcode: code), sessionGeneration: 7,
            )
        }
        await store.send(.selectTab(.library)) {
            $0.selectedTab = .library
            $0.searchTab.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.searchTab(.search(.barcode(.lookupResponse(
            requestID: UUID(0),
            barcode: code,
            .success(hit),
        )))))
        XCTAssertNil(store.state.searchTab.sheet)
        XCTAssertEqual(store.state.searchTab.search.barcode.barcodeInput, code)
        await store.finish()
    }

    private func makeStore(
        state: WindowRoot.State? = nil,
        clock: TestClock<Duration>? = nil,
        undoClient: LogUndoClient = .unimplemented,
    ) -> TestStore<WindowRoot.State, WindowRoot.Action> {
        TestStore(
            initialState: state ?? WindowRoot.State(
                sessionGeneration: 7,
                today: today,
                sessionAccountID: "acct-1",
            ),
        ) {
            WindowRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            if let clock {
                $0.continuousClock = clock
            }
            $0.logUndoClient = undoClient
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

    private func productLog(
        id: String = "log-apple",
        date: LocalDiaryDate? = nil,
        name: String = "Apple",
    ) -> FoodLog {
        FoodLog(
            id: id,
            logDate: date ?? today.addingDays(-1),
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-apple", name: name)),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
    }

    private func shownToast(
        id: UUID,
        ownerID: UUID,
        log: FoodLog,
        generation: UInt64 = 7,
        accountID: String = "acct-1",
        phase: LogToast.Phase = .shown,
    ) -> LogToast {
        LogToast(
            id: id,
            ownerID: ownerID,
            logID: log.id,
            date: log.logDate,
            generation: generation,
            accountID: accountID,
            foodName: log.itemName,
            phase: phase,
        )
    }

    private func receiveDeleteFanout(
        _ store: TestStore<WindowRoot.State, WindowRoot.Action>,
        log: FoodLog,
    ) async {
        let delivery = DiaryMutationDelivery(
            generation: 7,
            editor: .deleted(id: log.id, date: log.logDate, notice: nil),
        )
        await store.receive { action in
            guard case let .diaryTab(.applyAuthoritativeMutation(actual)) = action else { return false }
            return actual == delivery
        }
        await store.receive { action in
            guard case .diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7)))) = action else {
                return false
            }
            return true
        }
        await store.receive { action in
            guard case let .diaryTab(.diary(.diary(.invalidateCachedDay(generation, date)))) = action else {
                return false
            }
            return generation == 7 && date == log.logDate
        } assert: {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(log.logDate)
        }
        await store.receive { action in
            guard case let .diaryTab(.diary(.diary(.applyDeletedLog(generation, id, onDate)))) = action else {
                return false
            }
            return generation == 7 && id == log.id && onDate == log.logDate
        } assert: {
            $0.diaryTab.diary.diary.deletedIDs[log.logDate] = [log.id]
        }
    }

    func testTabSwitchPreservesAllTabNavigationAndUpdatesSearchContext() async {
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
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
        }
        XCTAssertEqual(store.state.diaryTab.path.count, 1)
        XCTAssertEqual(store.state.searchTab.search.catalog.query, "oats")
        XCTAssertEqual(store.state.searchTab.search.catalog.scope, .custom)
        XCTAssertEqual(store.state.searchTab.search.catalog.results, [FoodSearchResult(id: "food-1", name: "Oats")])
        XCTAssertEqual(store.state.libraryTab.segment, .meals)
        XCTAssertEqual(store.state.libraryTab.meals.path.count, 1)
        XCTAssertEqual(store.state.settingsTab.path.count, 1)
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

    func testDiaryShortcutCancelsDepartedLoadPreservesDraftAndClearsClipboard() async throws {
        do {
            for destination in [SettingsDestination.goals, .mealSlots] {
                var state = WindowRoot.State(
                    sessionGeneration: 7,
                    today: today,
                    sessionAccountID: "acct-1",
                    selectedTab: .account,
                )
                state.settingsTab.path.append(.accountSettings(SettingsApiKeys.State(
                    accountID: "acct-1",
                    generation: 7,
                )))
                let accountID = try XCTUnwrap(state.settingsTab.path.ids.first)
                let gate = SettingsHeldRequest<[APIKey]>()
                let store = makeStore(state: state)
                store.dependencies.apiKeyClient.listKeys = { _ in try await gate.hold() }
                store.dependencies.apiKeyClient.isCurrentSession = { _, _ in true }
                await store.send(.settingsTab(.path(.element(id: accountID, action: .accountSettings(.onAppear))))) {
                    $0.settingsTab.path[id: accountID, case: \.accountSettings]?.hasLoaded = true
                    $0.settingsTab.path[id: accountID, case: \.accountSettings]?.activeListRequestID = UUID(0)
                    $0.settingsTab.path[id: accountID, case: \.accountSettings]?.listPhase = .loading
                }
                await gate.waitForEntry()
                await store.send(.selectTab(.diary)) { $0.selectedTab = .diary }
                await store.receive {
                    guard case .settingsTab(.clearAPIKeyClipboard) = $0 else { return false }
                    return true
                }
                let cancelledOnTabSwitch = await gate.wasCancelled()
                XCTAssertFalse(cancelledOnTabSwitch)
                XCTAssertEqual(store.state.settingsTab.path.count, 1)
                await store.send(.diaryTab(.delegate(.openSettings(destination)))) { $0.selectedTab = .account }
                await store.receive {
                    guard case .settingsTab(.open(destination)) = $0 else { return false }
                    return true
                } assert: {
                    $0.settingsTab.path[id: accountID] = nil
                    if destination == .goals {
                        $0.settingsTab.path[id: 1] = .goals(GoalSettings.State(
                            accountID: "acct-1", today: self.today, sessionGeneration: 7, id: UUID(1),
                        ))
                    } else {
                        $0.settingsTab.path[id: 3] = .mealSlots(MealSlotSettings.State(
                            accountID: "acct-1", sessionGeneration: 7, id: UUID(1),
                        ))
                    }
                }
                await gate.waitForCancellation()
                await store.finish()
            }
        }
        do {
            for destination in [SettingsDestination.goals, .mealSlots] {
                let receipt = APIKeyClipboardReceipt(changeCount: 12)
                let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
                let clock = TestClock()
                let hit = try barcodeLookupFixture()
                var state = WindowRoot.State(sessionGeneration: 7, today: today, sessionAccountID: "acct-1")
                var goals = GoalSettings.State(accountID: "acct-1", today: today, sessionGeneration: 7, id: UUID(99))
                let snapshot = GoalSnapshot(requestedDate: today, effectiveFrom: nil, source: .saved,
                                            targets: GoalTargets(calorieTarget: 2230, proteinTargetG: 150,
                                                                 carbsTargetG: 250, fatTargetG: 70))
                goals.goalPhase = .loaded(snapshot)
                goals.loadedGoalTexts = [.calories: "2230", .protein: "150", .carbs: "250", .fat: "70"]
                goals.goalTexts.calories = "2230"
                goals.goalTexts.protein = "150"
                goals.goalTexts.carbs = "250"
                goals.goalTexts.fat = "70"
                state.settingsTab.path.append(.goals(goals))
                var account = SettingsApiKeys.State(accountID: "acct-1", generation: 7)
                account.clipboardReceipt = receipt
                state.settingsTab.path.append(.accountSettings(account))
                var search = FoodSearch.State(date: today, mealSlot: .breakfast, generation: 7)
                search.catalog.phase = .idle(query: "", scope: .barcode, results: [])
                state.diaryTab.path.append(.addFood(search))
                let goalID = state.settingsTab.path.ids[0]
                let accountID = state.settingsTab.path.ids[1]
                let searchID = state.diaryTab.path.ids[0]
                let store = makeStore(state: state)
                store.dependencies.apiKeyClient.clearSecret = { receipt in cleared.withValue { $0.append(receipt) } }
                store.dependencies.barcodeClient = BarcodeClient { _ in
                    try await clock.sleep(for: .seconds(50))
                    return hit
                }
                await store.send(.settingsTab(.path(.element(
                    id: goalID,
                    action: .goals(.goalFieldChanged(.calories, "2275")),
                )))) {
                    $0.settingsTab.path[id: goalID, case: \.goals]?.goalTexts.calories = "2275"
                }
                let draft = store.state.settingsTab.path[id: goalID]
                await store.send(.diaryTab(.path(.element(
                    id: searchID,
                    action: .addFood(.queryChanged("0123456789012")),
                )))) {
                    $0.diaryTab.path[id: searchID, case: \.addFood]?.barcode = .init(
                        barcodeInput: "0123456789012",
                        sessionGeneration: 7,
                    )
                }
                await store.send(.diaryTab(.path(.element(id: searchID, action: .addFood(.searchSubmitted))))) {
                    $0.diaryTab.path[id: searchID, case: \.addFood]?.barcode = .init(
                        barcodeInput: "0123456789012",
                        lookup: .lookingUp(requestID: UUID(0), barcode: "0123456789012"), sessionGeneration: 7,
                    )
                }
                await store.send(.diaryTab(.delegate(.openSettings(destination)))) {
                    $0.selectedTab = .account
                    $0.settingsTab.path[id: accountID, case: \.accountSettings]?.clipboardReceipt = nil
                    $0.diaryTab.path[id: searchID, case: \.addFood]?.barcode = .init(
                        barcodeInput: "0123456789012",
                        sessionGeneration: 7,
                    )
                }
                await store.receive {
                    guard case .settingsTab(.open(destination)) = $0 else { return false }
                    return true
                } assert: {
                    $0.settingsTab.path[id: accountID] = nil
                    if destination == .mealSlots {
                        $0.settingsTab.path[id: 10] = .mealSlots(MealSlotSettings.State(
                            accountID: "acct-1", sessionGeneration: 7, id: UUID(1),
                        ))
                    }
                }
                await store.send(.diaryTab(.path(.element(id: searchID, action: .addFood(.barcode(.lookupResponse(
                    requestID: UUID(0), barcode: "0123456789012", .success(hit),
                )))))))
                XCTAssertNil(store.state.diaryTab.sheet)
                XCTAssertEqual(store.state.settingsTab.path[id: goalID], draft)
                XCTAssertEqual(cleared.value, [receipt])
                XCTAssertNil(store.state.apiKeysClipboardReceipt)
                await store.finish()
            }
        }
    }

    func testWindowForwardsDiaryMutationsAndSettingsWritebackToDiary() async {
        do {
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
        do {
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
            } assert: {
                $0.diaryTab.diary.diary.knownPrefs = prefs
            }
            await store.finish()
        }
    }

    func testTodayChangedFansOutSettingsThenDiaryThenOtherTabs() async {
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
        )
        let store = makeStore(state: state)
        let nextDay = today.addingDays(1)
        await store.send(.todayChanged(nextDay)) {
            $0.today = nextDay
        }
        await store.receive {
            guard case .settingsTab(.todayChanged(nextDay)) = $0 else { return false }
            return true
        } assert: {
            $0.settingsTab.today = nextDay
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
        store.exhaustivity = .off
        await store.finish()
    }

    func testLoggedToastAutoDismissReplacementRestartsTimerAndDismissCancels() async {
        do {
            let clock = TestClock()
            let ownerID = UUID(40)
            let log = productLog()
            var state = WindowRoot.State(
                sessionGeneration: 7,
                today: today,
                sessionAccountID: "acct-1",
            )
            state.diaryTab.pendingFoodLogFeedbackOwnerID = ownerID
            let store = makeStore(state: state, clock: clock)

            await store.send(.diaryTab(.delegate(.foodLogged(log, presentation: .diaryAddFood)))) {
                $0.diaryTab.pendingFoodLogFeedbackOwnerID = nil
            }
            await store.receive { action in
                guard case let .logged(actual, actualOwnerID) = action else { return false }
                return actual == log && actualOwnerID == ownerID
            } assert: {
                $0.toast = self.shownToast(id: UUID(0), ownerID: ownerID, log: log)
            }
            XCTAssertEqual(store.state.toast?.message, "Logged Apple")
            XCTAssertEqual(store.state.toast?.tone, .success)
            XCTAssertEqual(store.state.toast?.phase, .shown)
            XCTAssertEqual(store.state.toast?.actionTitle, "Undo")

            await clock.advance(by: .milliseconds(5999))
            XCTAssertNotNil(store.state.toast, "The toast dismissed before its six-second deadline.")
            await clock.advance(by: .milliseconds(1))
            await store.receive { action in
                guard case let .timerFired(id) = action else { return false }
                return id == UUID(0)
            } assert: {
                $0.toast = nil
            }
            await store.finish()
        }
        do {
            let clock = TestClock()
            let store = makeStore(clock: clock)
            let ownerID = UUID(40)
            let first = productLog(id: "log-first", name: "First")
            let second = productLog(id: "log-second", name: "Second")
            let third = productLog(id: "log-third", name: "Third")

            await store.send(.logged(first, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(0), ownerID: ownerID, log: first)
            }
            await clock.advance(by: .seconds(3))
            await store.send(.logged(second, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(1), ownerID: ownerID, log: second)
            }
            await clock.advance(by: .seconds(3))
            XCTAssertEqual(
                store.state.toast?.logID,
                second.id,
                "The prior toast's original deadline cleared its replacement.",
            )
            await clock.advance(by: .seconds(3))
            await store.receive { action in
                guard case let .timerFired(id) = action else { return false }
                return id == UUID(1)
            } assert: {
                $0.toast = nil
            }

            await store.send(.logged(third, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(2), ownerID: ownerID, log: third)
            }
            await store.send(.dismissTapped) {
                $0.toast = nil
            }
            await clock.advance(by: .seconds(7))
            XCTAssertNil(store.state.toast, "Explicit dismissal did not cancel the pending timer.")
            await store.finish()
        }
    }

    func testUndoFailureRetrySingleFlightAndReplacementStillDeletes() async {
        do {
            let clock = TestClock()
            let ownerID = UUID(40)
            let log = productLog(id: "retry-log")
            let calls = LockIsolated<[UndoCall]>([])
            let results = LockIsolated<[Result<LogUndoClient.Success, LogUndoClient.Failure>]>([
                .failure(.requestFailed),
                .success(.alreadyMissing),
            ])
            let undoClient = LogUndoClient { context, id, date in
                calls.withValue { $0.append(UndoCall(context: context, logID: id, date: date)) }
                return results.withValue { $0.removeFirst() }
            }
            let store = makeStore(clock: clock, undoClient: undoClient)
            let context = LogUndoClient.RequestContext(accountID: "acct-1", generation: 7, ownerID: ownerID)
            let firstAttemptID = UUID(1)
            let retryAttemptID = UUID(3)

            await store.send(.logged(log, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(0), ownerID: ownerID, log: log)
            }
            await store.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: firstAttemptID,
                    context: context,
                    logID: log.id,
                    date: log.logDate,
                )
                $0.toast = self.shownToast(id: firstAttemptID, ownerID: ownerID, log: log, phase: .undoing)
            }
            await store.receive { action in
                guard case let .undoCompleted(id, generation, result) = action else { return false }
                return id == firstAttemptID && generation == 7 && result == .failure(.requestFailed)
            } assert: {
                $0.pendingUndo = nil
                $0.toast = self.shownToast(id: UUID(2), ownerID: ownerID, log: log, phase: .undoFailed)
            }
            XCTAssertEqual(store.state.toast?.message, "Couldn’t remove the log.")
            XCTAssertEqual(store.state.toast?.actionTitle, "Retry")
            XCTAssertNil(store.state.diaryTab.diary.diary.deletedIDs[log.logDate])
            await clock.advance(by: .seconds(1))
            XCTAssertEqual(calls.value.count, 1, "A failed Undo retried without user input.")

            await store.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: retryAttemptID,
                    context: context,
                    logID: log.id,
                    date: log.logDate,
                )
                $0.toast = self.shownToast(id: retryAttemptID, ownerID: ownerID, log: log, phase: .undoing)
            }
            await store.receive { action in
                guard case let .undoCompleted(id, generation, result) = action else { return false }
                return id == retryAttemptID && generation == 7 && result == .success(.alreadyMissing)
            } assert: {
                $0.pendingUndo = nil
                $0.toast = self.shownToast(id: UUID(4), ownerID: ownerID, log: log, phase: .undone)
            }
            XCTAssertEqual(calls.value, [
                UndoCall(context: context, logID: log.id, date: log.logDate),
                UndoCall(context: context, logID: log.id, date: log.logDate),
            ])
            await receiveDeleteFanout(store, log: log)
            XCTAssertEqual(store.state.diaryTab.diary.diary.deletedIDs[log.logDate], [log.id])
            await clock.advance(by: .milliseconds(5999))
            XCTAssertEqual(
                store.state.toast?.phase,
                .undone,
                "Undo success did not receive a fresh six-second lifetime.",
            )
            XCTAssertEqual(store.state.toast?.message, "Removed")
            XCTAssertEqual(store.state.toast?.tone, .success)
            await clock.advance(by: .milliseconds(1))
            await store.receive { action in
                guard case let .timerFired(id) = action else { return false }
                return id == UUID(4)
            } assert: {
                $0.toast = nil
            }
            await store.finish()
        }
        do {
            let clock = TestClock()
            let ownerID = UUID(40)
            let first = productLog(id: "held-undo")
            let second = productLog(id: "replacement-toast", name: "Pear")
            let gate = UndoGate()
            let undoClient = LogUndoClient { context, id, date in
                await gate.delete(UndoCall(context: context, logID: id, date: date))
            }
            let store = makeStore(clock: clock, undoClient: undoClient)
            let attemptID = UUID(1)
            let context = LogUndoClient.RequestContext(accountID: "acct-1", generation: 7, ownerID: ownerID)

            await store.send(.logged(first, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(0), ownerID: ownerID, log: first)
            }
            await store.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: attemptID,
                    context: context,
                    logID: first.id,
                    date: first.logDate,
                )
                $0.toast = self.shownToast(id: attemptID, ownerID: ownerID, log: first, phase: .undoing)
            }
            await gate.waitForEntry()
            await store.send(.undoTapped)
            let callsAfterSecondTap = await gate.calls()
            XCTAssertEqual(callsAfterSecondTap.count, 1, "A second tap started a concurrent DELETE.")
            await clock.advance(by: .seconds(7))
            XCTAssertEqual(store.state.toast?.phase, .undoing, "The in-flight Undo timed out with its timer.")

            await store.send(.logged(second, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(2), ownerID: ownerID, log: second)
            }
            await store.send(.undoTapped)
            let callsWhileReplacementVisible = await gate.calls()
            XCTAssertEqual(
                callsWhileReplacementVisible.count,
                1,
                "The replacement toast bypassed the window-wide single flight.",
            )
            await gate.resolve(.success(.deleted))
            await store.receive { action in
                guard case let .undoCompleted(id, generation, result) = action else { return false }
                return id == attemptID && generation == 7 && result == .success(.deleted)
            } assert: {
                $0.pendingUndo = nil
                $0.toast = self.shownToast(id: UUID(2), ownerID: ownerID, log: second)
            }
            let completedCalls = await gate.calls()
            XCTAssertEqual(completedCalls, [
                UndoCall(context: context, logID: first.id, date: first.logDate),
            ])
            await receiveDeleteFanout(store, log: first)
            XCTAssertEqual(store.state.diaryTab.diary.diary.deletedIDs[first.logDate], [first.id])
            XCTAssertEqual(store.state.toast?.logID, second.id, "The old completion changed the replacement toast.")
            await store.send(.dismissTapped) {
                $0.toast = nil
            }
            await store.finish()
        }
    }

    func testUndoCompletionGuardsStaleSessionAndUnauthorizedExpiresSession() async {
        do {
            var state = WindowRoot.State(
                sessionGeneration: 8,
                today: today,
                sessionAccountID: "acct-2",
            )
            let newOwnerID = UUID(80)
            let newLog = productLog(id: "new-session-log", name: "New Apple")
            state.toast = shownToast(
                id: UUID(81),
                ownerID: newOwnerID,
                log: newLog,
                generation: 8,
                accountID: "acct-2",
            )
            let store = makeStore(state: state)
            let newToast = store.state.toast

            await store.send(.undoCompleted(
                id: UUID(1),
                generation: 7,
                result: .success(.deleted),
            ))
            XCTAssertEqual(store.state.toast, newToast)
            await store.send(.undoCompleted(
                id: UUID(1),
                generation: 7,
                result: .failure(.sessionExpired),
            ))
            XCTAssertEqual(store.state.toast, newToast)
            XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs.isEmpty)
            await store.finish()
        }
        do {
            let clock = TestClock()
            let ownerID = UUID(40)
            let log = productLog(id: "unauthorized-undo")
            let undoClient = LogUndoClient { _, _, _ in .failure(.sessionExpired) }
            let store = makeStore(clock: clock, undoClient: undoClient)
            let attemptID = UUID(1)

            await store.send(.logged(log, ownerID: ownerID)) {
                $0.toast = self.shownToast(id: UUID(0), ownerID: ownerID, log: log)
            }
            await store.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: attemptID,
                    context: LogUndoClient.RequestContext(accountID: "acct-1", generation: 7, ownerID: ownerID),
                    logID: log.id,
                    date: log.logDate,
                )
                $0.toast = self.shownToast(id: attemptID, ownerID: ownerID, log: log, phase: .undoing)
            }
            await store.receive { action in
                guard case let .undoCompleted(id, generation, result) = action else { return false }
                return id == attemptID && generation == 7 && result == .failure(.sessionExpired)
            } assert: {
                $0.pendingUndo = nil
                $0.toast = nil
                $0.isEndingSession = true
            }
            await receiveRowWorkStop(store)
            await store.receive(\.delegate, .sessionExpired(
                selectedDate: today,
                generation: 7,
                reason: .expired,
            ))
            await receiveRowWorkExpiry(store)
            XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs.isEmpty)
            await store.finish()
        }
    }

    func testSessionExpiryFromEveryTabBubblesOnce() async {
        let store = makeStore()
        let expiries: [WindowRoot.Action] = [
            .diaryTab(.delegate(.sessionExpired(selectedDate: today))),
            .searchTab(.delegate(.sessionExpired)),
            .libraryTab(.delegate(.sessionExpired)),
            .settingsTab(.delegate(.sessionExpired)),
        ]
        for (index, expiry) in expiries.enumerated() {
            if index == 0 {
                await store.send(expiry) { $0.isEndingSession = true }
            } else {
                await store.send(expiry)
            }
            await receiveRowWorkStop(store)
            await store.receive(\.delegate, .sessionExpired(
                selectedDate: today,
                generation: 7,
                reason: .expired,
            ))
            await receiveRowWorkExpiry(store)
        }
        await store.finish()
    }

    func testPendingDeleteUndoRestoresAndTimeoutDismissReplaceBackgroundCommitOnce() async throws {
        do {
            let story = DiaryDeleteWindowStory()
            let intent = DiaryDeleteTestFixture.intent()
            let id = await story.start()
            let deleted = story.store.state.toast
            XCTAssertEqual(deleted?.kind, .deleted(id))
            XCTAssertEqual(deleted?.message, "Deleted Historical Oats")
            XCTAssertEqual(deleted?.tone, .info)
            XCTAssertEqual(deleted?.actionTitle, "Undo")
            await story.clock.advance(by: .milliseconds(5999))
            await story.undo(id: id, intent: intent)
            XCTAssertEqual(story.store.state.toast?.message, "Restored Historical Oats")
            XCTAssertEqual(story.store.state.toast?.tone, .success)
            XCTAssertNil(story.store.state.toast?.actionTitle)
            XCTAssertNil(story.store.state.pendingUndo)
            XCTAssertNil(story.store.state.pendingRestoreDeletionID)
            XCTAssertEqual(story.diary.diary.visibleDay, DiaryDeleteTestFixture.day)
            await story.store.send(.diaryTab(.delegate(.logDeleteRestored(id: UUID(999), intent: intent))))
            await story.store.send(.diaryTab(.diary(.deletions(.restore(UUID(999))))))
            await story.clock.advance(by: .seconds(7))
            let toastID = try XCTUnwrap(story.store.state.toast?.id)
            await story.store.receive { action in
                if case .timerFired(id: toastID) = action {
                    return true
                }
                return false
            } assert: { $0.toast = nil }
            let calls = await story.gate.calls
            XCTAssertTrue(calls.isEmpty)
            await story.finish()
        }
        do {
            for event in 0 ..< 4 {
                let story = DiaryDeleteWindowStory()
                let intent = DiaryDeleteTestFixture.intent()
                let id = await story.start()
                switch event {
                case 0:
                    let toastID = try XCTUnwrap(story.store.state.toast?.id)
                    await story.clock.advance(by: .milliseconds(5999))
                    let before = await story.gate.calls
                    XCTAssertTrue(before.isEmpty)
                    await story.clock.advance(by: .milliseconds(1))
                    await story.store.receive { action in
                        if case .timerFired(id: toastID) = action {
                            return true
                        }
                        return false
                    } assert: { $0.toast = nil }
                    await story.receiveDay(.deletions(.commit(id))) {
                        $0.diaryTab.diary.deletions.records[0].phase = .committing
                    }
                case 1: await story.dismiss(id: id)
                case 2: await story.logged()
                default: await story.background(id: id)
                }
                await story.gate.waitForCalls(1)
                await story.background(id: nil)
                await story.store.send(.diaryTab(.diary(.deletions(.commit(id)))))
                let calls = await story.gate.calls
                XCTAssertEqual(calls.count, 1)
                if event == 2 {
                    XCTAssertEqual(story.store.state.toast?.kind, .logged)
                }
                await story.success(id: id, intent: intent, missing: event.isMultiple(of: 2))
                XCTAssertTrue(story.diary.deletions.records.isEmpty)
                XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
                await story.finish()
            }
        }
    }

    func testMultipleDeletesCommitUndoAndSettleOutOfOrder() async throws {
        do {
            for succeeds in [false, true] {
                let story = DiaryDeleteWindowStory()
                let first = await story.start()
                let second = await story.start(1)
                DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: [
                    DiaryDeleteTestFixture.intent().logID, DiaryDeleteTestFixture.intent(1).logID,
                ])
                await story.gate.waitForCalls(1)
                await story.undo(id: second, intent: DiaryDeleteTestFixture.intent(1))
                DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: [DiaryDeleteTestFixture.intent().logID])
                if succeeds {
                    await story.success(id: first, intent: DiaryDeleteTestFixture.intent())
                } else {
                    await story.failure(id: first, intent: DiaryDeleteTestFixture.intent())
                    DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: [])
                }
                let calls = await story.gate.calls
                XCTAssertEqual(calls.map(\.context.ownerID), [first])
                await story.finish()
            }
        }
        do {
            for firstSuccess in [false, true] {
                for secondSuccess in [false, true] {
                    for reversed in [false, true] {
                        for reverseReads in [false, true] {
                            let story = DiaryDeleteWindowStory()
                            let first = await story.start()
                            let second = await story.start(1)
                            await story.dismiss(id: second)
                            await story.gate.waitForCalls(2)
                            let completions = reversed
                                ? [(second, 1, secondSuccess), (first, 0, firstSuccess)]
                                : [(first, 0, firstSuccess), (second, 1, secondSuccess)]
                            var tokens: [DiaryEntries.Token] = []
                            for (position, completion) in completions.enumerated() {
                                let (id, index, success) = completion
                                if success {
                                    await story.success(
                                        id: id, intent: DiaryDeleteTestFixture.intent(index), settleRead: false,
                                    )
                                    guard case let .inFlight(token) = story.diary.diary.cache.entry(
                                        for: DiaryDeleteTestFixture.history,
                                    )
                                    else { return XCTFail("The successful DELETE must own a real held mutation GET.") }
                                    tokens.append(token)
                                } else {
                                    await story.failure(id: id, intent: DiaryDeleteTestFixture.intent(index))
                                }
                                XCTAssertNil(story.diary.deletions.records.first { $0.id == id })
                                if position == 0 {
                                    XCTAssertEqual(story.diary.deletions.records.count, 1)
                                    XCTAssertEqual(story.diary.deletions.records[0].id, completions[1].0)
                                    XCTAssertEqual(story.diary.deletions.records[0].phase, .committing)
                                }
                            }
                            let expectedHidden = Set(
                                [(0, firstSuccess), (1, secondSuccess)]
                                    .filter(\.1).map { DiaryDeleteTestFixture.intent($0.0).logID },
                            )
                            DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: expectedHidden)
                            let dates = await story.reads.dates
                            XCTAssertEqual(dates.count, [firstSuccess, secondSuccess].filter(\.self).count)
                            XCTAssertEqual(dates, Array(repeating: DiaryDeleteTestFixture.history, count: tokens.count))
                            XCTAssertEqual(
                                story.diary.diary.deletedIDs[DiaryDeleteTestFixture.history] ?? [],
                                expectedHidden,
                            )
                            XCTAssertTrue(story.diary.deletions.records.isEmpty)
                            if tokens.count == 2 {
                                XCTAssertNotEqual(
                                    tokens[0],
                                    tokens[1],
                                    "The second mutation must retire the first GET token.",
                                )
                            }
                            let releaseOrder = reverseReads ? Array(tokens.indices.reversed()) : Array(tokens.indices)
                            for index in releaseOrder {
                                if index == tokens.count - 1 {
                                    await story.finishRead(index: index, day: DiaryDeleteTestFixture.day)
                                } else {
                                    await story.finishStaleRead(
                                        index: index, token: tokens[index], day: DiaryDeleteTestFixture.day,
                                    )
                                }
                                DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: expectedHidden)
                                XCTAssertEqual(
                                    story.diary.diary.deletedIDs[DiaryDeleteTestFixture.history] ?? [], expectedHidden,
                                )
                                XCTAssertTrue(story.diary.deletions.records.isEmpty)
                            }
                            XCTAssertEqual(story.diary.diary.completedFetchCount, tokens.isEmpty ? 0 : 1)
                            let completed = await story.reads.completed
                            XCTAssertEqual(completed, Set(tokens.indices))
                            let calls = await story.gate.calls
                            XCTAssertEqual(calls.count, 2)
                            XCTAssertEqual(Set(calls.map(\.context.ownerID)), [first, second])
                            if !firstSuccess || !secondSuccess {
                                let lastFailure = try XCTUnwrap(completions.last { !$0.2 })
                                XCTAssertEqual(
                                    story.diary.rowFailure,
                                    .delete(DiaryDeleteTestFixture.intent(lastFailure.1)),
                                )
                                await story.store.send(.diaryTab(.diary(.dismissRowFailure))) {
                                    $0.diaryTab.diary.rowFailure = nil
                                }
                            }
                            await story.finish()
                        }
                    }
                }
            }
        }
    }

    func testCommittingDeleteHiddenAcrossDatesAndFailureRetryPreservesIntent() async {
        do {
            for succeeds in [false, true] {
                for resolveOffDate in [false, true] {
                    let story = DiaryDeleteWindowStory()
                    let id = await story.start()
                    await story.dismiss(id: id)
                    await story.gate.waitForCalls(1)
                    await story.select(DiaryDeleteTestFixture.today)
                    XCTAssertTrue(story.diary.canOpenNutrition)
                    XCTAssertTrue(story.diary.deletions.hiddenLogIDs(on: DiaryDeleteTestFixture.today).isEmpty)
                    if !resolveOffDate {
                        await story.select(DiaryDeleteTestFixture.history)
                        XCTAssertFalse(story.diary.canOpenNutrition)
                        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 8)
                        DiaryDeleteTestFixture.assertDisplay(
                            story.diary,
                            hidden: [DiaryDeleteTestFixture.intent().logID],
                        )
                    }
                    if succeeds {
                        await story.success(id: id, intent: DiaryDeleteTestFixture.intent())
                    } else {
                        await story.failure(id: id, intent: DiaryDeleteTestFixture.intent())
                    }
                    if resolveOffDate {
                        let readsBefore = await story.reads.dates
                        XCTAssertEqual(readsBefore, [DiaryDeleteTestFixture.today])
                        await story.select(DiaryDeleteTestFixture.history)
                    }
                    DiaryDeleteTestFixture.assertDisplay(
                        story.diary, hidden: succeeds ? [DiaryDeleteTestFixture.intent().logID] : [],
                    )
                    await story.finish()
                }
            }
        }
        do {
            let story = DiaryDeleteWindowStory()
            let intent = DiaryDeleteTestFixture.intent()
            let id = await story.start()
            await story.dismiss(id: id)
            await story.gate.waitForCalls(1)
            await story.failure(id: id, intent: intent)
            await story.clock.advance(by: .seconds(30))
            await story.select(DiaryDeleteTestFixture.today, settle: false)
            await story.store.send(.diaryTab(.diary(.retryRowFailure)))
            XCTAssertEqual(story.diary.rowFailure, .delete(intent))
            await story.finishRead(index: 0, day: DiaryDaySnapshot(date: DiaryDeleteTestFixture.today))
            await story.store.send(.diaryTab(.diary(.retryRowFailure))) { $0.diaryTab.diary.rowFailure = nil }
            let retryID = UUID(story.nextID)
            await story.receiveDay(.deletions(.deleteNow(intent))) {
                $0.diaryTab.diary.deletions.records = [.init(id: retryID, intent: intent, phase: .committing)]
            }
            await story.gate.waitForCalls(2)
            await story.store.send(.diaryTab(.diary(.retryRowFailure)))
            XCTAssertNil(story.store.state.toast)
            await story.select(DiaryDeleteTestFixture.history)
            await story.success(id: retryID, intent: intent)
            let calls = await story.gate.calls
            XCTAssertEqual(calls.map(\.logID), [intent.logID, intent.logID])
            XCTAssertEqual(calls.map(\.date), [intent.date, intent.date])
            await story.store.send(.diaryTab(.diary(.dismissRowFailure)))
            await story.finish()
        }
    }

    func testNetworkUndoAndRowDeleteCommitUseIndependentCancellation() async {
        for networkFirst in [false, true] {
            for succeeds in [false, true] {
                for networkSucceeds in [false, true] {
                    let story = DiaryDeleteWindowStory()
                    let log = await story.logged()
                    let attemptID = await story.networkUndo()
                    await story.gate.waitForCalls(1)
                    let id = await story.start()
                    await story.dismiss(id: id)
                    await story.gate.waitForCalls(2)
                    if networkFirst {
                        await story.networkResult(id: attemptID, log: log, success: networkSucceeds)
                    }
                    if succeeds {
                        await story.success(id: id, intent: DiaryDeleteTestFixture.intent())
                    } else {
                        await story.failure(id: id, intent: DiaryDeleteTestFixture.intent())
                    }
                    if !networkFirst {
                        await story.networkResult(id: attemptID, log: log, success: networkSucceeds)
                    }
                    let cancelled = await story.gate.cancelled
                    XCTAssertTrue(cancelled.isEmpty)
                    await story.finish()
                }
            }
        }
    }

    func testSignOutStopsRowWorkHeldMoveCopyAndUndoableDelete() async {
        do {
            for committing in [false, true] {
                let story = DiaryDeleteWindowStory()
                let signOuts = LockIsolated(0)
                story.store.dependencies.sessionClient.signOut = { signOuts.withValue { $0 += 1 }; return .completed }
                await story.start()
                if committing {
                    await story.start(1)
                    await story.start(2)
                    await story.gate.waitForCalls(2)
                }
                await story.store.send(.signOut) {
                    $0.isEndingSession = true
                    $0.toast = nil
                    $0.pendingUndo = nil
                    $0.pendingRestoreDeletionID = nil
                }
                await receiveRowWorkStop(story.store)
                await receiveRowWorkExpiry(story.store)
                if committing {
                    await story.gate.waitForCancellations(2)
                }
                await story.store.send(.diaryTab(.diary(.deleteRow(id: DiaryDeleteTestFixture.intent(3).logID))))
                await story.store.send(.diaryTab(.diary(.retryRowFailure)))
                await story.store.send(.diaryTab(.diary(.deletions(.completed(UUID(0), .success(.deleted))))))
                await story.clock.advance(by: .seconds(7))
                await story.finish()
                XCTAssertEqual(signOuts.value, 1)
                let calls = await story.gate.calls
                XCTAssertEqual(calls.count, committing ? 2 : 0)
            }
        }
        do {
            let story = DiaryRowActionWindowStory()
            let signOuts = LockIsolated(0)
            story.store.dependencies.sessionClient.signOut = {
                signOuts.withValue { $0 += 1 }
                return .completed
            }
            let move = await story.move(0)
            let copy = await story.copy(2)
            let deletion = await story.delete(6)
            XCTAssertEqual(story.diary.deletions.undoableID, deletion.id)
            XCTAssertEqual(story.store.state.toast?.kind, .deleted(deletion.id))

            await story.store.send(.signOut) {
                $0.isEndingSession = true
                $0.toast = nil
                $0.pendingUndo = nil
                $0.pendingRestoreDeletionID = nil
            }
            await story.receiveDay(.stopRowWork) {
                $0.diaryTab.diary.rowWorkStopped = true
                $0.diaryTab.diary.rowFailure = nil
            }
            await story.receiveDay(.deletions(.expire)) {
                $0.diaryTab.diary.deletions.isStopped = true
                $0.diaryTab.diary.deletions.records = []
            }
            await story.receiveDay(.rowActions(.expire)) {
                $0.diaryTab.diary.rowActions.isStopped = true
                $0.diaryTab.diary.rowActions.inFlight = [:]
            }
            await story.gate.waitForCancellations(2)
            XCTAssertTrue(story.store.state.isEndingSession)
            XCTAssertNil(story.store.state.toast)
            XCTAssertNil(story.store.state.pendingRestoreDeletionID)
            XCTAssertTrue(story.diary.rowWorkStopped)
            XCTAssertTrue(story.diary.deletions.isStopped)
            XCTAssertTrue(story.diary.rowActions.isStopped)
            let deleteCalls = await story.deleteGate.calls
            XCTAssertTrue(deleteCalls.isEmpty, "Sign-out must not commit an undoable delete.")

            await story.store.send(.diaryTab(.diary(.rowActions(.move(move)))))
            await story.store.send(.diaryTab(.diary(.rowActions(.copy(copy)))))
            await story.store.send(.diaryTab(.diary(.delegate(
                .logMoved(DiaryRowActionFixture.returned(), toSlot: .lunch),
            ))))
            await story.store.send(.diaryTab(.delegate(.logCopied(DiaryRowActionFixture.created()))))
            XCTAssertNil(story.store.state.toast)
            XCTAssertNil(story.diary.rowFailure)
            XCTAssertTrue(story.diary.rowActions.inFlight.isEmpty)
            let calls = await story.gate.calls.count
            XCTAssertEqual(calls, 2)
            await story.finish()
            XCTAssertEqual(signOuts.value, 1)
        }
    }

    func testDelayedRestoreAcknowledgementKeepsNewerLoggedAndDeletedToast() async throws {
        for newerDeleted in [false, true] {
            let clock = TestClock()
            let gate = DiaryDeleteTestGate()
            var state = WindowRoot.State(
                sessionGeneration: 7, today: DiaryDeleteTestFixture.today,
                sessionAccountID: DiaryDeleteTestFixture.account,
            )
            state.diaryTab.diary = DiaryDeleteTestFixture.diary
            let store = TestStore(initialState: state) {
                DiaryDeleteMailbox(base: WindowRoot()) { action in
                    if case .diaryTab(.delegate(.logDeleteRestored)) = action {
                        return true
                    }
                    return false
                }
            } withDependencies: {
                $0.uuid = .incrementing
                $0.continuousClock = clock
                $0.logUndoClient = gate.client
            }
            let intent = DiaryDeleteTestFixture.intent()
            await store.send(.feature(.diaryTab(.diary(.deleteRow(id: intent.logID)))))
            await store.receive {
                if case .feature(.diaryTab(.diary(.deletions(.delete(intent))))) = $0 {
                    return true
                }; return false
            } assert: {
                $0.diaryTab.diary.deletions.records = [.init(id: UUID(0), intent: intent, phase: .undoable)]
            }
            await store.receive {
                if case .feature(.diaryTab(.diary(.deletions(.delegate(.started))))) = $0 {
                    return true
                }; return false
            }
            await store.receive {
                if case .feature(.diaryTab(.diary(.delegate(.deletionStarted)))) = $0 {
                    return true
                }; return false
            }
            await store.receive {
                if case .feature(.diaryTab(.delegate(.logDeletePending))) = $0 {
                    return true
                }; return false
            } assert: {
                $0.toast = LogToast(
                    id: UUID(1), ownerID: UUID(0), logID: intent.logID, date: intent.date,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: intent.foodName, phase: .shown, kind: .deleted(UUID(0)),
                )
            }
            await store.send(.feature(.undoTapped)) { $0.toast = nil; $0.pendingRestoreDeletionID = UUID(0) }
            await store.receive {
                if case .feature(.diaryTab(.diary(.deletions(.restore(UUID(0)))))) = $0 {
                    return true
                }; return false
            } assert: { $0.diaryTab.diary.deletions.records = [] }
            await store.receive {
                if case .feature(.diaryTab(.diary(.deletions(.delegate(.restored))))) = $0 {
                    return true
                }; return false
            }
            await store.receive {
                if case .feature(.diaryTab(.diary(.delegate(.deletionRestored)))) = $0 {
                    return true
                }; return false
            }
            var captured: WindowRoot.Action?
            await store.receive { action in
                guard case let .held(actual) = action,
                      case .diaryTab(.delegate(.logDeleteRestored(id: UUID(0), intent: intent))) = actual
                else { return false }
                captured = actual
                return true
            }
            XCTAssertEqual(store.state.diaryTab.diary.displayedDay, DiaryDeleteTestFixture.day)
            await clock.advance(by: .seconds(1))
            let newer = newerDeleted ? LogToast.Kind.deleted(UUID(2)) : .logged
            if newerDeleted {
                let second = DiaryDeleteTestFixture.intent(1)
                await store.send(.feature(.diaryTab(.diary(.deleteRow(id: second.logID)))))
                await store.receive { action in
                    if case .feature(.diaryTab(.diary(.deletions(.delete(second))))) = action {
                        return true
                    }
                    return false
                } assert: {
                    $0.diaryTab.diary.deletions.records = [.init(id: UUID(2), intent: second, phase: .undoable)]
                }
                await store.receive { action in
                    if case .feature(.diaryTab(.diary(.deletions(.delegate(.started))))) = action {
                        return true
                    }
                    return false
                }
                await store.receive { action in
                    if case .feature(.diaryTab(.diary(.delegate(.deletionStarted)))) = action {
                        return true
                    }
                    return false
                }
                await store.receive { action in
                    if case .feature(.diaryTab(.delegate(.logDeletePending))) = action {
                        return true
                    }
                    return false
                } assert: {
                    $0.pendingRestoreDeletionID = nil
                    $0.toast = LogToast(
                        id: UUID(3), ownerID: UUID(2), logID: "hist-log-002",
                        date: DiaryDeleteTestFixture.history, generation: 7,
                        accountID: DiaryDeleteTestFixture.account, foodName: "Historical Yogurt",
                        phase: .shown, kind: newer,
                    )
                }
            } else {
                let log = productLog()
                await store.send(.feature(.logged(log, ownerID: UUID(55)))) {
                    $0.pendingRestoreDeletionID = nil
                    $0.toast = self.shownToast(id: UUID(2), ownerID: UUID(55), log: log)
                }
            }
            let newerToast = store.state.toast
            try await store.send(.feature(XCTUnwrap(captured)))
            XCTAssertEqual(store.state.toast, newerToast)
            XCTAssertEqual(store.state.toast?.kind, newer)
            if newerDeleted {
                XCTAssertEqual(store.state.diaryTab.diary.deletions.undoableID, UUID(2))
                await clock.advance(by: .seconds(5))
                XCTAssertEqual(store.state.toast, newerToast)
                await store.send(.feature(.undoTapped)) { $0.toast = nil; $0.pendingRestoreDeletionID = UUID(2) }
                await store.receive { action in
                    if case .feature(.diaryTab(.diary(.deletions(.restore(UUID(2)))))) = action {
                        return true
                    }
                    return false
                } assert: { $0.diaryTab.diary.deletions.records = [] }
                await store.receive { action in
                    if case .feature(.diaryTab(.diary(.deletions(.delegate(.restored))))) = action {
                        return true
                    }
                    return false
                }
                await store.receive { action in
                    if case .feature(.diaryTab(.diary(.delegate(.deletionRestored)))) = action {
                        return true
                    }
                    return false
                }
                var restored: WindowRoot.Action?
                await store.receive { action in
                    guard case let .held(actual) = action else { return false }
                    restored = actual
                    return true
                }
                try await store.send(.feature(XCTUnwrap(restored))) {
                    $0.pendingRestoreDeletionID = nil
                    $0.toast = LogToast(
                        id: UUID(4), ownerID: UUID(2), logID: "hist-log-002",
                        date: DiaryDeleteTestFixture.history, generation: 7,
                        accountID: DiaryDeleteTestFixture.account, foodName: "Historical Yogurt",
                        phase: .shown, kind: .restored,
                    )
                }
            }
            await store.send(.feature(.dismissTapped)) { $0.toast = nil }
            let calls = await gate.calls
            XCTAssertTrue(calls.isEmpty)
            await store.finish()
        }
    }

    func testMovedAndCopiedToastsCommitReplacedUndoableDelete() async {
        let created = FoodLog(
            id: "copied-created",
            logDate: DiaryDeleteTestFixture.today,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "qa-apple", name: "Copied Apple")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let copyStory = DiaryRowActionWindowStory()
        let copyDelete = await copyStory.delete(0)
        await copyStory.store.send(.diaryTab(.delegate(.logCopied(created)))) {
            $0.toast = LogToast(
                id: UUID(2), ownerID: UUID(3), logID: created.id, date: created.logDate,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: created.itemName, phase: .shown, kind: .copied,
            )
        }
        await copyStory.receiveDay(.deletions(.commit(copyDelete.id))) {
            if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: {
                $0.id == copyDelete.id
            }) {
                $0.diaryTab.diary.deletions.records[index].phase = .committing
            }
        }
        XCTAssertEqual(copyStory.store.state.toast?.message, "Copied to Today")
        XCTAssertEqual(copyStory.store.state.toast?.actionTitle, "Undo")

        await copyStory.store.send(.undoTapped) {
            $0.pendingUndo = WindowUndoAttempt(
                id: UUID(4),
                context: LogUndoClient.RequestContext(
                    accountID: DiaryDeleteTestFixture.account, generation: 7, ownerID: UUID(3),
                ),
                logID: created.id,
                date: created.logDate,
            )
            $0.toast = LogToast(
                id: UUID(4), ownerID: UUID(3), logID: created.id, date: created.logDate,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: created.itemName, phase: .undoing, kind: .copied,
            )
        }
        await copyStory.deleteGate.waitForCalls(2)
        let undoResult: Result<LogUndoClient.Success, LogUndoClient.Failure> = .success(.deleted)
        await copyStory.deleteGate.resolve(UUID(3), undoResult)
        await copyStory.store.receive {
            if case .undoCompleted(UUID(4), 7, .success(.deleted)) = $0 {
                return true
            }
            return false
        } assert: {
            $0.pendingUndo = nil
            $0.toast = LogToast(
                id: UUID(5), ownerID: UUID(3), logID: created.id, date: created.logDate,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: created.itemName, phase: .undone, kind: .copied,
            )
        }
        await receiveDeleteFanout(copyStory.store, log: created)
        await copyStory.completeDeletion(copyDelete.id, intent: copyDelete.intent)
        let copyCalls = await copyStory.deleteGate.calls
        XCTAssertEqual(copyCalls.filter { $0.logID == created.id }.count, 1)
        XCTAssertEqual(copyCalls.filter { $0.logID == copyDelete.intent.logID }.count, 1)
        XCTAssertEqual(copyStory.diary.diary.visibleDay?.logs.count, 7)
        XCTAssertEqual(copyStory.store.state.toast?.kind, .copied)
        await copyStory.store.send(.dismissTapped) { $0.toast = nil }
        await copyStory.finish()

        let timeoutStory = DiaryRowActionWindowStory()
        let timeoutDelete = await timeoutStory.delete(1)
        await timeoutStory.store.send(.diaryTab(.delegate(.logCopied(created)))) {
            $0.toast = LogToast(
                id: UUID(2), ownerID: UUID(3), logID: created.id, date: created.logDate,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: created.itemName, phase: .shown, kind: .copied,
            )
        }
        await timeoutStory.receiveDay(.deletions(.commit(timeoutDelete.id))) {
            if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: {
                $0.id == timeoutDelete.id
            }) {
                $0.diaryTab.diary.deletions.records[index].phase = .committing
            }
        }
        await timeoutStory.clock.advance(by: .seconds(6))
        await timeoutStory.store.receive {
            if case .timerFired(id: UUID(2)) = $0 {
                return true
            }
            return false
        } assert: { $0.toast = nil }
        let timeoutCalls = await timeoutStory.deleteGate.calls
        XCTAssertTrue(timeoutCalls.allSatisfy { $0.logID != created.id })
        await timeoutStory.store.send(.diaryTab(.diary(.stopRowWork))) {
            $0.diaryTab.diary.rowWorkStopped = true
        }
        await timeoutStory.receiveDay(.deletions(.expire)) {
            $0.diaryTab.diary.deletions.isStopped = true
            $0.diaryTab.diary.deletions.records = []
        }
        await timeoutStory.receiveDay(.rowActions(.expire)) {
            $0.diaryTab.diary.rowActions.isStopped = true
        }
        await timeoutStory.deleteGate.waitForCancellations(1)
        await timeoutStory.finish()
    }

    private func receiveRowWorkStop(_ store: TestStore<WindowRoot.State, WindowRoot.Action>) async {
        let matches: (WindowRoot.Action) -> Bool = { action in
            if case .diaryTab(.diary(.stopRowWork)) = action {
                return true
            }
            return false
        }
        if store.state.diaryTab.diary.rowWorkStopped, store.state.diaryTab.diary.rowFailure == nil {
            await store.receive(matches)
        } else {
            await store.receive(matches) {
                $0.diaryTab.diary.rowWorkStopped = true
                $0.diaryTab.diary.rowFailure = nil
            }
        }
    }

    private func receiveRowWorkExpiry(_ store: TestStore<WindowRoot.State, WindowRoot.Action>) async {
        let deletionMatches: (WindowRoot.Action) -> Bool = { action in
            if case .diaryTab(.diary(.deletions(.expire))) = action {
                return true
            }
            return false
        }
        if store.state.diaryTab.diary.deletions.isStopped, store.state.diaryTab.diary.deletions.records.isEmpty {
            await store.receive(deletionMatches)
        } else {
            await store.receive(deletionMatches) {
                $0.diaryTab.diary.deletions.isStopped = true
                $0.diaryTab.diary.deletions.records = []
            }
        }
        let rowActionMatches: (WindowRoot.Action) -> Bool = { action in
            if case .diaryTab(.diary(.rowActions(.expire))) = action {
                return true
            }
            return false
        }
        if store.state.diaryTab.diary.rowActions.isStopped,
           store.state.diaryTab.diary.rowActions.inFlight.isEmpty
        {
            await store.receive(rowActionMatches)
        } else {
            await store.receive(rowActionMatches) {
                $0.diaryTab.diary.rowActions.isStopped = true
                $0.diaryTab.diary.rowActions.inFlight = [:]
            }
        }
    }
}
