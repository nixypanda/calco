@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class WindowRootTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    func testCameraPreparationCancelledOnTabLeaveAndSettingsOpen() async throws {
        do {
            let clock = TestClock()
            var state = WindowRoot.State(sessionGeneration: 7, today: today, selectedTab: .search)
            state.searchTab.search.isScannerPresented = true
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
            search.isScannerPresented = true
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
        state.searchTab.search.catalog.phase = .idle(query: "oats", scope: .all, results: [])
        state.searchTab.search.isScannerPresented = true
        let store = makeStore(state: state)
        store.dependencies.barcodeClient = BarcodeClient { _ in
            try await clock.sleep(for: .seconds(50))
            return hit
        }
        await store.send(.searchTab(.search(.barcode(.barcodeChanged(code))))) {
            $0.searchTab.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.searchTab(.search(.barcode(.lookupSubmitted)))) {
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
            scope: .myFoods,
            results: [LogItemSearchResult.product(FoodSearchResult(id: "food-1", name: "Oats"), lastUsed: nil)],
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
        XCTAssertEqual(store.state.searchTab.search.catalog.scope, .myFoods)
        XCTAssertEqual(
            store.state.searchTab.search.catalog.results,
            [LogItemSearchResult.product(FoodSearchResult(id: "food-1", name: "Oats"), lastUsed: nil)],
        )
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
                search.isScannerPresented = true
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
                    action: .addFood(.barcode(.barcodeChanged("0123456789012"))),
                )))) {
                    $0.diaryTab.path[id: searchID, case: \.addFood]?.barcode = .init(
                        barcodeInput: "0123456789012",
                        sessionGeneration: 7,
                    )
                }
                await store.send(.diaryTab(.path(.element(
                    id: searchID,
                    action: .addFood(.barcode(.lookupSubmitted)),
                )))) {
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
            $0.libraryTab.library.today = nextDay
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

    func testSessionExpiryFromEveryTabBubblesOnce() async {
        let store = makeStore()
        let expiries: [WindowRoot.Action] = [
            .diaryTab(.delegate(.sessionExpired(selectedDate: today))),
            .searchTab(.delegate(.sessionExpired)),
            .libraryTab(.delegate(.sessionExpired)),
            .settingsTab(.delegate(.sessionExpired)),
        ]
        for expiry in expiries {
            await store.send(expiry)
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

    func testMultipleImmediateDeletesSettleOutOfOrder() async throws {
        for firstSuccess in [false, true] {
            for secondSuccess in [false, true] {
                for reversed in [false, true] {
                    for reverseReads in [false, true] {
                        let story = DiaryDeleteWindowStory()
                        let first = await story.start()
                        let second = await story.start(1)
                        DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: [
                            DiaryDeleteTestFixture.intent().logID, DiaryDeleteTestFixture.intent(1).logID,
                        ])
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

    func testCommittingDeleteHiddenAcrossDatesAndFailureRetryPreservesIntent() async {
        do {
            for succeeds in [false, true] {
                for resolveOffDate in [false, true] {
                    let story = DiaryDeleteWindowStory()
                    let id = await story.start()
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
            await story.failure(id: id, intent: intent)
            await story.clock.advance(by: .seconds(30))
            let callsAfterFailure = await story.gate.calls
            XCTAssertEqual(callsAfterFailure.count, 1, "A failed immediate delete retried without user input.")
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
            XCTAssertNil(story.diary.rowFailure)
            await story.select(DiaryDeleteTestFixture.history)
            await story.success(id: retryID, intent: intent)
            let calls = await story.gate.calls
            XCTAssertEqual(calls.map(\.logID), [intent.logID, intent.logID])
            XCTAssertEqual(calls.map(\.date), [intent.date, intent.date])
            await story.finish()
        }
    }

    func testSignOutStopsHeldMoveCopyAndImmediateDelete() async {
        do {
            let story = DiaryDeleteWindowStory()
            let signOuts = LockIsolated(0)
            story.store.dependencies.sessionClient.signOut = { signOuts.withValue { $0 += 1 }; return .completed }
            let first = await story.start()
            let second = await story.start(1)
            await story.gate.waitForCalls(2)
            await story.store.send(.signOut)
            await receiveRowWorkStop(story.store)
            await receiveRowWorkExpiry(story.store)
            await story.gate.waitForCancellations(2)
            await story.store.send(.diaryTab(.diary(.deleteRow(id: DiaryDeleteTestFixture.intent(2).logID))))
            await story.store.send(.diaryTab(.diary(.retryRowFailure)))
            await story.store.send(.diaryTab(.diary(.deletions(.completed(first, .success(.deleted))))))
            await story.store.send(.diaryTab(.diary(.deletions(.settled(first)))))
            await story.store.send(.diaryTab(.diary(.deletions(.completed(second, .success(.deleted))))))
            await story.store.send(.diaryTab(.diary(.deletions(.settled(second)))))
            XCTAssertTrue(story.diary.deletions.isStopped)
            XCTAssertTrue(story.diary.deletions.records.isEmpty)
            XCTAssertNil(story.diary.rowFailure)
            await story.finish()
            XCTAssertEqual(signOuts.value, 1)
            let calls = await story.gate.calls
            XCTAssertEqual(calls.map(\.context.ownerID), [first, second])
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
            XCTAssertEqual(story.diary.deletions.records.map(\.id), [deletion.id])
            XCTAssertEqual(story.diary.deletions.records.first?.phase, .committing)

            await story.store.send(.signOut)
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
            await story.deleteGate.waitForCancellations(1)
            XCTAssertTrue(story.diary.rowWorkStopped)
            XCTAssertTrue(story.diary.deletions.isStopped)
            XCTAssertTrue(story.diary.rowActions.isStopped)
            let deleteCallsBeforeLateWork = await story.deleteGate.calls
            XCTAssertEqual(deleteCallsBeforeLateWork.count, 1)
            XCTAssertEqual(deleteCallsBeforeLateWork.first?.context.ownerID, deletion.id)

            await story.store.send(.diaryTab(.diary(.rowActions(.move(move)))))
            await story.store.send(.diaryTab(.diary(.rowActions(.copy(copy)))))
            await story.store.send(.diaryTab(.diary(.delegate(
                .logMoved(DiaryRowActionFixture.returned(), toSlot: .lunch),
            ))))
            await story.store.send(.diaryTab(.diary(.delegate(.logCopied(DiaryRowActionFixture.created())))))
            await story.store.send(.diaryTab(.diary(.deletions(.completed(deletion.id, .success(.deleted))))))
            await story.store.send(.diaryTab(.diary(.deletions(.settled(deletion.id)))))
            XCTAssertNil(story.diary.rowFailure)
            XCTAssertTrue(story.diary.rowActions.inFlight.isEmpty)
            XCTAssertTrue(story.diary.deletions.records.isEmpty)
            let calls = await story.gate.calls.count
            XCTAssertEqual(calls, 2)
            let deleteCalls = await story.deleteGate.calls
            XCTAssertEqual(deleteCalls.count, 1)
            await story.finish()
            XCTAssertEqual(signOuts.value, 1)
        }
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
