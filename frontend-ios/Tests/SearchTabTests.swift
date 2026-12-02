@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class SearchTabTests: XCTestCase {
    private struct RecentRequest: Equatable, Sendable {
        let from: LocalDiaryDate
        let endDate: LocalDiaryDate
        let mealSlot: MealSlot?
    }

    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    private func makeStore(
        search: FoodSearch.State? = nil,
    ) -> TestStore<SearchTab.State, SearchTab.Action> {
        TestStore(
            initialState: SearchTab.State(
                sessionGeneration: 7,
                accountID: "acct-1",
                today: today,
                search: search ?? FoodSearch.State(date: date, mealSlot: .dinner, generation: 7),
            ),
        ) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }
    }

    private func foodLog() -> FoodLog {
        FoodLog(
            id: "log-1",
            logDate: date,
            mealSlot: .dinner,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "150", unit: "g"),
            nutrients: [NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "300", unit: "kcal")],
            notes: "with milk",
        )
    }

    private func recentProduct(topQuantities: [QuantityLogUsage]) -> RecentLogItem {
        RecentLogItem(
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats", brand: "CalCo")),
            lastUsedDate: date.addingDays(-1),
            mealSlot: .breakfast,
            quantity: NutritionQuantity(amount: "75", unit: "g"),
            topQuantities: topQuantities,
        )
    }

    func testFoodLogSuccessClosesSheetAndKeepsSearchState() async {
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        let result = FoodSearchResult(id: "food-1", name: "Oats")
        search.catalog.phase = .loaded(
            requestID: UUID(4),
            query: "oats",
            scope: .custom,
            results: [result],
        )
        let store = makeStore(search: search)
        await store.send(.search(.delegate(.selectedFood(
            id: "food-1",
            date: date,
            mealSlot: .dinner,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        )))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(0),
            ))
        }
        let log = foodLog()
        let submission = FoodLogSubmissionSuccess(
            log: log,
            submissionID: "submission-1",
            accountID: "acct-1",
            foodID: "food-1",
            foodName: "Oats",
            date: date,
            mealSlot: .dinner,
            logID: "log-1",
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: date,
            slot: .dinner,
            generation: 7,
            submission: submission,
        )))))) {
            $0.sheet = nil
            $0.pendingFoodLogFeedback = log
            $0.pendingFoodLogFeedbackOwnerID = UUID(0)
        }
        await store.receive { action in
            guard case let .delegate(.diaryMutated(delivery)) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: 7, logs: [log])
        }
        XCTAssertEqual(store.state.search.catalog.query, "oats")
        XCTAssertEqual(store.state.search.catalog.scope, .custom)
        XCTAssertEqual(store.state.search.catalog.results, [result])
        XCTAssertNil(store.state.sheet)
        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        await store.receive(\.delegate, .foodLogged(log, presentation: .search))
        await store.send(.sheetDidDismiss)
        await store.finish()
    }

    func testFoodLogSessionExpiryClosesSheetAndBubbles() async {
        let store = makeStore()
        await store.send(.search(.delegate(.selectedFood(
            id: "food-1",
            date: date,
            mealSlot: .dinner,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        )))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(0),
            ))
        }
        await store.send(.sheet(.presented(.foodLog(.delegate(.sessionExpired(generation: 7)))))) {
            $0.sheet = nil
        }
        await store.receive(\.delegate, .sessionExpired)
        XCTAssertNil(store.state.sheet)

        await store.send(.search(.delegate(.selectedFood(
            id: "food-current",
            date: date,
            mealSlot: .dinner,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        )))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-current",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(1),
            ))
        }
        let staleLog = FoodLog(
            id: "stale-search-log",
            logDate: date,
            mealSlot: .dinner,
            item: .product(ProductLogItemSnapshot(id: "food-old", name: "Old Apple")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let staleSubmission = FoodLogSubmissionSuccess(
            log: staleLog,
            submissionID: "old-search-submission",
            accountID: "acct-1",
            foodID: "food-old",
            foodName: "Old Apple",
            date: date,
            mealSlot: .dinner,
            logID: staleLog.id,
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: date,
            slot: .dinner,
            generation: 6,
            submission: staleSubmission,
        ))))))
        XCTAssertNil(store.state.pendingFoodLogFeedback)
        XCTAssertNil(store.state.pendingFoodLogFeedbackOwnerID)
        XCTAssertEqual(store.state.sheet, .foodLog(FoodLogCreate.State(
            foodID: "food-current",
            date: date,
            slot: .dinner,
            generation: 7,
            accountID: "acct-1",
            presentationID: UUID(1),
        )))
        await store.finish()
    }

    func testRecentTapPresentsFoodLogPrefilledWithLastUsedQuantityAndShortcuts() async {
        let quantity = NutritionQuantity(amount: "75", unit: "g")
        let hundredGrams = NutritionQuantity(amount: "100", unit: "g")
        let fiftyGrams = NutritionQuantity(amount: "50", unit: "g")
        let item = recentProduct(topQuantities: [
            QuantityLogUsage(quantity: hundredGrams, logCount: 8),
            QuantityLogUsage(quantity: fiftyGrams, logCount: 4),
        ])
        let recentRequests = LockIsolated<[RecentRequest]>([])
        let createCalls = LockIsolated(0)
        let historyClient = SearchHistoryClient(
            recentItems: { from, endDate, mealSlot in
                recentRequests.withValue {
                    $0.append(RecentRequest(from: from, endDate: endDate, mealSlot: mealSlot))
                }
                return [item]
            },
            categorySuggestions: { _, _ in [] },
        )
        let store = TestStore(
            initialState: SearchTab.State(
                sessionGeneration: 7,
                accountID: "acct-1",
                today: today,
                search: FoodSearch.State(date: date, mealSlot: .dinner, generation: 7),
            ),
        ) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.searchHistoryClient = historyClient
            $0.foodLogCreateClient = FoodLogCreate.Client(
                fetchFood: { _, _ in throw FoodDetailLoadFailure.stale },
                fetchUnits: { _ in throw FoodDetailLoadFailure.stale },
                lastUsed: { _, _, _, _ in nil },
                createLog: { _, _ in
                    createCalls.withValue { $0 += 1 }
                    throw FoodDetailServiceError.failed("Unexpected log submission.")
                },
            )
        }

        await store.send(.search(.appeared)) {
            $0.search.history.recents = .loading(
                requestID: UUID(0),
                contextDate: self.date,
                contextMealSlot: .dinner,
                priorItems: [],
            )
        }
        await store.receive { action in
            guard case let .search(.history(.recentsResponse(requestID, contextDate, mealSlot, .success(items)))) =
                action
            else {
                return false
            }
            return requestID == UUID(0)
                && contextDate == date
                && mealSlot == .dinner
                && items == [item]
        } assert: {
            $0.search.history.recents = .loaded(
                requestID: UUID(0),
                contextDate: self.date,
                contextMealSlot: .dinner,
                items: [item],
            )
        }
        XCTAssertEqual(recentRequests.value, [
            RecentRequest(from: date.addingDays(-30), endDate: date, mealSlot: .dinner),
        ])

        await store.send(.search(.selectRecent(item: item)))
        await store.receive { action in
            guard case let .search(.delegate(.selectedFood(
                id,
                capturedDate,
                mealSlot,
                generation,
                initialQuantity,
                shortcuts,
                lookupNote,
            ))) = action
            else {
                return false
            }
            return id == "food-1"
                && capturedDate == date
                && mealSlot == .dinner
                && generation == 7
                && initialQuantity == quantity
                && shortcuts == [hundredGrams, fiftyGrams]
                && lookupNote == nil
        } assert: {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(1),
                initialQuantity: quantity,
                shortcuts: [hundredGrams, fiftyGrams],
            ))
        }
        XCTAssertEqual(createCalls.value, 0)
        await store.finish()
    }

    func testRecentWithoutTopQuantitiesOffersLastUsedShortcut() async {
        let quantity = NutritionQuantity(amount: "75", unit: "g")
        let item = recentProduct(topQuantities: [])
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        search.history.recents = .loaded(
            requestID: UUID(20),
            contextDate: date,
            contextMealSlot: .dinner,
            items: [item],
        )
        let store = makeStore(search: search)

        await store.send(.search(.selectRecent(item: item)))
        await store.receive { action in
            guard case let .search(.delegate(.selectedFood(
                id,
                _,
                _,
                _,
                initialQuantity,
                shortcuts,
                _,
            ))) = action
            else {
                return false
            }
            return id == "food-1" && initialQuantity == quantity && shortcuts == [quantity]
        } assert: {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(0),
                initialQuantity: quantity,
                shortcuts: [quantity],
            ))
        }
        await store.finish()
    }

    func testFoodLogSuccessRefreshesRecentsOnceInHistoryScope() async {
        var search = FoodSearch.State(date: date, mealSlot: nil, generation: 7)
        search.catalog.phase = .idle(query: "", scope: .history, results: [])
        let recentRequests = LockIsolated<[RecentRequest]>([])
        let historyClient = SearchHistoryClient(
            recentItems: { from, endDate, mealSlot in
                recentRequests.withValue {
                    $0.append(RecentRequest(from: from, endDate: endDate, mealSlot: mealSlot))
                }
                return []
            },
            categorySuggestions: { _, _ in [] },
        )
        let store = TestStore(
            initialState: SearchTab.State(
                sessionGeneration: 7,
                accountID: "acct-1",
                today: today,
                search: search,
            ),
        ) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.searchHistoryClient = historyClient
        }

        await store.send(.search(.delegate(.selectedFood(
            id: "food-1",
            date: date,
            mealSlot: nil,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        )))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: nil,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(0),
            ))
        }
        let log = foodLog()
        let submission = FoodLogSubmissionSuccess(
            log: log,
            submissionID: "submission-1",
            accountID: "acct-1",
            foodID: "food-1",
            foodName: "Oats",
            date: date,
            mealSlot: .dinner,
            logID: log.id,
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: date,
            slot: .dinner,
            generation: 7,
            submission: submission,
        )))))) {
            $0.sheet = nil
            $0.pendingFoodLogFeedback = log
            $0.pendingFoodLogFeedbackOwnerID = UUID(0)
        }
        await store.receive { action in
            guard case let .delegate(.diaryMutated(delivery)) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: 7, logs: [log])
        }
        await store.receive { action in
            guard case .search(.history(.refreshRecents)) = action else { return false }
            return true
        } assert: {
            $0.search.history.recents = .loading(
                requestID: UUID(1),
                contextDate: self.date,
                contextMealSlot: nil,
                priorItems: [],
            )
        }
        await store.receive { action in
            guard case let .search(.history(.recentsResponse(requestID, contextDate, slot, .success(items)))) =
                action
            else {
                return false
            }
            return requestID == UUID(1) && contextDate == date && slot == nil && items.isEmpty
        } assert: {
            $0.search.history.recents = .loaded(
                requestID: UUID(1),
                contextDate: self.date,
                contextMealSlot: nil,
                items: [],
            )
        }
        XCTAssertEqual(recentRequests.value, [
            RecentRequest(from: date.addingDays(-30), endDate: date, mealSlot: nil),
        ])
        XCTAssertNil(store.state.sheet)
        await store.finish()
    }

    func testSelectedMealOpensSheetWithInitialPortionThenCloses() async {
        let store = makeStore()
        let portion = NutritionQuantity(amount: "2", unit: "serving")
        await store.send(.search(.delegate(.selectedMeal(
            id: "meal-1",
            date: date,
            mealSlot: .lunch,
            quantity: portion,
            generation: 7,
        )))) {
            $0.sheet = .meals(MealFlow.State(
                context: MealsCaptureContext(
                    id: UUID(0),
                    date: self.date,
                    mealSlot: .lunch,
                    accountID: "acct-1",
                    generation: 7,
                    origin: .sheet,
                ),
                initialMealID: "meal-1",
                initialPortion: portion,
            ))
        }
        await store.send(.sheet(.presented(.meals(.delegate(.close(
            generation: 7,
            presentationID: UUID(0),
        )))))) {
            $0.sheet = nil
        }
    }

    private func barcodeSearch() -> FoodSearch.State {
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        search.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
        return search
    }

    func testFoundBarcodeSelectsProductAndPresentsFoodLogWithLookupNote() async throws {
        let hit = try barcodeLookupFixture()
        let code = "0123456789012"
        let store = makeStore(search: barcodeSearch())
        store.dependencies.barcodeClient = BarcodeClient { barcode in
            XCTAssertEqual(barcode, code)
            return hit
        }
        store.dependencies.foodLogCreateClient.createLog = { _, _ in
            XCTFail("Lookup and Cancel must not write a log")
            throw CancellationError()
        }
        await store.send(.search(.queryChanged(code))) {
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.search(.searchSubmitted)) {
            $0.search.barcode = .init(
                barcodeInput: code, lookup: .lookingUp(requestID: UUID(0), barcode: code), sessionGeneration: 7,
            )
        }
        await store.receive(\.search.barcode.lookupResponse) {
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "qa-apple", date: self.date, slot: .dinner, generation: 7,
                accountID: "acct-1", presentationID: UUID(1), lookupNote: "Imported from Open Food Facts",
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.send(.search(.barcode(.lookupResponse(requestID: UUID(0), barcode: code, .success(hit)))))
        XCTAssertEqual(store.state.search.catalog.query, "oats")
        XCTAssertEqual(store.state.search.catalog.scope, .barcode)
        XCTAssertEqual(store.state.search.barcode.barcodeInput, code)
    }

    func testNotFoundBarcodeOffersAdHocAIAndManualEntries() async {
        let code = "0012345"
        let store = makeStore(search: barcodeSearch())
        let lookups = LockIsolated<[String]>([])
        store.dependencies.barcodeClient = BarcodeClient { barcode in
            lookups.withValue { $0.append(barcode) }
            throw BarcodeServiceError.notFound(barcode: barcode)
        }
        await store.send(.search(.queryChanged(code))) {
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.search(.searchSubmitted)) {
            $0.search.barcode = .init(
                barcodeInput: code, lookup: .lookingUp(requestID: UUID(0), barcode: code), sessionGeneration: 7,
            )
        }
        await store.receive(\.search.barcode.lookupResponse) {
            $0.search.barcode = .init(barcodeInput: code, lookup: .notFound(barcode: code), sessionGeneration: 7)
        }
        let context = LibraryLogContext(date: date, mealSlot: .dinner)
        let assistant = CustomFoodCreate.State(
            entry: .assistant(purpose: .adHocLog), accountID: "acct-1", generation: 7,
            today: today, logContext: context, presentationID: UUID(1),
        )
        await store.send(.search(.barcode(.createWithAI))) { $0.sheet = .foodCreation(assistant) }
        await store.send(.search(.barcode(.enterManually)))
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        let manual = CustomFoodCreate.State(
            entry: .adHocLog, accountID: "acct-1", generation: 7,
            today: today, logContext: context, presentationID: UUID(2),
        )
        await store.send(.search(.barcode(.enterManually))) { $0.sheet = .foodCreation(manual) }
        XCTAssertEqual(lookups.value, [code])
    }

    func testUnauthorizedBarcodeAdHocWriteClosesSheetAndExpiresSession() async throws {
        let search = barcodeSearch()
        let date = date
        var manual = CustomFoodCreate.State(
            entry: .adHocLog, accountID: "acct-1", generation: 7,
            today: today, logContext: .init(date: date, mealSlot: .dinner), presentationID: UUID(0),
        )
        manual.adHoc?.submissionState = .submitting
        manual.adHoc?.activeWriteRequestID = UUID(2)
        manual.adHoc?.activeWriteGeneration = 7
        manual.adHoc?.activeWriteAccountID = "acct-1"
        let context = try XCTUnwrap(manual.adHoc).requestContext
        var state = SearchTab.State(sessionGeneration: 7, accountID: "acct-1", today: today, search: search)
        state.sheet = .foodCreation(manual)
        let store = TestStore(initialState: state) { SearchTab() }
        await store.send(.sheet(.presented(.foodCreation(.adHoc(.adHocCompleted(
            requestID: UUID(2), context: context, generation: 7, intentID: "log-only",
            date: date, slot: .dinner, drafts: [], result: .failure(.unauthorized),
        )))))) {
            manual.adHoc?.activeWriteRequestID = nil
            manual.adHoc?.submissionState = .failed(message: String(localized: "foodDetail.error.sessionExpired"))
            manual.adHoc?.isAwaitingSessionExpiryDelivery = true
            $0.sheet = .foodCreation(manual)
        }
        await store.receive { action in
            guard case .sheet(.presented(.foodCreation(.adHoc(.delegate(.sessionExpired(generation: 7)))))) = action
            else { return false }
            return true
        }
        let expiry = CustomFoodCreate.Delegate.sessionExpired(generation: 7)
        await store.receive { action in
            guard case let .sheet(.presented(.foodCreation(.delegate(delegate)))) = action else { return false }
            return delegate == expiry
        } assert: { $0.sheet = nil }
        await store.receive(\.delegate, .sessionExpired)
    }

    func testChangingBarcodeContextCancelsLookupAndRejectsOldHit() async throws {
        let hit = try barcodeLookupFixture()
        let clock = TestClock()
        let code = "0123456789012"
        let today = today
        let store = makeStore(search: barcodeSearch())
        store.dependencies.barcodeClient = BarcodeClient { _ in
            try await clock.sleep(for: .seconds(50))
            return hit
        }
        await store.send(.search(.queryChanged(code))) {
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.search(.searchSubmitted)) {
            $0.search.barcode = .init(
                barcodeInput: code, lookup: .lookingUp(requestID: UUID(0), barcode: code), sessionGeneration: 7,
            )
        }
        await store.send(.search(.updateContext(date: today, mealSlot: .lunch))) {
            $0.search.catalog.originDate = today
            $0.search.catalog.originMealSlot = .lunch
            $0.search.history.contextDate = today
            $0.search.history.contextMealSlot = .lunch
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.search(.barcode(.lookupResponse(requestID: UUID(0), barcode: code, .success(hit)))))
        XCTAssertNil(store.state.sheet)
        XCTAssertEqual(store.state.search.barcode.barcodeInput, code)
        await store.finish()
    }

    func testBarcodeManualCreationForwardsLogThenFinishesAndDismisses() async {
        var search = barcodeSearch()
        search.barcode = .init(barcodeInput: "0012345", lookup: .notFound(barcode: "0012345"), sessionGeneration: 7)
        let store = makeStore(search: search)
        await store.send(.search(.barcode(.enterManually))) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .adHocLog, accountID: "acct-1", generation: 7,
                today: self.today, logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: UUID(0),
            ))
        }
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Soup", brand: nil),
            date: date,
            mealSlot: nil,
            amount: "1",
            unit: "bowl",
            notes: nil,
            timeZone: "UTC",
        )
        let log = FoodLog(
            id: "log-1",
            logDate: date,
            item: .adHoc(AdHocLogItemSnapshot(name: "Soup")),
            quantity: NutritionQuantity(amount: "1", unit: "bowl"),
        )
        let event = LibraryLoggedEvent(
            intentID: "intent-1",
            drafts: [draft],
            logs: [log],
            accountID: "acct-1",
            generation: 7,
            date: date,
            slot: nil,
            presentationID: UUID(0),
        )
        await store.send(.sheet(.presented(.foodCreation(.delegate(.logged(event: event))))))
        await store.receive { action in
            guard case let .delegate(.diaryMutated(delivery)) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: 7, drafts: [draft], logs: [log])
        }
        XCTAssertNotNil(store.state.sheet)
        await store.send(.sheet(.presented(.foodCreation(.delegate(.finished(
            generation: 7,
            presentationID: UUID(0),
        )))))) {
            $0.sheet = nil
        }
    }
}
