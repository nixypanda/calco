@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class FoodSearchQueryTests: XCTestCase {
    private let requestID = UUID()
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let nextDate = LocalDiaryDate(year: 2026, month: 11, day: 18)
    private let generation = UInt64(42)

    private var result: LogItemSearchResult {
        .product(FoodSearchResult(id: "food-1", name: "Oats", brand: "CalCo"), lastUsed: nil)
    }

    private func makeStore(
        _ initial: FoodSearchQuery.State,
        requestID: UUID? = nil,
        clock: TestClock<Duration> = TestClock(),
        search: @escaping @Sendable (String, SearchScopeOption, Int) async throws -> LogItemSearchPage,
    ) -> TestStore<FoodSearchQuery.State, FoodSearchQuery.Action> {
        TestStore(initialState: initial) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: search)
            if let requestID {
                $0.uuid = .constant(requestID)
            } else {
                $0.uuid = .incrementing
            }
            $0.continuousClock = clock
        }
    }

    private func queryState() -> FoodSearchQuery.State {
        FoodSearchQuery.State(
            originDate: date,
            originMealSlot: nil,
            query: "",
            scope: .all,
            sessionGeneration: generation,
        )
    }

    private func loadedState(
        query: String = "oats",
        scope: SearchScopeOption = .all,
    ) -> FoodSearchQuery.State {
        FoodSearchQuery.State(
            originDate: date,
            originMealSlot: nil,
            phase: .loaded(requestID: requestID, query: query, scope: scope, results: [result]),
            sessionGeneration: generation,
        )
    }

    private func loadedPagingState(
        query: String = "",
        scope: SearchScopeOption = .all,
        results: [LogItemSearchResult] = [productItem, mealItem],
        nextOffset: Int? = 25,
        loadMore: FoodSearchQuery.LoadMore = .idle,
    ) -> FoodSearchQuery.State {
        FoodSearchQuery.State(
            originDate: searchDate,
            phase: .loaded(requestID: UUID(0), query: query, scope: scope, results: results),
            sessionGeneration: 42,
            nextOffset: nextOffset,
            loadMore: loadMore,
        )
    }

    func testDebouncePreservesRawQuerySendsOnlyLatestTrimmedRequestAndClearsToIdle() async {
        let result = result
        let clock = TestClock()
        let queries = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            queryState(),
            clock: clock,
            search: { query, scope, offset in
                queries.withValue { $0.append((query, scope, offset)) }
                return LogItemSearchPage(items: [result], nextOffset: nil)
            },
        )

        await store.send(.queryChanged("oat ")) {
            $0.phase = .debouncing(
                requestID: UUID(0),
                query: "oat ",
                scope: .all,
                previousResults: [],
            )
        }
        await store.send(.queryChanged("oat m ")) {
            $0.phase = .debouncing(
                requestID: UUID(1),
                query: "oat m ",
                scope: .all,
                previousResults: [],
            )
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: UUID(1),
                query: "oat m ",
                scope: .all,
                previousResults: [],
            )
        }
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: UUID(1),
                query: "oat m ",
                scope: .all,
                results: [result],
            )
        }
        XCTAssertEqual(queries.value.map(\.0), ["oat m"])
        XCTAssertEqual(queries.value.map(\.2), [0])
        XCTAssertEqual(store.state.query, "oat m ")

        await store.send(.queryChanged("oat m")) {
            $0.phase = .debouncing(
                requestID: UUID(2),
                query: "oat m",
                scope: .all,
                previousResults: [result],
            )
        }
        XCTAssertEqual(store.state.results, [result])
        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: UUID(2),
                query: "oat m",
                scope: .all,
                previousResults: [result],
            )
        }
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: UUID(2),
                query: "oat m",
                scope: .all,
                results: [result],
            )
        }
        XCTAssertEqual(queries.value.map(\.0), ["oat m", "oat m"])

        await store.send(.queryChanged("")) {
            $0.phase = .idle(query: "", scope: .all, results: [])
        }
        await store.send(.queryChanged("oats ")) {
            $0.phase = .debouncing(
                requestID: UUID(3),
                query: "oats ",
                scope: .all,
                previousResults: [],
            )
        }
        await store.send(.queryChanged("")) {
            $0.phase = .idle(query: "", scope: .all, results: [])
        }
        await store.finish()
    }

    func testUnauthorizedSearchEmitsCapturedGeneration() async {
        let requestID = requestID
        let clock = TestClock()
        let store = makeStore(
            queryState(),
            requestID: requestID,
            clock: clock,
            search: { _, _, _ in throw FoodSearchServiceError.unauthorized },
        )

        await store.send(.queryChanged("ab")) {
            $0.phase = .debouncing(
                requestID: requestID,
                query: "ab",
                scope: .all,
                previousResults: [],
            )
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: requestID,
                query: "ab",
                scope: .all,
                previousResults: [],
            )
        }
        await store.receive(\.resultReceived) {
            $0.phase = .idle(query: "", scope: .all, results: [])
        }
        await store.receive(\.delegate, .sessionExpired(generation: generation))
        await store.finish()
    }

    func testStaleResponseIsIgnored() async {
        let result = result
        let clock = TestClock()
        let store = makeStore(
            queryState(),
            clock: clock,
            search: { query, _, _ in
                LogItemSearchPage(items: query == "ab" ? [result] : [], nextOffset: nil)
            },
        )

        await store.send(.queryChanged("ab")) {
            $0.phase = .debouncing(
                requestID: UUID(0),
                query: "ab",
                scope: .all,
                previousResults: [],
            )
        }
        await store.send(.queryChanged("abc")) {
            $0.phase = .debouncing(
                requestID: UUID(1),
                query: "abc",
                scope: .all,
                previousResults: [],
            )
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: UUID(1),
                query: "abc",
                scope: .all,
                previousResults: [],
            )
        }
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: UUID(1),
                query: "abc",
                scope: .all,
                results: [],
            )
        }
        await store.send(.resultReceived(
            requestID: UUID(0),
            query: "ab",
            scope: .all,
            result: .success(LogItemSearchPage(items: [result], nextOffset: nil)),
        ))
        await store.finish()
    }

    func testSelectionEmitsCapturedContextAndContextChangeClearsOnlySelection() async {
        let store = makeStore(loadedState(), clock: TestClock()) { _, _, _ in
            LogItemSearchPage(items: [], nextOffset: nil)
        }

        await store.send(.selectResult(result)) {
            $0.selectedResultID = "product:food-1"
        }
        await store.receive(\.delegate, .selectedFood(
            id: "food-1",
            date: date,
            mealSlot: nil,
            generation: generation,
        ))
        await store.send(.updateContext(date: nextDate, mealSlot: .dinner)) {
            $0.originDate = self.nextDate
            $0.originMealSlot = .dinner
            $0.selectedResultID = nil
        }
        XCTAssertEqual(store.state.results, [result])
        await store.finish()
    }

    func testScannerPresentationAndScopeSwitchKeepCatalogQuery() async {
        let date = date
        let generation = generation
        let clock = TestClock()
        let catalogCalls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let barcodeCalls = LockIsolated<[String]>([])
        var initial = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        initial.catalog.phase = .idle(query: "oats", scope: .all, results: [])

        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { query, scope, offset in
                catalogCalls.withValue { $0.append((query, scope, offset)) }
                return LogItemSearchPage(items: [], nextOffset: nil)
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { barcode in
                barcodeCalls.withValue { $0.append(barcode) }
                throw BarcodeServiceError.notFound(barcode: barcode)
            })
            $0.barcodeCameraClient = BarcodeCameraClient { .ready }
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.scanTapped) {
            $0.isScannerPresented = true
            $0.barcode = BarcodeScan.State(
                camera: .preparing(sessionID: UUID(0)),
                sessionGeneration: generation,
            )
        }
        await store.receive(\.barcode.cameraPrepared) {
            $0.barcode = BarcodeScan.State(
                camera: .active(sessionID: UUID(0)),
                sessionGeneration: generation,
            )
        }
        await store.send(.barcode(.barcodeChanged("00a12345"))) {
            $0.barcode = BarcodeScan.State(
                barcodeInput: "0012345",
                camera: .active(sessionID: UUID(0)),
                sessionGeneration: generation,
            )
        }
        XCTAssertEqual(store.state.catalog.query, "oats")
        XCTAssertTrue(catalogCalls.value.isEmpty)

        await store.send(.barcode(.lookupSubmitted)) {
            $0.barcode = BarcodeScan.State(
                barcodeInput: "0012345",
                lookup: .lookingUp(requestID: UUID(1), barcode: "0012345"),
                sessionGeneration: generation,
            )
        }
        await store.receive { action in
            guard case let .barcode(.lookupResponse(requestID, barcode, .failure(.notFound(missing)))) = action
            else {
                return false
            }
            return requestID == UUID(1) && barcode == "0012345" && missing == "0012345"
        } assert: {
            $0.barcode = BarcodeScan.State(
                barcodeInput: "0012345",
                lookup: .notFound(barcode: "0012345"),
                sessionGeneration: generation,
            )
        }
        XCTAssertEqual(barcodeCalls.value, ["0012345"])
        XCTAssertTrue(catalogCalls.value.isEmpty)

        await store.send(.scannerCloseRequested) {
            $0.isScannerPresented = false
        }
        await store.send(.scannerDismissed)

        await store.send(.scopeChanged(.history)) {
            $0.catalog.phase = .loading(
                requestID: UUID(2),
                query: "oats",
                scope: .history,
                previousResults: [],
            )
            $0.history.categoryLookup = .debouncing(
                requestID: UUID(3),
                query: "oats",
                visibleSuggestions: [],
            )
        }
        await store.receive { action in
            guard case let .catalog(.resultReceived(requestID, query, scope, .success(page))) = action
            else {
                return false
            }
            return requestID == UUID(2) && query == "oats" && scope == .history && page.items.isEmpty
        } assert: {
            $0.catalog.phase = .loaded(
                requestID: UUID(2),
                query: "oats",
                scope: .history,
                results: [],
            )
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive { action in
            guard case let .history(.categoryDebounceElapsed(requestID, query)) = action else { return false }
            return requestID == UUID(3) && query == "oats"
        } assert: {
            $0.history.categoryLookup = .loading(
                requestID: UUID(3),
                query: "oats",
                visibleSuggestions: [],
            )
        }
        await store.receive { action in
            guard case let .history(.categoryResponse(requestID, query, .success(suggestions))) = action
            else {
                return false
            }
            return requestID == UUID(3) && query == "oats" && suggestions.isEmpty
        } assert: {
            $0.history.categoryLookup = .loaded(
                requestID: UUID(3),
                query: "oats",
                suggestions: [],
            )
        }
        XCTAssertEqual(catalogCalls.value.map(\.0), ["oats"])
        XCTAssertEqual(catalogCalls.value.map(\.1), [.history])

        XCTAssertEqual(store.state.barcode.barcodeInput, "0012345")
        XCTAssertEqual(barcodeCalls.value, ["0012345"])
        await store.finish()
    }

    func testHistoryScopeReloadsRecentsAndKeepsCategorySuggestionsWhileTyping() async {
        let date = date
        let suggestion = CategorySuggestion(value: "fruit", count: 3)
        let recentRequests = LockIsolated<[LocalDiaryDate]>([])
        var initial = FoodSearch.State(date: date, mealSlot: .dinner, generation: generation)
        initial.catalog.phase = .idle(query: "", scope: .history, results: [])
        initial.catalog.selectedResultID = "selected-food"
        initial.history.categoryLookup = .loaded(
            requestID: UUID(99),
            query: "old",
            suggestions: [suggestion],
        )

        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { _, _, _ in
                LogItemSearchPage(items: [], nextOffset: nil)
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { from, through, slot in
                    XCTAssertEqual(from, date.addingDays(-30))
                    XCTAssertEqual(through, date)
                    XCTAssertEqual(slot, .dinner)
                    recentRequests.withValue { $0.append(through) }
                    return []
                },
                categorySuggestions: { _, _ in [] },
            )
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }

        await store.send(.queryChanged("oats")) {
            $0.catalog.phase = .debouncing(
                requestID: UUID(0),
                query: "oats",
                scope: .history,
                previousResults: [],
            )
            $0.catalog.selectedResultID = nil
            $0.history.categoryLookup = .debouncing(
                requestID: UUID(1),
                query: "oats",
                visibleSuggestions: [suggestion],
            )
        }
        XCTAssertTrue(store.state.catalog.isSearching)
        await store.send(.queryChanged("oat")) {
            $0.catalog.phase = .debouncing(
                requestID: UUID(2),
                query: "oat",
                scope: .history,
                previousResults: [],
            )
            $0.history.categoryLookup = .debouncing(
                requestID: UUID(3),
                query: "oat",
                visibleSuggestions: [suggestion],
            )
        }
        await store.send(.queryChanged("  ")) {
            $0.catalog.phase = .idle(query: "  ", scope: .history, results: [])
            $0.history.categoryLookup = .idle
            $0.history.recents = .loading(
                requestID: UUID(4),
                contextDate: date,
                contextMealSlot: .dinner,
                priorItems: [],
            )
        }
        XCTAssertFalse(store.state.catalog.isSearching)
        XCTAssertTrue(store.state.history.recents.isLoading)
        await store.receive(\.history.recentsResponse) {
            $0.history.recents = .loaded(
                requestID: UUID(4),
                contextDate: date,
                contextMealSlot: .dinner,
                items: [],
            )
        }
        XCTAssertFalse(store.state.history.recents.isLoading)
        await store.send(.appeared)
        await store.send(.queryChanged("oat")) {
            $0.catalog.phase = .debouncing(
                requestID: UUID(5),
                query: "oat",
                scope: .history,
                previousResults: [],
            )
            $0.history.categoryLookup = .debouncing(
                requestID: UUID(6),
                query: "oat",
                visibleSuggestions: [],
            )
        }
        await store.send(.queryChanged("")) {
            $0.catalog.phase = .idle(query: "", scope: .history, results: [])
            $0.history.categoryLookup = .idle
        }
        await store.finish()
        XCTAssertEqual(store.state.history.recents.visibleItems, [])
        XCTAssertEqual(recentRequests.value, [date])
    }

    func testMyMealsDoesNotRequestCategorySuggestions() async {
        let categoryCalls = LockIsolated<[String]>([])
        var initial = FoodSearch.State(date: date, mealSlot: .dinner, generation: generation)
        initial.catalog.phase = .loaded(requestID: UUID(90), query: "oat", scope: .myMeals, results: [])
        initial.history.categoryLookup = .loaded(
            requestID: UUID(91),
            query: "oat",
            suggestions: [],
        )
        let page = searchPage([mealItem], nextOffset: nil)
        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { _, _, _ in page })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { query, _ in
                    categoryCalls.withValue { $0.append(query) }
                    return []
                },
            )
            $0.barcodeClient = BarcodeClient(lookup: { barcode in
                throw BarcodeServiceError.notFound(barcode: barcode)
            })
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }

        await store.send(.searchSubmitted) {
            $0.catalog.phase = .loading(requestID: UUID(0), query: "oat", scope: .myMeals, previousResults: [])
            $0.history.categoryLookup = .idle
        }
        await store.receive { action in
            guard case let .catalog(.resultReceived(requestID, query, scope, .success(received)))
                = action
            else { return false }
            return requestID == UUID(0) && query == "oat" && scope == .myMeals && received == page
        } assert: {
            $0.catalog.phase = .loaded(
                requestID: UUID(0),
                query: "oat",
                scope: .myMeals,
                results: [mealItem],
            )
        }
        XCTAssertTrue(categoryCalls.value.isEmpty)
        await store.finish()
    }

    // MARK: - Browse rule

    func testQueryChangedToEmptyInMyFoodsLoadsBrowsePageZero() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem, productItem], nextOffset: 25)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "oats",
                scope: .myFoods,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.queryChanged("")) {
            $0.phase = .loading(requestID: UUID(0), query: "", scope: .myFoods, previousResults: [])
            $0.loadMore = .idle
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "",
            scope: .myFoods,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "", scope: .myFoods, results: [mealItem, productItem])
            $0.nextOffset = 25
        }
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myFoods])
        XCTAssertEqual(calls.value.map(\.2), [0])
        XCTAssertEqual(store.state.nextOffset, 25)
        await store.finish()
    }

    func testSearchSubmittedWithEmptyQueryInMyMealsLoadsBrowsePageZero() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem], nextOffset: nil)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "  ",
                scope: .myMeals,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.searchSubmitted) {
            $0.phase = .loading(requestID: UUID(0), query: "  ", scope: .myMeals, previousResults: [])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "  ",
            scope: .myMeals,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "  ", scope: .myMeals, results: [mealItem])
        }
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myMeals])
        XCTAssertEqual(calls.value.map(\.2), [0])
        await store.finish()
    }

    func testScopeChangedToMyFoodsWithEmptyQueryLoadsBrowsePageZero() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([productItem], nextOffset: nil)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "",
                scope: .all,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.scopeChanged(.myFoods)) {
            $0.phase = .loading(requestID: UUID(0), query: "", scope: .myFoods, previousResults: [])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "",
            scope: .myFoods,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "", scope: .myFoods, results: [productItem])
        }
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myFoods])
        XCTAssertEqual(calls.value.map(\.2), [0])
        await store.finish()
    }

    func testScopeChangedToMyMealsWithNonEmptyQuerySearchesNormally() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem], nextOffset: nil)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "oats",
                scope: .all,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.scopeChanged(.myMeals)) {
            $0.phase = .loading(requestID: UUID(0), query: "oats", scope: .myMeals, previousResults: [])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "oats",
            scope: .myMeals,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "oats", scope: .myMeals, results: [mealItem])
        }
        XCTAssertEqual(calls.value.map(\.0), ["oats"])
        XCTAssertEqual(calls.value.map(\.1), [.myMeals])
        XCTAssertEqual(calls.value.map(\.2), [0])
        await store.finish()
    }

    func testAppearedInMyMealsLoadsBrowsePageZero() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem], nextOffset: nil)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "",
                scope: .myMeals,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.appeared) {
            $0.phase = .loading(requestID: UUID(0), query: "", scope: .myMeals, previousResults: [])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "",
            scope: .myMeals,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "", scope: .myMeals, results: [mealItem])
        }
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myMeals])
        XCTAssertEqual(calls.value.map(\.2), [0])
        await store.finish()
    }

    func testUpdateContextInMyFoodsWithEmptyQueryReloadsBrowsePageZero() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem], nextOffset: nil)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "",
                scope: .myFoods,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.updateContext(date: searchNextDate, mealSlot: .lunch)) {
            $0.originDate = searchNextDate
            $0.originMealSlot = .lunch
            $0.phase = .loading(requestID: UUID(0), query: "", scope: .myFoods, previousResults: [])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "",
            scope: .myFoods,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "", scope: .myFoods, results: [mealItem])
        }
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myFoods])
        XCTAssertEqual(calls.value.map(\.2), [0])
        await store.finish()
    }

    func testUpdateContextWithNoChangeDoesNotReload() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                query: "",
                scope: .myFoods,
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return searchPage([])
            },
        )

        await store.send(.updateContext(date: searchDate, mealSlot: nil))
        XCTAssertTrue(calls.value.isEmpty)
        await store.finish()
    }

    func testUnauthorizedResetInMyFoodsGoesIdleAndEmitsSessionExpired() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                phase: .loading(
                    requestID: UUID(0),
                    query: "oats",
                    scope: .myFoods,
                    previousResults: [productItem],
                ),
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return searchPage([])
            },
        )

        await store.send(.resultReceived(
            requestID: UUID(0),
            query: "oats",
            scope: .myFoods,
            result: .failure(.unauthorized),
        )) {
            $0.phase = .idle(query: "", scope: .myFoods, results: [])
        }
        await store.receive(\.delegate, .sessionExpired(generation: 42))
        XCTAssertTrue(calls.value.isEmpty)
        await store.finish()
    }

    func testRetryFromFailedInMyMealsLoadsBrowsePageZero() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem, productItem], nextOffset: nil)
        let store = makeStore(
            FoodSearchQuery.State(
                originDate: searchDate,
                phase: .failed(
                    requestID: UUID(0),
                    query: "",
                    scope: .myMeals,
                    message: "offline",
                    previousResults: [mealItem],
                ),
                sessionGeneration: 42,
            ),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.searchSubmitted) {
            $0.phase = .loading(requestID: UUID(0), query: "", scope: .myMeals, previousResults: [mealItem])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "",
            scope: .myMeals,
            result: .success(page),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "", scope: .myMeals, results: [mealItem, productItem])
        }
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myMeals])
        XCTAssertEqual(calls.value.map(\.2), [0])
        await store.finish()
    }

    // MARK: - Load more

    func testDuplicateLoadMoreWhileInFlightIsIgnored() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            loadedPagingState(loadMore: .loading(requestID: UUID(1))),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return searchPage([])
            },
        )

        await store.send(.loadMoreRequested)
        await store.send(.loadMoreRequested)
        XCTAssertTrue(calls.value.isEmpty)
        await store.finish()
    }

    func testLoadMoreWithoutNextOffsetIsIgnored() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            loadedPagingState(nextOffset: nil),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return searchPage([])
            },
        )

        await store.send(.loadMoreRequested)
        XCTAssertTrue(calls.value.isEmpty)
        await store.finish()
    }

    func testLoadMoreStaleRequestIDIsIgnored() async {
        let store = makeStore(
            loadedPagingState(loadMore: .loading(requestID: UUID(1))),
            clock: TestClock(),
            search: { _, _, _ in searchPage([]) },
        )

        let soupItem = LogItemSearchResult.meal(
            MealSearchResult(id: "meal-2", name: "Soup", componentCount: 2),
            lastUsed: nil,
        )
        await store.send(.loadMoreReceived(
            requestID: UUID(99),
            result: .success(searchPage([soupItem], nextOffset: 50)),
        ))
        await store.send(.loadMoreReceived(
            requestID: UUID(1),
            result: .success(searchPage([soupItem], nextOffset: 50)),
        )) {
            $0.phase = .loaded(
                requestID: UUID(0),
                query: "",
                scope: .all,
                results: [productItem, mealItem, soupItem],
            )
            $0.nextOffset = 50
            $0.loadMore = .idle
        }
        await store.finish()
    }

    func testLoadMoreAppendsDedupesByListID() async {
        let soupItem = LogItemSearchResult.meal(
            MealSearchResult(id: "meal-2", name: "Soup", componentCount: 2),
            lastUsed: nil,
        )
        let page = searchPage(
            [
                .product(productResult, lastUsed: lastUsedFixture),
                .meal(mealResult, lastUsed: nil),
                soupItem,
            ],
            nextOffset: 50,
        )
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            loadedPagingState(scope: .myMeals, results: [productItem, mealItem]),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return page
            },
        )

        await store.send(.loadMoreRequested) {
            $0.loadMore = .loading(requestID: UUID(0))
        }
        await store.receive(.loadMoreReceived(requestID: UUID(0), result: .success(page))) {
            $0.phase = .loaded(
                requestID: UUID(0),
                query: "",
                scope: .myMeals,
                results: [productItem, mealItem, soupItem],
            )
            $0.nextOffset = 50
            $0.loadMore = .idle
        }

        XCTAssertEqual(store.state.results.count, 3)
        XCTAssertEqual(store.state.results.map(\.listID), ["product:food-1", "meal:meal-1", "meal:meal-2"])
        XCTAssertNil(store.state.results.first?.lastUsed)
        XCTAssertEqual(store.state.nextOffset, 50)
        XCTAssertEqual(store.state.loadMore, .idle)
        XCTAssertEqual(calls.value.map(\.0), [""])
        XCTAssertEqual(calls.value.map(\.1), [.myMeals])
        XCTAssertEqual(calls.value.map(\.2), [25])
        await store.finish()
    }

    func testFirstPageRequestsOffsetZeroAndLoadMoreRequestsNextOffset() async {
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let firstPage = searchPage([productItem], nextOffset: 25)
        let secondPage = searchPage([mealItem], nextOffset: 50)
        var state = queryState()
        state.phase = .idle(query: "oats", scope: .all, results: [])
        let store = makeStore(
            state,
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                return offset == 0 ? firstPage : secondPage
            },
        )

        await store.send(.searchSubmitted) {
            $0.phase = .loading(requestID: UUID(0), query: "oats", scope: .all, previousResults: [])
        }
        await store.receive(.resultReceived(
            requestID: UUID(0),
            query: "oats",
            scope: .all,
            result: .success(firstPage),
        )) {
            $0.phase = .loaded(requestID: UUID(0), query: "oats", scope: .all, results: [productItem])
            $0.nextOffset = 25
        }
        await store.send(.loadMoreRequested) {
            $0.loadMore = .loading(requestID: UUID(1))
        }
        await store.receive(.loadMoreReceived(requestID: UUID(1), result: .success(secondPage))) {
            $0.phase = .loaded(
                requestID: UUID(0),
                query: "oats",
                scope: .all,
                results: [productItem, mealItem],
            )
            $0.nextOffset = 50
            $0.loadMore = .idle
        }

        XCTAssertEqual(calls.value.map(\.0), ["oats", "oats"])
        XCTAssertEqual(calls.value.map(\.2), [0, 25])
        await store.finish()
    }

    func testFailedLoadMoreKeepsRowsAndAllowsRetry() async {
        let attempts = LockIsolated(0)
        let calls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let store = makeStore(
            loadedPagingState(query: " oats ", scope: .myFoods, results: [productItem], nextOffset: 25),
            clock: TestClock(),
            search: { query, scope, offset in
                calls.withValue { $0.append((query, scope, offset)) }
                let attempt = attempts.withValue { value -> Int in
                    value += 1
                    return value
                }
                if attempt == 1 {
                    throw FoodSearchServiceError("offline")
                }
                return searchPage([mealItem], nextOffset: 50)
            },
        )

        await store.send(.loadMoreRequested) {
            $0.loadMore = .loading(requestID: UUID(0))
        }
        await store.receive(.loadMoreReceived(
            requestID: UUID(0),
            result: .failure(FoodSearchServiceError("offline")),
        )) {
            $0.loadMore = .failed(message: "offline")
        }
        XCTAssertEqual(store.state.results, [productItem])
        XCTAssertEqual(store.state.nextOffset, 25)

        await store.send(.loadMoreRequested) {
            $0.loadMore = .loading(requestID: UUID(1))
        }
        await store.receive(.loadMoreReceived(
            requestID: UUID(1),
            result: .success(searchPage([mealItem], nextOffset: 50)),
        )) {
            $0.phase = .loaded(
                requestID: UUID(0),
                query: " oats ",
                scope: .myFoods,
                results: [productItem, mealItem],
            )
            $0.nextOffset = 50
            $0.loadMore = .idle
        }
        XCTAssertEqual(calls.value.map(\.0), ["oats", "oats"])
        XCTAssertEqual(calls.value.map(\.1), [.myFoods, .myFoods])
        XCTAssertEqual(calls.value.map(\.2), [25, 25])
        await store.finish()
    }

    func testQueryChangeCancelsLoadMoreAndIgnoresLateResult() async {
        let clock = TestClock()
        let store = makeStore(
            loadedPagingState(loadMore: .loading(requestID: UUID(1))),
            clock: clock,
            search: { _, _, _ in searchPage([]) },
        )

        await store.send(.queryChanged("oat")) {
            $0.phase = .debouncing(
                requestID: UUID(0),
                query: "oat",
                scope: .all,
                previousResults: [productItem, mealItem],
            )
            $0.loadMore = .idle
            $0.nextOffset = nil
        }
        await store.send(.loadMoreReceived(
            requestID: UUID(1),
            result: .success(searchPage([mealItem], nextOffset: 50)),
        ))

        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: UUID(0),
                query: "oat",
                scope: .all,
                previousResults: [productItem, mealItem],
            )
        }
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(requestID: UUID(0), query: "oat", scope: .all, results: [])
        }
        await store.finish()
    }

    func testScopeChangeCancelsLoadMoreAndIgnoresLateResult() async {
        let store = makeStore(
            loadedPagingState(loadMore: .loading(requestID: UUID(1))),
            clock: TestClock(),
            search: { _, _, _ in searchPage([]) },
        )

        await store.send(.scopeChanged(.history)) {
            $0.phase = .idle(query: "", scope: .history, results: [])
            $0.loadMore = .idle
            $0.nextOffset = nil
        }
        await store.send(.loadMoreReceived(
            requestID: UUID(1),
            result: .success(searchPage([mealItem], nextOffset: 50)),
        ))
        await store.finish()
    }
}
