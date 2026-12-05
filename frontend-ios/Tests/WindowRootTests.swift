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

    func testLeavingSearchTabCancelsCameraPreparation() async {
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

    func testOpeningSettingsFromDiaryStopsAddFoodCamera() async throws {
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

    func testOpeningSettingsFromDiaryCancelsTypedAddFoodLookupAndRejectsOldHit() async throws {
        let clock = TestClock()
        let hit = try barcodeLookupFixture()
        let code = "0123456789012"
        var state = WindowRoot.State(sessionGeneration: 7, today: today)
        var search = FoodSearch.State(date: today, mealSlot: .breakfast, generation: 7)
        search.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
        state.diaryTab.path.append(.addFood(search))
        let id = try XCTUnwrap(state.diaryTab.path.ids.last)
        let store = makeStore(state: state)
        store.dependencies.barcodeClient = BarcodeClient { _ in
            try await clock.sleep(for: .seconds(50))
            return hit
        }
        await store.send(.diaryTab(.path(.element(id: id, action: .addFood(.queryChanged(code)))))) {
            $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.diaryTab(.path(.element(id: id, action: .addFood(.searchSubmitted))))) {
            $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(
                barcodeInput: code, lookup: .lookingUp(requestID: UUID(0), barcode: code), sessionGeneration: 7,
            )
        }
        await store.send(.diaryTab(.delegate(.openSettings(.mealSlots)))) {
            $0.selectedTab = .account
            $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.receive {
            guard case .settingsTab(.open(.mealSlots)) = $0 else { return false }
            return true
        } assert: {
            $0.settingsTab.path[id: 1] = .mealSlots(MealSlotSettings.State(
                accountID: "", sessionGeneration: 7, id: UUID(1),
            ))
        }
        let response = BarcodeScan.Action.lookupResponse(requestID: UUID(0), barcode: code, .success(hit))
        await store.send(.diaryTab(.path(.element(id: id, action: .addFood(.barcode(response))))))
        XCTAssertNil(store.state.diaryTab.sheet)
        XCTAssertEqual(store.state.diaryTab.path[id: id, case: \.addFood]?.barcode.barcodeInput, code)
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

    func testDiaryOpenSettingsSelectsRequestedEditorAndClearsClipboardReceipt() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 12)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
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
        await store.send(.diaryTab(.delegate(.openSettings(.goals)))) {
            $0.selectedTab = .account
            $0.settingsTab.path[id: state.settingsTab.path.ids.first!, case: \.accountSettings]?.clipboardReceipt = nil
        }
        await store.receive {
            guard case .settingsTab(.open(.goals)) = $0 else { return false }
            return true
        } assert: {
            $0.settingsTab.path = StackState()
            $0.settingsTab.path[id: 1] = .goals(GoalSettings.State(
                accountID: "acct-1", today: self.today, sessionGeneration: 7, id: UUID(0),
            ))
        }
        XCTAssertEqual(store.state.settingsTab.path.count, 1)
        XCTAssertNil(store.state.apiKeysClipboardReceipt)
        XCTAssertEqual(cleared.value, [receipt])
        await store.finish()
    }

    func testDiaryShortcutCancelsDepartedAPIKeysLoad() async throws {
        for destination in [SettingsDestination.goals, .mealSlots] {
            var state = WindowRoot.State(
                sessionGeneration: 7,
                today: today,
                sessionAccountID: "acct-1",
                selectedTab: .account,
            )
            state.settingsTab.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7)))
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

    func testDiaryShortcutCleanupPreservesProtectedDraftAndShowsDestination() async throws {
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
                    $0.settingsTab.path[id: 6] = .mealSlots(MealSlotSettings.State(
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

    func testLeavingSettingsTabClearsOwnedClipboardReceiptAndRetainsPath() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 9)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
            selectedTab: .account,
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
        } assert: {
            $0.diaryTab.diary.diary.knownPrefs = prefs
        }
        await store.finish()
    }

    func testTodayChangedFansOutSettingsThenDiaryThenOtherTabs() async {
        var state = WindowRoot.State(
            sessionGeneration: 7,
            today: today,
            sessionAccountID: "acct-1",
        )
        state.diaryTab.path.append(.nutrition(NutritionDetails.State(
            date: today,
            today: today,
            sessionGeneration: 7,
        )))
        state.settingsTab.path.append(.goals(GoalSettings.State(
            accountID: "acct-1", today: today, sessionGeneration: 7, id: UUID(99),
        )))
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
            guard case .settingsTab(.path(.element(id: 1, action: .goals(.todayChanged(nextDay))))) = $0
            else { return false }
            return true
        } assert: {
            $0.settingsTab.path[id: 1, case: \.goals]?.today = nextDay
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
            $0.diaryTab.diary.diary.knownPrefs = fresh.prefs
        }
        await store.finish()
        XCTAssertEqual(store.state.today, nextDay)
        XCTAssertEqual(store.state.diaryTab.today, nextDay)
        XCTAssertEqual(store.state.searchTab.today, nextDay)
        XCTAssertEqual(store.state.libraryTab.today, nextDay)
    }

    func testLoggedFoodShowsToastAndAutoDismissesAfterSixSeconds() async {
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

    func testReplacingToastRestartsDismissTimerAndDismissCancelsIt() async {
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

    func testUndoSuccessDeliversAuthoritativeDeleteAndRemovedToast() async {
        let clock = TestClock()
        let ownerID = UUID(40)
        let log = productLog(id: "undo-log")
        let calls = LockIsolated<[UndoCall]>([])
        let undoClient = LogUndoClient { context, id, date in
            calls.withValue { $0.append(UndoCall(context: context, logID: id, date: date)) }
            return .success(.deleted)
        }
        let store = makeStore(clock: clock, undoClient: undoClient)
        let context = LogUndoClient.RequestContext(accountID: "acct-1", generation: 7, ownerID: ownerID)
        let attemptID = UUID(1)

        await store.send(.logged(log, ownerID: ownerID)) {
            $0.toast = self.shownToast(id: UUID(0), ownerID: ownerID, log: log)
        }
        await store.send(.undoTapped) {
            $0.pendingUndo = WindowUndoAttempt(id: attemptID, context: context, logID: log.id, date: log.logDate)
            $0.toast = self.shownToast(id: attemptID, ownerID: ownerID, log: log, phase: .undoing)
        }
        await store.receive { action in
            guard case let .undoCompleted(id, generation, result) = action else { return false }
            return id == attemptID && generation == 7 && result == .success(.deleted)
        } assert: {
            $0.pendingUndo = nil
            $0.toast = self.shownToast(id: UUID(2), ownerID: ownerID, log: log, phase: .undone)
        }
        XCTAssertEqual(calls.value, [UndoCall(context: context, logID: log.id, date: log.logDate)])
        await receiveDeleteFanout(store, log: log)
        XCTAssertEqual(store.state.diaryTab.diary.diary.deletedIDs[log.logDate], [log.id])
        XCTAssertEqual(store.state.toast?.message, "Removed")
        XCTAssertNil(store.state.toast?.actionTitle)

        await clock.advance(by: .milliseconds(5999))
        XCTAssertEqual(store.state.toast?.phase, .undone, "Undo success did not receive a fresh six-second lifetime.")
        await clock.advance(by: .milliseconds(1))
        await store.receive { action in
            guard case let .timerFired(id) = action else { return false }
            return id == UUID(2)
        } assert: {
            $0.toast = nil
        }
        await store.finish()
    }

    func testUndo404IsSuccess() async {
        let clock = TestClock()
        let ownerID = UUID(40)
        let log = productLog(id: "already-deleted")
        let undoClient = LogUndoClient { _, _, _ in .success(.alreadyMissing) }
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
            return id == attemptID && generation == 7 && result == .success(.alreadyMissing)
        } assert: {
            $0.pendingUndo = nil
            $0.toast = self.shownToast(id: UUID(2), ownerID: ownerID, log: log, phase: .undone)
        }
        await receiveDeleteFanout(store, log: log)
        XCTAssertEqual(store.state.diaryTab.diary.diary.deletedIDs[log.logDate], [log.id])
        XCTAssertEqual(store.state.toast?.phase, .undone)
        await store.send(.dismissTapped) {
            $0.toast = nil
        }
        await store.finish()
    }

    func testUndoFailureRequiresExplicitRetryAndThenSucceeds() async {
        let clock = TestClock()
        let ownerID = UUID(40)
        let log = productLog(id: "retry-log")
        let calls = LockIsolated<[UndoCall]>([])
        let results = LockIsolated<[Result<LogUndoClient.Success, LogUndoClient.Failure>]>([
            .failure(.requestFailed),
            .success(.deleted),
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
            return id == retryAttemptID && generation == 7 && result == .success(.deleted)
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
        await store.send(.dismissTapped) {
            $0.toast = nil
        }
        await store.finish()
    }

    func testUndoIsSingleFlightAndStillDeletesWhenItsToastIsReplaced() async {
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

    func testStaleUndoCompletionCannotMutateNewSession() async {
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

    func testCurrentUndoUnauthorizedExpiresSessionWithoutDeleting() async {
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

    func testSessionExpiryFromEveryTabBubblesOnce() async {
        let store = makeStore()
        await store.send(.diaryTab(.delegate(.sessionExpired(selectedDate: today)))) {
            $0.isEndingSession = true
        }
        await receiveRowWorkStop(store)
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await receiveRowWorkExpiry(store)
        await store.send(.searchTab(.delegate(.sessionExpired)))
        await receiveRowWorkStop(store)
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await receiveRowWorkExpiry(store)
        await store.send(.libraryTab(.delegate(.sessionExpired)))
        await receiveRowWorkStop(store)
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await receiveRowWorkExpiry(store)
        await store.send(.settingsTab(.delegate(.sessionExpired)))
        await receiveRowWorkStop(store)
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        await receiveRowWorkExpiry(store)
        await store.finish()
    }

    func testPendingDeleteUndoShowsRestoredOnlyAfterOwnedAcknowledgement() async throws {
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

    func testPendingDeleteTimeoutDismissReplaceAndBackgroundCommitOnce() async throws {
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

    func testDeleteADeleteBBackgroundAndStaleUndoPreserveAtomicOwnership() async {
        let story = DiaryDeleteWindowStory()
        let first = await story.start()
        let second = await story.start(1)
        await story.gate.waitForCalls(1)
        XCTAssertEqual(story.diary.deletions.records.map(\.phase), [.committing, .undoable])
        await story.background(id: second)
        await story.gate.waitForCalls(2)
        await story.store.send(.diaryTab(.diary(.deletions(.restore(first)))))
        XCTAssertNil(story.store.state.toast)
        XCTAssertNil(story.diary.deletions.undoableID)
        await story.failure(id: second, intent: DiaryDeleteTestFixture.intent(1))
        await story.success(id: first, intent: DiaryDeleteTestFixture.intent())
        let calls = await story.gate.calls
        XCTAssertEqual(Set(calls.map(\.context.ownerID)), [first, second])
        await story.finish()
        for holdForwarded in [false, true] {
            await assertAtomicDeleteOwnershipBeforeStartedDelivery(holdForwarded: holdForwarded)
        }
    }

    private func assertAtomicDeleteOwnershipBeforeStartedDelivery(holdForwarded: Bool) async {
        let gate = DiaryDeleteTestGate()
        let clock = TestClock()
        let first = DiaryDeleteTestFixture.intent()
        let second = DiaryDeleteTestFixture.intent(1)
        var state = WindowRoot.State(
            sessionGeneration: 7, today: DiaryDeleteTestFixture.today,
            sessionAccountID: DiaryDeleteTestFixture.account,
        )
        state.diaryTab.diary = DiaryDeleteTestFixture.diary
        let store = TestStore(initialState: state) {
            DiaryDeleteMailbox(base: WindowRoot()) { action in
                if case .diaryTab(.diary(.deletions(.delete(second)))) = action {
                    return true
                }
                if case .diaryTab(.diary(.deletions(.commit(UUID(1))))) = action {
                    return true
                }
                if holdForwarded {
                    if case .diaryTab(.diary(.delegate(.deletionStarted(id: UUID(0), _, _, _)))) = action {
                        return true
                    }
                } else if case .diaryTab(.diary(.deletions(.delegate(.started(id: UUID(0), _, _, _))))) = action {
                    return true
                }
                return false
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = gate.client
        }
        func assertOwnership(_ phases: [DiaryDeletions.State.Phase], calls: Int) async {
            let diary = store.state.diaryTab.diary
            XCTAssertEqual(diary.deletions.records.map(\.id), phases.count == 1 ? [UUID(0)] : [UUID(0), UUID(1)])
            XCTAssertEqual(diary.deletions.records.map(\.phase), phases)
            XCTAssertLessThanOrEqual(phases.filter { $0 == .undoable }.count, 1)
            DiaryDeleteTestFixture.assertDisplay(
                diary, hidden: phases.count == 1 ? [first.logID] : [first.logID, second.logID],
            )
            let actual = await gate.calls
            XCTAssertEqual(actual.count, calls)
            if calls > 0 {
                XCTAssertEqual(actual[0].context, .init(
                    accountID: DiaryDeleteTestFixture.account, generation: 7, ownerID: UUID(0),
                ))
                XCTAssertEqual(actual[0].logID, first.logID)
            }
            if calls > 1 {
                XCTAssertEqual(actual[1].context.ownerID, UUID(1))
                XCTAssertEqual(actual[1].logID, second.logID)
            }
        }
        await store.send(.feature(.diaryTab(.diary(.deleteRow(id: first.logID)))))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.delete(first))))) = action {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.deletions.records = [.init(id: UUID(0), intent: first, phase: .undoable)]
        }
        await assertOwnership([.undoable], calls: 0)
        if holdForwarded {
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.deletions(.delegate(.started))))) = action {
                    return true
                }
                return false
            }
            await assertOwnership([.undoable], calls: 0)
        }
        var held: WindowRoot.Action?
        await store.receive { action in
            guard case let .held(actual) = action else { return false }
            held = actual
            return true
        }
        await assertOwnership([.undoable], calls: 0)
        XCTAssertNil(store.state.toast)
        await store.send(.feature(.diaryTab(.diary(.deleteRow(id: second.logID)))))
        await assertOwnership([.undoable], calls: 0)
        var secondRequest: WindowRoot.Action?
        await store.receive { action in
            guard case let .held(actual) = action,
                  case .diaryTab(.diary(.deletions(.delete(second)))) = actual else { return false }
            secondRequest = actual
            return true
        }
        await store.send(.feature(secondRequest!)) {
            $0.diaryTab.diary.deletions.records[0].phase = .committing
            $0.diaryTab.diary.deletions.records.append(.init(id: UUID(1), intent: second, phase: .undoable))
        }
        await gate.waitForCalls(1)
        await assertOwnership([.committing, .undoable], calls: 1)
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.delegate(.started))))) = action {
                return true
            }
            return false
        }
        await assertOwnership([.committing, .undoable], calls: 1)
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.delegate(.deletionStarted)))) = action {
                return true
            }
            return false
        }
        await assertOwnership([.committing, .undoable], calls: 1)
        await store.receive { action in
            if case .feature(.diaryTab(.delegate(.logDeletePending))) = action {
                return true
            }
            return false
        } assert: {
            $0.toast = LogToast(
                id: UUID(2), ownerID: UUID(1), logID: second.logID, date: second.date,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: second.foodName, phase: .shown, kind: .deleted(UUID(1)),
            )
        }
        await assertOwnership([.committing, .undoable], calls: 1)
        await store.send(.feature(.sceneDidEnterBackground)) { $0.toast = nil }
        await assertOwnership([.committing, .undoable], calls: 1)
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.commitUndoable)))) = action {
                return true
            }
            return false
        }
        await assertOwnership([.committing, .undoable], calls: 1)
        var backgroundCommit: WindowRoot.Action?
        await store.receive { action in
            guard case let .held(actual) = action,
                  case .diaryTab(.diary(.deletions(.commit(UUID(1))))) = actual else { return false }
            backgroundCommit = actual
            return true
        }
        await store.send(.feature(backgroundCommit!)) { $0.diaryTab.diary.deletions.records[1].phase = .committing }
        await gate.waitForCalls(2)
        await assertOwnership([.committing, .committing], calls: 2)
        await store.send(.feature(.diaryTab(.diary(.deletions(.restore(UUID(0)))))))
        await assertOwnership([.committing, .committing], calls: 2)
        XCTAssertNil(store.state.toast)
        await store.send(.feature(held!))
        await assertOwnership([.committing, .committing], calls: 2)
        if !holdForwarded {
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.delegate(.deletionStarted)))) = action {
                    return true
                }
                return false
            }
            await assertOwnership([.committing, .committing], calls: 2)
        }
        await store.receive { action in
            if case .feature(.diaryTab(.delegate(.logDeletePending))) = action {
                return true
            }
            return false
        } assert: {
            $0.toast = LogToast(
                id: UUID(3), ownerID: UUID(0), logID: first.logID, date: first.date,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: first.foodName, phase: .shown, kind: .deleted(UUID(0)),
            )
        }
        await assertOwnership([.committing, .committing], calls: 2)
        await store.send(.feature(.undoTapped)) { $0.toast = nil; $0.pendingRestoreDeletionID = UUID(0) }
        await assertOwnership([.committing, .committing], calls: 2)
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.restore(UUID(0)))))) = action {
                return true
            }
            return false
        }
        await assertOwnership([.committing, .committing], calls: 2)
        XCTAssertNil(store.state.toast, "Stale Undo must not acknowledge restoration of committing A.")
        await store.send(.feature(.dismissTapped)) { $0.pendingRestoreDeletionID = nil }
        await store.send(.feature(.diaryTab(.diary(.stopRowWork)))) { $0.diaryTab.diary.rowWorkStopped = true }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.expire)))) = action {
                return true
            }
            return false
        } assert: { $0.diaryTab.diary.deletions.isStopped = true; $0.diaryTab.diary.deletions.records = [] }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = action {
                return true
            }
            return false
        } assert: { $0.diaryTab.diary.rowActions.isStopped = true; $0.diaryTab.diary.rowActions.inFlight = [:] }
        await gate.waitForCancellations(2)
        await store.finish()
    }

    func testSecondDeleteCommitsFirstAndUndoRestoresOnlySecond() async {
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

    func testMultipleDeleteCommitsSettleOutOfOrderWithoutResurrection() async throws {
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
                                ) else { return XCTFail("The successful DELETE must own a real held mutation GET.") }
                                tokens.append(token)
                            } else {
                                await story.failure(id: id, intent: DiaryDeleteTestFixture.intent(index))
                            }
                            XCTAssertEqual(story.diary.diary.completedFetchCount, 0)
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

    func testCommittingDeleteStaysHiddenAcrossRefreshAndLeaveReturnToDate() async {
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
                    DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: [DiaryDeleteTestFixture.intent().logID])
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

    func testDeleteFailureRetryFromAnotherDatePreservesIntentAndNotice() async {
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

    func testDeleteUndoRemainsEnabledWhileLogUndoIsInFlight() async throws {
        for success in [false, true] {
            let story = DiaryDeleteWindowStory()
            let log = await story.logged()
            let attemptID = await story.networkUndo()
            await story.gate.waitForCalls(1)
            let id = await story.start(1)
            XCTAssertFalse(try XCTUnwrap(story.store.state.toast?.usesNetworkUndo))
            XCTAssertNotNil(story.store.state.pendingUndo)
            await story.undo(id: id, intent: DiaryDeleteTestFixture.intent(1))
            await story.networkResult(id: attemptID, log: log, success: success)
            XCTAssertEqual(story.store.state.toast?.kind, .restored)
            await story.clock.advance(by: .seconds(7))
            let toastID = try XCTUnwrap(story.store.state.toast?.id)
            await story.store.receive { action in
                if case .timerFired(id: toastID) = action {
                    return true
                }
                return false
            } assert: { $0.toast = nil }
            let calls = await story.gate.calls
            XCTAssertEqual(calls.count, 1)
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

    func testTabDateAndPresentationChangesRetainUndoableDelete() async throws {
        let story = DiaryDeleteWindowStory()
        let id = await story.start()
        await story.clock.advance(by: .seconds(1))
        let other = DiaryDeleteTestFixture.intent(1)
        await story.store.send(.diaryTab(.diary(.diary(.openLogEditor(other.logID)))))
        await story.receiveDay(.diary(.delegate(.openLogEditor(id: other.logID, date: other.date, generation: 7))))
        let editorID: StackElementID = 0
        await story.receiveDay(.delegate(.openLogEditor(id: other.logID, date: other.date, generation: 7))) {
            $0.diaryTab.path[id: editorID] = .logEditor(FoodLogEntry.State(
                log: other.log, date: other.date, accountID: DiaryDeleteTestFixture.account,
                sessionGeneration: 7, presentationID: UUID(2),
            ))
        }
        await story.store.send(.diaryTab(.path(.element(id: editorID, action: .logEditor(.backTapped)))))
        await story.store.receive { action in
            if case .diaryTab(.path(.element(id: editorID, action: .logEditor(.delegate(.dismiss))))) = action {
                return true
            }
            return false
        } assert: { $0.diaryTab.path = StackState() }
        await story.store.send(.diaryTab(.openMeals(date: other.date, mealSlot: .lunch))) {
            $0.diaryTab.sheet = .meals(MealFlow.State(context: MealsCaptureContext(
                id: UUID(3), date: other.date, mealSlot: .lunch, accountID: DiaryDeleteTestFixture.account,
                generation: 7, origin: .sheet,
            )))
        }
        XCTAssertEqual(story.diary.deletions.undoableID, id)
        await story.store.send(.diaryTab(.sheet(.dismiss))) { $0.diaryTab.sheet = nil }
        await story.store.send(.selectTab(.library)) { $0.selectedTab = .library }
        await story.select(DiaryDeleteTestFixture.today)
        await story.store.send(.diaryTab(.openNutrition)) {
            let pathID: StackElementID = 1
            $0.diaryTab.path[id: pathID] = .nutrition(NutritionDetails.State(
                date: DiaryDeleteTestFixture.today, today: DiaryDeleteTestFixture.today, sessionGeneration: 7,
            ))
        }
        XCTAssertEqual(story.diary.deletions.undoableID, id)
        let calls = await story.gate.calls
        XCTAssertTrue(calls.isEmpty)
        let toastID = try XCTUnwrap(story.store.state.toast?.id)
        await story.clock.advance(by: .seconds(5))
        await story.store.receive { action in
            if case .timerFired(id: toastID) = action {
                return true
            }
            return false
        } assert: { $0.toast = nil }
        await story.receiveDay(.deletions(.commit(id))) { $0.diaryTab.diary.deletions.records[0].phase = .committing }
        await story.gate.waitForCalls(1)
        await story.success(id: id, intent: DiaryDeleteTestFixture.intent())
        await story.finish()
    }

    func testSignOutStopsRowWorkWithoutCommittingUndoableDelete() async {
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

    func testCopiedProductAndMealUndoKeepKindAndDeleteCreatedIDOnce() async throws {
        for meal in [false, true] {
            let gate = DiaryDeleteTestGate()
            let reads = DiaryDeleteReadGate()
            let clock = TestClock()
            var state = WindowRoot.State(
                sessionGeneration: 7,
                today: DiaryDeleteTestFixture.today,
                sessionAccountID: DiaryDeleteTestFixture.account,
            )
            state.diaryTab.diary = DiaryDeleteTestFixture.diary
            let store = TestStore(initialState: state) { WindowRoot() } withDependencies: {
                $0.uuid = .incrementing
                $0.continuousClock = clock
                $0.logUndoClient = gate.client
                $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in await reads.fetch(date) })
            }
            let item: FoodLogItem = meal
                ? .meal(MealLogItemSnapshot(id: "qa-meal-1", name: "Native QA Meal"))
                : .product(ProductLogItemSnapshot(id: "qa-apple", name: "Native QA Apple"))
            let log = FoodLog(
                id: meal ? "created-meal" : "created-product",
                logDate: DiaryDeleteTestFixture.today,
                mealSlot: .breakfast,
                item: item,
                quantity: NutritionQuantity(amount: "100", unit: "g"),
                nutrients: [
                    NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "100", unit: "kcal"),
                ],
            )
            await store.send(.diaryTab(.delegate(.logCopied(log)))) {
                $0.pendingRestoreDeletionID = nil
                $0.toast = LogToast(
                    id: UUID(0), ownerID: UUID(1), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .shown, kind: .copied,
                )
            }
            XCTAssertEqual(store.state.toast?.message, "Copied to Today")
            XCTAssertEqual(store.state.toast?.actionTitle, "Undo")
            XCTAssertTrue(try XCTUnwrap(store.state.toast?.usesNetworkUndo))
            XCTAssertEqual(store.state.toast?.kind, .copied)

            await store.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: UUID(2),
                    context: LogUndoClient.RequestContext(
                        accountID: DiaryDeleteTestFixture.account, generation: 7, ownerID: UUID(1),
                    ),
                    logID: log.id,
                    date: log.logDate,
                )
                $0.toast = LogToast(
                    id: UUID(2), ownerID: UUID(1), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .undoing, kind: .copied,
                )
            }
            await gate.waitForCalls(1)
            await store.send(.undoTapped)
            let calls = await gate.calls
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls[0].logID, log.id)
            XCTAssertEqual(calls[0].date, log.logDate)

            await gate.resolve(UUID(1), .failure(.requestFailed))
            await store.receive {
                if case .undoCompleted(UUID(2), 7, .failure(.requestFailed)) = $0 {
                    return true
                }
                return false
            } assert: {
                $0.pendingUndo = nil
                $0.toast = LogToast(
                    id: UUID(3), ownerID: UUID(1), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .undoFailed, kind: .copied,
                )
            }
            XCTAssertEqual(store.state.toast?.kind, .copied)
            XCTAssertEqual(store.state.toast?.phase, .undoFailed)
            XCTAssertEqual(store.state.toast?.actionTitle, "Retry")

            await store.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: UUID(4),
                    context: LogUndoClient.RequestContext(
                        accountID: DiaryDeleteTestFixture.account, generation: 7, ownerID: UUID(1),
                    ),
                    logID: log.id,
                    date: log.logDate,
                )
                $0.toast = LogToast(
                    id: UUID(4), ownerID: UUID(1), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .undoing, kind: .copied,
                )
            }
            await gate.waitForCalls(2)
            let success: LogUndoClient.Success = meal ? .alreadyMissing : .deleted
            await gate.resolve(UUID(1), .success(success))
            await store.receive {
                if case let .undoCompleted(UUID(4), 7, result) = $0 {
                    return result == .success(success)
                }
                return false
            } assert: {
                $0.pendingUndo = nil
                $0.toast = LogToast(
                    id: UUID(5), ownerID: UUID(1), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .undone, kind: .copied,
                )
            }
            await store.receive {
                if case .diaryTab(.applyAuthoritativeMutation) = $0 {
                    return true
                }
                return false
            }
            await store.receive {
                if case .diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7)))) = $0 {
                    return true
                }
                return false
            }
            await store.receive {
                if case .diaryTab(.diary(.diary(.invalidateCachedDay(
                    generation: 7, date: DiaryDeleteTestFixture.today,
                )))) = $0 {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(
                    DiaryDeleteTestFixture.today,
                )
            }
            await store.receive {
                if case .diaryTab(.diary(.diary(.applyDeletedLog(
                    generation: 7, id: log.id, onDate: DiaryDeleteTestFixture.today,
                )))) = $0 {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.diary.deletedIDs[DiaryDeleteTestFixture.today] = [log.id]
            }
            XCTAssertEqual(store.state.toast?.message, "Removed")
            XCTAssertNil(store.state.toast?.actionTitle)
            XCTAssertEqual(store.state.toast?.kind, .copied)
            XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs[
                DiaryDeleteTestFixture.today,
            ]?.contains(log.id) == true)
            XCTAssertFalse(store.state.diaryTab.diary.diary.deletedIDs[
                DiaryDeleteTestFixture.history,
            ]?.contains(log.id) == true)
            XCTAssertEqual(store.state.diaryTab.diary.displayedDay?.logs.count, 8)
            let readCalls = await reads.dates
            XCTAssertTrue(readCalls.isEmpty, "A Today copy undo must not read the visible historical day.")
            await store.send(.dismissTapped) { $0.toast = nil }
            await store.finish()

            let freshGate = DiaryDeleteTestGate()
            var freshState = WindowRoot.State(
                sessionGeneration: 7,
                today: DiaryDeleteTestFixture.today,
                sessionAccountID: DiaryDeleteTestFixture.account,
            )
            freshState.diaryTab.diary = DiaryDeleteTestFixture.diary
            let fresh = TestStore(initialState: freshState) { WindowRoot() } withDependencies: {
                $0.uuid = .incrementing
                $0.continuousClock = clock
                $0.logUndoClient = freshGate.client
            }
            await fresh.send(.diaryTab(.delegate(.logCopied(log)))) {
                $0.toast = LogToast(
                    id: UUID(0), ownerID: UUID(1), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .shown, kind: .copied,
                )
            }
            await clock.advance(by: .seconds(6))
            await fresh.receive {
                if case .timerFired(id: UUID(0)) = $0 {
                    return true
                }
                return false
            } assert: { $0.toast = nil }
            await fresh.send(.dismissTapped)
            let freshCalls = await freshGate.calls
            XCTAssertTrue(freshCalls.isEmpty, "A copied toast timeout must not delete the created log.")
            await fresh.finish()
            await fresh.send(.diaryTab(.delegate(.logCopied(log)))) {
                $0.toast = LogToast(
                    id: UUID(2), ownerID: UUID(3), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .shown, kind: .copied,
                )
            }
            await fresh.send(.undoTapped) {
                $0.pendingUndo = WindowUndoAttempt(
                    id: UUID(4),
                    context: .init(accountID: DiaryDeleteTestFixture.account, generation: 7, ownerID: UUID(3)),
                    logID: log.id, date: log.logDate,
                )
                $0.toast = LogToast(
                    id: UUID(4), ownerID: UUID(3), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .undoing, kind: .copied,
                )
            }
            await freshGate.waitForCalls(1)
            await freshGate.resolve(UUID(3), .failure(.requestFailed))
            await fresh.receive {
                if case .undoCompleted(UUID(4), 7, .failure(.requestFailed)) = $0 {
                    true
                } else {
                    false
                }
            } assert: {
                $0.pendingUndo = nil
                $0.toast = LogToast(
                    id: UUID(5), ownerID: UUID(3), logID: log.id, date: log.logDate,
                    generation: 7, accountID: DiaryDeleteTestFixture.account,
                    foodName: log.itemName, phase: .undoFailed, kind: .copied,
                )
            }
            await clock.advance(by: .seconds(30))
            await fresh.receive {
                if case .timerFired(id: UUID(5)) = $0 {
                    true
                } else {
                    false
                }
            } assert: { $0.toast = nil }
            let afterThirtySeconds = await freshGate.calls.count
            XCTAssertEqual(afterThirtySeconds, 1, "Undo failure must not auto-retry, even after its toast expires.")
            await fresh.finish()
        }
    }

    func testMovedAndCopiedToastsCommitReplacedUndoableDelete() async throws {
        let movedLog = DiaryRowActionFixture.returned(1, slot: .dinner)
        let movedStory = DiaryRowActionWindowStory()
        let movedDelete = await movedStory.delete(0)
        await movedStory.store.send(.diaryTab(.delegate(.logMoved(movedLog, toSlot: .dinner)))) {
            $0.toast = LogToast(
                id: UUID(2), ownerID: UUID(3), logID: movedLog.id, date: movedLog.logDate,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: movedLog.itemName, phase: .shown, kind: .moved(.dinner),
            )
        }
        await movedStory.receiveDay(.deletions(.commit(movedDelete.id))) {
            if let index = $0.diaryTab.diary.deletions.records.firstIndex(where: {
                $0.id == movedDelete.id
            }) {
                $0.diaryTab.diary.deletions.records[index].phase = .committing
            }
        }
        XCTAssertEqual(movedStory.store.state.toast?.kind, .moved(.dinner))
        XCTAssertNil(movedStory.store.state.toast?.actionTitle)
        XCTAssertFalse(try XCTUnwrap(movedStory.store.state.toast?.usesNetworkUndo))
        await movedStory.clock.advance(by: .seconds(6))
        await movedStory.store.receive {
            if case .timerFired(id: UUID(2)) = $0 {
                return true
            }
            return false
        } assert: { $0.toast = nil }
        await movedStory.deleteGate.waitForCalls(1)
        await movedStory.completeDeletion(movedDelete.id, intent: movedDelete.intent)
        XCTAssertNil(movedStory.store.state.toast, "A held delete settlement must not show a toast.")
        XCTAssertEqual(movedStory.diary.diary.visibleDay?.logs.count, 7)
        let movedCalls = await movedStory.deleteGate.calls.count
        XCTAssertEqual(movedCalls, 1)
        await movedStory.finish()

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
        await copyStory.store.receive {
            if case .diaryTab(.applyAuthoritativeMutation) = $0 {
                return true
            }
            return false
        }
        await copyStory.store.receive {
            if case .diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7)))) = $0 {
                return true
            }
            return false
        }
        await copyStory.store.receive {
            if case .diaryTab(.diary(.diary(.invalidateCachedDay(
                generation: 7, date: DiaryDeleteTestFixture.today,
            )))) = $0 {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(
                DiaryDeleteTestFixture.today,
            )
        }
        await copyStory.store.receive {
            if case .diaryTab(.diary(.diary(.applyDeletedLog(
                generation: 7, id: created.id, onDate: DiaryDeleteTestFixture.today,
            )))) = $0 {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.diary.deletedIDs[DiaryDeleteTestFixture.today] = [created.id]
        }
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

    func testPopulatedCachedTodayHistoricalCopyReturnAndUndoUseFourReads() async {
        let today = DiaryDeleteTestFixture.today
        let todayLog = DiaryLog(
            id: "today-log-q", mealSlot: .breakfast, title: "Today Q",
            calories: 100, proteinG: 1, carbsG: 20, fatG: 0.5,
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            itemReference: ItemReference(itemType: .product, id: "today-q"),
        )
        let todaySnapshot = DiaryDaySnapshot(
            date: today, logs: [todayLog], goal: DiaryDeleteTestFixture.day.goal,
            prefs: DiaryDeleteTestFixture.day.prefs,
        )
        var entries = DiaryEntries.State(date: today, today: today, sessionGeneration: 7)
        entries.phase = .loaded(day: DiaryDaySnapshot(date: today), activity: .settled)
        let story = DiaryRowActionWindowStory(
            today: today,
            diary: DiaryDay.State(
                diary: entries,
                latest: DiaryLatest.State(destinationDate: today, today: today, sessionGeneration: 7),
            ),
        )
        await story.refresh()
        await story.finishRead(day: todaySnapshot)
        await story.select(DiaryDeleteTestFixture.history)
        let copy = await story.copy()
        let created = FoodLog(
            id: "created-hist-copy",
            logDate: today,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-0", name: "Historical Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "100", unit: "kcal"),
            ],
        )
        await story.finishCopy(copy, created: created)
        let afterCopyReads = await story.reads.dates
        XCTAssertEqual(afterCopyReads, [today, DiaryDeleteTestFixture.history])

        await story.select(today, settle: false)
        let copiedToday = DiaryDaySnapshot(
            date: today,
            logs: [todayLog, CalCoStoreMapping.diaryLog(from: created)],
            goal: DiaryDeleteTestFixture.day.goal,
            prefs: DiaryDeleteTestFixture.day.prefs,
        )
        await story.finishRead(day: copiedToday)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.map(\.id), ["today-log-q", created.id])
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 200)
        let beforeUndoReads = await story.reads.dates
        XCTAssertEqual(beforeUndoReads, [today, DiaryDeleteTestFixture.history, today])

        await story.store.send(.undoTapped) {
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
        await story.deleteGate.waitForCalls(1)
        let undoCall = await story.deleteGate.calls.first
        XCTAssertEqual(undoCall?.logID, created.id)
        XCTAssertEqual(undoCall?.date, today)
        await story.deleteGate.resolve(UUID(3), .success(.deleted))
        await story.store.receive {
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
        await story.receiveMutation(DiaryMutationDelivery(
            generation: 7,
            editor: .deleted(id: created.id, date: today, notice: nil),
        ))
        await story.receiveDay(.latest(.invalidateCachedSuggestions(generation: 7)))
        await story.receiveDay(.diary(.invalidateCachedDay(generation: 7, date: today))) {
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(today)
        }
        await story.receiveDay(.diary(.applyDeletedLog(
            generation: 7, id: created.id, onDate: today,
        ))) {
            $0.diaryTab.diary.diary.deletedIDs[today] = [created.id]
            if case let .loaded(day, activity) = $0.diaryTab.diary.diary.phase, day.date == today {
                $0.diaryTab.diary.diary.phase = .loaded(day: DiaryDaySnapshot(
                    date: day.date,
                    logs: day.logs.filter { $0.id != created.id },
                    goal: day.goal,
                    prefs: day.prefs,
                ), activity: activity)
            }
        }
        await story.receiveDay(.diary(.refresh)) {
            DiaryDeleteWindowStory.beginRead(&$0.diaryTab.diary.diary)
        }
        story.countStartedRead()
        await story.reads.waitForCalls(4)
        let finalDay = DiaryDaySnapshot(
            date: today, logs: [todayLog], goal: DiaryDeleteTestFixture.day.goal,
            prefs: DiaryDeleteTestFixture.day.prefs,
        )
        await story.finishRead(day: finalDay)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.map(\.id), ["today-log-q"])
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 100)
        let dates = await story.reads.dates
        XCTAssertEqual(dates, [today, DiaryDeleteTestFixture.history, today, today])
        XCTAssertEqual(story.diary.diary.completedFetchCount, 4)
        XCTAssertEqual(
            story.diary.diary.cache.entry(for: DiaryDeleteTestFixture.history),
            .settled(.success(DiaryDeleteTestFixture.day)),
        )
        XCTAssertEqual(story.store.state.toast?.kind, .copied)
        XCTAssertEqual(story.store.state.toast?.message, "Removed")
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testSignOutStopsHeldMoveAndCopyWithoutExpiryFeedback() async {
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
        await story.store.send(.diaryTab(.diary(.rowActions(.completed(
            intentID: move.id, logID: move.logID, .success(DiaryRowActionFixture.returned()),
        )))))
        await story.store.send(.diaryTab(.diary(.rowActions(.delegate(
            .moved(DiaryRowActionFixture.returned(), move),
        )))))
        await story.store.send(.diaryTab(.diary(.rowActions(.delegate(
            .copied(DiaryRowActionFixture.created(), copy),
        )))))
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

        let endStory = DiaryRowActionWindowStory()
        let endMove = await endStory.move(0, to: .dinner)
        await endStory.copy(2)
        await endStory.store.send(.diaryTab(.delegate(.sessionExpired(
            selectedDate: DiaryDeleteTestFixture.history,
        )))) {
            $0.isEndingSession = true
            $0.toast = nil
            $0.pendingUndo = nil
            $0.pendingRestoreDeletionID = nil
        }
        await endStory.receiveDay(.stopRowWork) {
            $0.diaryTab.diary.rowWorkStopped = true
            $0.diaryTab.diary.rowFailure = nil
        }
        await endStory.store.receive(\.delegate, .sessionExpired(
            selectedDate: DiaryDeleteTestFixture.history,
            generation: 7,
            reason: .expired,
        ))
        await endStory.receiveDay(.deletions(.expire)) {
            $0.diaryTab.diary.deletions.isStopped = true
            $0.diaryTab.diary.deletions.records = []
        }
        await endStory.receiveDay(.rowActions(.expire)) {
            $0.diaryTab.diary.rowActions.isStopped = true
            $0.diaryTab.diary.rowActions.inFlight = [:]
        }
        await endStory.gate.waitForCancellations(2)
        await endStory.store.send(.diaryTab(.delegate(.logMoved(
            DiaryRowActionFixture.returned(1, slot: .dinner), toSlot: .dinner,
        ))))
        XCTAssertNil(endStory.store.state.toast)
        XCTAssertTrue(endStory.diary.rowActions.isStopped)
        let endCalls = await endStory.gate.calls.count
        XCTAssertEqual(endCalls, 2)
        await endStory.finish()
    }

    func testActuallyEmittedRowDelegatesAreHarmlessAcrossEveryCleanupBoundary() async throws {
        for operation in 0 ..< 4 {
            for boundary in 0 ..< (operation >= 2 ? 1 : 3) {
                for unauthorized in [false, true] {
                    let gate = DiaryRowActionTestGate()
                    let clock = TestClock()
                    var initial = WindowRoot.State(
                        sessionGeneration: 7, today: DiaryDeleteTestFixture.today,
                        sessionAccountID: DiaryDeleteTestFixture.account,
                    )
                    initial.diaryTab.diary = DiaryDeleteTestFixture.diary
                    let store = TestStore(initialState: initial) {
                        DiaryDeleteMailbox(base: WindowRoot()) {
                            switch $0 {
                            case .diaryTab(.diary(.rowActions(.delegate))),
                                 .diaryTab(.diary(.delegate)),
                                 .diaryTab(.delegate),
                                 .diaryTab(.applyAuthoritativeMutation),
                                 .diaryTab(.diary(.highlightLog)):
                                true
                            default: false
                            }
                        }
                    } withDependencies: {
                        $0.uuid = .incrementing
                        $0.continuousClock = clock
                        $0.diaryRowActionsClient = gate.client
                        $0.sessionClient.signOut = { .completed }
                    }
                    let source = DiaryDeleteTestFixture.day.logs[0]
                    let move = DiaryMoveIntent(
                        id: UUID(0), logID: source.id, date: DiaryDeleteTestFixture.history,
                        foodName: source.title, toSlot: .lunch,
                    )
                    let copy = try DiaryCopyIntent(
                        id: UUID(0), sourceLogID: source.id, sourceDate: DiaryDeleteTestFixture.history,
                        foodName: source.title, destinationDate: DiaryDeleteTestFixture.today,
                        timeZone: TimeZone.current.identifier, mealSlot: source.mealSlot,
                        item: XCTUnwrap(source.itemReference), quantity: XCTUnwrap(source.quantity),
                        notes: source.notes,
                        idempotencyKey: UUID(1).uuidString.lowercased(),
                    )
                    let isCopy = operation % 2 == 1
                    let intent: DiaryRowActionIntent = isCopy ? .copy(copy) : .move(move)
                    await store.send(.feature(.diaryTab(.diary(
                        isCopy ? .copyRow(id: source.id) : .moveRow(id: source.id, toSlot: .lunch),
                    ))))
                    await store.receive {
                        switch $0 {
                        case .feature(.diaryTab(.diary(.rowActions(.move)))),
                             .feature(.diaryTab(.diary(.rowActions(.copy)))): true
                        default: false
                        }
                    } assert: {
                        $0.diaryTab.diary.rowActions.inFlight[source.id] = .init(intent: intent, awaitingApply: false)
                    }
                    await gate.waitForCalls(1)
                    let result: Result<FoodLog, DiaryRowActionsClient.Failure> = operation >= 2
                        ? .failure(.requestFailed)
                        : .success(operation == 1 ? DiaryRowActionFixture.created() : DiaryRowActionFixture.returned())
                    await gate.resolve(intent.id, result)
                    await store.receive {
                        if case .feature(.diaryTab(.diary(.rowActions(.completed)))) = $0 {
                            true
                        } else {
                            false
                        }
                    } assert: {
                        if operation == 0 {
                            $0.diaryTab.diary.rowActions.inFlight[source.id]?.awaitingApply = true
                        } else {
                            $0.diaryTab.diary.rowActions.inFlight[source.id] = nil
                        }
                    }
                    var captured: WindowRoot.Action?
                    await store.receive {
                        guard case let .held(action) = $0,
                              case .diaryTab(.diary(.rowActions(.delegate))) = action else { return false }
                        captured = action
                        return true
                    }
                    if boundary >= 1 {
                        try await store.send(.feature(XCTUnwrap(captured)))
                        await store.receive {
                            guard case let .held(action) = $0,
                                  case .diaryTab(.diary(.delegate)) = action else { return false }
                            captured = action
                            return true
                        }
                    }
                    if boundary == 2 {
                        try await store.send(.feature(XCTUnwrap(captured)))
                        await store.receive {
                            if case .held(.diaryTab(.applyAuthoritativeMutation)) = $0 {
                                true
                            } else {
                                false
                            }
                        }
                        if operation == 0 {
                            await store.receive {
                                if case .held(.diaryTab(.diary(.highlightLog))) = $0 {
                                    true
                                } else {
                                    false
                                }
                            }
                        }
                        await store.receive {
                            guard case let .held(action) = $0,
                                  case .diaryTab(.delegate) = action else { return false }
                            captured = action
                            return true
                        }
                    }
                    if unauthorized {
                        let expiryRow = DiaryDeleteTestFixture.day.logs[2]
                        let expiryIntent = DiaryMoveIntent(
                            id: isCopy ? UUID(2) : UUID(1), logID: expiryRow.id,
                            date: DiaryDeleteTestFixture.history, foodName: expiryRow.title, toSlot: .dinner,
                        )
                        await store.send(.feature(.diaryTab(.diary(.moveRow(id: expiryRow.id, toSlot: .dinner)))))
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.rowActions(.move)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: {
                            $0.diaryTab.diary.rowActions.inFlight[expiryRow.id] = .init(
                                intent: .move(expiryIntent), awaitingApply: false,
                            )
                        }
                        await gate.waitForCalls(2)
                        await gate.resolve(expiryIntent.id, .failure(.sessionExpired))
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.rowActions(.completed)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: { $0.diaryTab.diary.rowActions.inFlight[expiryRow.id] = nil }
                        var expiry: WindowRoot.Action?
                        await store.receive {
                            guard case let .held(action) = $0,
                                  case .diaryTab(.diary(.rowActions(.delegate(.sessionExpired)))) = action
                            else { return false }
                            expiry = action
                            return true
                        }
                        try await store.send(.feature(XCTUnwrap(expiry))) {
                            $0.diaryTab.diary.sessionExpiryForwarded = 7
                        }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.diary(.expireSession)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: {
                            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.reset()
                            $0.diaryTab.diary.diary.phase = .sessionExpired(requestDate: DiaryDeleteTestFixture.history)
                        }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.latest(.expireSession)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: {
                            $0.diaryTab.diary.latest.cache = $0.diaryTab.diary.latest.cache.reset()
                            $0.diaryTab.diary.latest
                                .phase = .sessionExpired(destinationDate: DiaryDeleteTestFixture.history)
                        }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.deletions(.expire)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: { $0.diaryTab.diary.deletions.isStopped = true }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: {
                            $0.diaryTab.diary.rowActions.isStopped = true
                            $0.diaryTab.diary.rowActions.inFlight = [:]
                        }
                        await store.receive {
                            guard case let .held(action) = $0,
                                  case .diaryTab(.diary(.delegate(.sessionExpired))) = action else { return false }
                            expiry = action
                            return true
                        }
                        try await store.send(.feature(XCTUnwrap(expiry)))
                        await store.receive {
                            guard case let .held(action) = $0,
                                  case .diaryTab(.delegate(.sessionExpired)) = action else { return false }
                            expiry = action
                            return true
                        }
                        try await store.send(.feature(XCTUnwrap(expiry))) { $0.isEndingSession = true }
                    } else {
                        await store.send(.feature(.signOut)) {
                            $0.isEndingSession = true
                        }
                    }
                    await store.receive {
                        if case .feature(.diaryTab(.diary(.stopRowWork))) = $0 {
                            true
                        } else {
                            false
                        }
                    } assert: { $0.diaryTab.diary.rowWorkStopped = true }
                    if unauthorized {
                        await store.receive {
                            if case .feature(.delegate(.sessionExpired)) = $0 {
                                true
                            } else {
                                false
                            }
                        }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.deletions(.expire)))) = $0 {
                                true
                            } else {
                                false
                            }
                        }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = $0 {
                                true
                            } else {
                                false
                            }
                        }
                    } else {
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.deletions(.expire)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: { $0.diaryTab.diary.deletions.isStopped = true }
                        await store.receive {
                            if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = $0 {
                                true
                            } else {
                                false
                            }
                        } assert: {
                            $0.diaryTab.diary.rowActions.isStopped = true
                            $0.diaryTab.diary.rowActions.inFlight = [:]
                        }
                    }
                    try await store.send(.feature(XCTUnwrap(captured)))
                    XCTAssertNil(store.state.toast)
                    XCTAssertNil(store.state.diaryTab.diary.rowFailure)
                    XCTAssertTrue(store.state.diaryTab.path.isEmpty)
                    XCTAssertTrue(store.state.diaryTab.diary.diary.savedLogOverrides.isEmpty)
                    let calls = await gate.calls.count
                    XCTAssertEqual(calls, unauthorized ? 2 : 1)
                    await store.finish()
                }
            }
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
