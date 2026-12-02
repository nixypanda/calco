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
        await store.send(.diaryTab(.delegate(.openSettings))) {
            $0.selectedTab = .account
            $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(sessionGeneration: 7)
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
        await store.send(.diaryTab(.delegate(.openSettings))) {
            $0.selectedTab = .account
            $0.diaryTab.path[id: id, case: \.addFood]?.barcode = .init(barcodeInput: code, sessionGeneration: 7)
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
                settingsID: UUID(0),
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
        await store.receive(\.delegate, .sessionExpired(
            selectedDate: today,
            generation: 7,
            reason: .expired,
        ))
        XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs.isEmpty)
        await store.finish()
    }

    func testSessionExpiryFromEveryTabBubblesOnce() async {
        let store = makeStore()
        await store.send(.diaryTab(.delegate(.sessionExpired(selectedDate: today)))) {
            $0.isEndingSession = true
        }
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
