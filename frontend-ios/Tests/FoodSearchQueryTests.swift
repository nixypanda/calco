@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class FoodSearchQueryTests: XCTestCase {
    private let requestID = UUID()
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let nextDate = LocalDiaryDate(year: 2026, month: 11, day: 18)
    private let generation = UInt64(42)

    private var result: FoodSearchResult {
        FoodSearchResult(id: "food-1", name: "Oats", brand: "CalCo")
    }

    private func makeStore(
        _ initial: FoodSearchQuery.State,
        requestID: UUID? = nil,
        clock: TestClock<Duration> = TestClock(),
        search: @escaping @Sendable (String, FoodSearchScope) async throws -> [FoodSearchResult],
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

    func testDebouncePreservesRawQuerySendsOnlyLatestTrimmedRequestAndClearsToIdle() async {
        let result = result
        let clock = TestClock()
        let queries = LockIsolated<[(String, FoodSearchScope)]>([])
        let store = makeStore(
            queryState(),
            clock: clock,
            search: { query, scope in
                queries.withValue { $0.append((query, scope)) }
                return [result]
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
        await store.send(.scopeChanged(.barcode)) {
            $0.phase = .idle(query: "oats ", scope: .barcode, results: [])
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
            search: { _, _ in throw FoodSearchServiceError.unauthorized },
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
            search: { query, _ in query == "ab" ? [result] : [] },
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
            result: .success([result]),
        ))
        await store.finish()
    }

    func testSelectionEmitsCapturedContextAndContextChangeClearsOnlySelection() async {
        let store = makeStore(loadedState(), clock: TestClock()) { _, _ in [] }

        await store.send(.selectResult(id: "food-1")) {
            $0.selectedResultID = "food-1"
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

    func testBarcodeTypingAndSubmitPreserveCatalogQueryAcrossScopeSwitch() async {
        let date = date
        let generation = generation
        let clock = TestClock()
        let catalogCalls = LockIsolated<[(String, FoodSearchScope)]>([])
        let barcodeCalls = LockIsolated<[String]>([])
        var initial = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        initial.catalog.phase = .idle(query: "oats", scope: .all, results: [])

        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { query, scope in
                catalogCalls.withValue { $0.append((query, scope)) }
                return []
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { barcode in
                barcodeCalls.withValue { $0.append(barcode) }
                throw BarcodeServiceError.notFound(barcode: barcode)
            })
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.scopeChanged(.barcode)) {
            $0.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
        }
        await store.send(.queryChanged("00a12345")) {
            $0.barcode = BarcodeScan.State(
                barcodeInput: "0012345",
                sessionGeneration: generation,
            )
        }
        XCTAssertEqual(store.state.catalog.query, "oats")
        XCTAssertTrue(catalogCalls.value.isEmpty)

        await store.send(.searchSubmitted) {
            $0.barcode = BarcodeScan.State(
                barcodeInput: "0012345",
                lookup: .lookingUp(requestID: UUID(0), barcode: "0012345"),
                sessionGeneration: generation,
            )
        }
        await store.receive { action in
            guard case let .barcode(.lookupResponse(requestID, barcode, .failure(.notFound(missing)))) = action
            else {
                return false
            }
            return requestID == UUID(0) && barcode == "0012345" && missing == "0012345"
        } assert: {
            $0.barcode = BarcodeScan.State(
                barcodeInput: "0012345",
                lookup: .notFound(barcode: "0012345"),
                sessionGeneration: generation,
            )
        }
        XCTAssertEqual(barcodeCalls.value, ["0012345"])
        XCTAssertTrue(catalogCalls.value.isEmpty)

        await store.send(.scopeChanged(.history)) {
            $0.barcode = BarcodeScan.State(barcodeInput: "0012345", sessionGeneration: generation)
            $0.catalog.phase = .loading(
                requestID: UUID(1),
                query: "oats",
                scope: .history,
                previousResults: [],
            )
            $0.history.categoryLookup = .debouncing(
                requestID: UUID(2),
                query: "oats",
                visibleSuggestions: [],
            )
        }
        await store.receive { action in
            guard case let .catalog(.resultReceived(requestID, query, scope, .success(results))) = action
            else {
                return false
            }
            return requestID == UUID(1) && query == "oats" && scope == .history && results.isEmpty
        } assert: {
            $0.catalog.phase = .loaded(
                requestID: UUID(1),
                query: "oats",
                scope: .history,
                results: [],
            )
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive { action in
            guard case let .history(.categoryDebounceElapsed(requestID, query)) = action else { return false }
            return requestID == UUID(2) && query == "oats"
        } assert: {
            $0.history.categoryLookup = .loading(
                requestID: UUID(2),
                query: "oats",
                visibleSuggestions: [],
            )
        }
        await store.receive { action in
            guard case let .history(.categoryResponse(requestID, query, .success(suggestions))) = action
            else {
                return false
            }
            return requestID == UUID(2) && query == "oats" && suggestions.isEmpty
        } assert: {
            $0.history.categoryLookup = .loaded(
                requestID: UUID(2),
                query: "oats",
                suggestions: [],
            )
        }
        XCTAssertEqual(catalogCalls.value.map(\.0), ["oats"])
        XCTAssertEqual(catalogCalls.value.map(\.1), [.history])

        await store.send(.scopeChanged(.barcode)) {
            $0.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
            $0.history.categoryLookup = .idle
        }
        XCTAssertEqual(store.state.barcode.barcodeInput, "0012345")
        XCTAssertEqual(barcodeCalls.value, ["0012345"])
        await store.finish()
    }

    func testHistoryScopeReloadsRecentsAndKeepsCategorySuggestionsWhileTyping() async {
        let date = date
        let suggestion = CategorySuggestion(value: "fruit", count: 3)
        let recentRequests = LockIsolated<[LocalDiaryDate]>([])
        var initial = FoodSearch.State(date: date, mealSlot: .dinner, generation: generation)
        initial.catalog.phase = .idle(query: "", scope: .custom, results: [])
        initial.catalog.selectedResultID = "selected-food"
        initial.history.categoryLookup = .loaded(
            requestID: UUID(99),
            query: "old",
            suggestions: [suggestion],
        )

        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { _, _ in [] })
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
                scope: .custom,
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
                scope: .custom,
                previousResults: [],
            )
            $0.history.categoryLookup = .debouncing(
                requestID: UUID(3),
                query: "oat",
                visibleSuggestions: [suggestion],
            )
        }
        await store.send(.queryChanged("  ")) {
            $0.catalog.phase = .idle(query: "  ", scope: .custom, results: [])
            $0.history.categoryLookup = .idle
        }
        XCTAssertFalse(store.state.catalog.isSearching)
        await store.send(.scopeChanged(.history)) {
            $0.catalog.phase = .idle(query: "  ", scope: .history, results: [])
            $0.history.recents = .loading(
                requestID: UUID(4),
                contextDate: date,
                contextMealSlot: .dinner,
                priorItems: [],
            )
        }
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
}
