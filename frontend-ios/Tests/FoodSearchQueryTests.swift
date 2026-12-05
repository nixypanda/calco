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

    private func makeClient(
        search: @escaping @Sendable (String, FoodSearchScope) async throws -> [FoodSearchResult],
    ) -> FoodSearchClient {
        FoodSearchClient(search: search)
    }

    private final class QueryCapture: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var queries: [String] = []

        func append(_ query: String) {
            lock.withLock { queries.append(query) }
        }
    }

    func testDebounceLoadsCatalogResult() async {
        let result = result
        let requestID = requestID
        let generation = generation
        let date = date
        let clock = TestClock()
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                query: "",
                scope: .all,
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in [result] }
            $0.uuid = .constant(requestID)
            $0.continuousClock = clock
        }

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
            $0.phase = .loaded(
                requestID: requestID,
                query: "ab",
                scope: .all,
                results: [result],
            )
        }
        await store.finish()
    }

    func testEmptyQueryClearsToIdle() async {
        let result = result
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                phase: .loaded(
                    requestID: requestID,
                    query: "oats",
                    scope: .all,
                    results: [result],
                ),
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in [result] }
            $0.uuid = .constant(requestID)
            $0.continuousClock = TestClock()
        }

        await store.send(.queryChanged("")) {
            $0.phase = .idle(query: "", scope: .all, results: [])
        }
        await store.finish()
    }

    func testVisibleResultsRemainWhileDebouncing() async {
        let result = result
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                phase: .loaded(
                    requestID: requestID,
                    query: "oats",
                    scope: .all,
                    results: [result],
                ),
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in [result] }
            $0.uuid = .constant(requestID)
            $0.continuousClock = TestClock()
        }

        let task = await store.send(.queryChanged("oat")) {
            $0.phase = .debouncing(
                requestID: self.requestID,
                query: "oat",
                scope: .all,
                previousResults: [result],
            )
        }
        XCTAssertEqual(store.state.results, [result])
        await task.cancel()
        await store.finish()
    }

    func testScopeChangeToBarcodeCancelsCatalogWork() async {
        let result = result
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                phase: .loaded(
                    requestID: requestID,
                    query: "oats",
                    scope: .all,
                    results: [result],
                ),
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in [result] }
            $0.uuid = .constant(requestID)
            $0.continuousClock = TestClock()
        }

        await store.send(.scopeChanged(.barcode)) {
            $0.phase = .idle(query: "oats", scope: .barcode, results: [])
        }
        await store.finish()
    }

    func testUnauthorizedSearchEmitsCapturedGeneration() async {
        let requestID = requestID
        let generation = generation
        let date = date
        let clock = TestClock()
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                query: "",
                scope: .all,
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in
                throw FoodSearchServiceError.unauthorized
            }
            $0.uuid = .constant(requestID)
            $0.continuousClock = clock
        }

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

    func testStaleResponseIsIgnored() async throws {
        let result = result
        let generation = generation
        let date = date
        let clock = TestClock()
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                query: "",
                scope: .all,
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { query, _ in
                if query == "ab" {
                    return [result]
                }
                return []
            }
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.queryChanged("ab")) {
            $0.phase = .debouncing(
                requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
                query: "ab",
                scope: .all,
                previousResults: [],
            )
        }
        await store.send(.queryChanged("abc")) {
            $0.phase = .debouncing(
                requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                query: "abc",
                scope: .all,
                previousResults: [],
            )
        }

        await clock.advance(by: .milliseconds(300))

        let secondRequestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: secondRequestID,
                query: "abc",
                scope: .all,
                previousResults: [],
            )
        }
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: secondRequestID,
                query: "abc",
                scope: .all,
                results: [],
            )
        }

        let firstRequestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        await store.send(.resultReceived(
            requestID: firstRequestID,
            query: "ab",
            scope: .all,
            result: .success([result]),
        ))
        await store.finish()
    }

    func testSelectResultEmitsCapturedContext() async {
        let result = result
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                phase: .loaded(
                    requestID: requestID,
                    query: "oats",
                    scope: .all,
                    results: [result],
                ),
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in [result] }
            $0.uuid = .constant(requestID)
            $0.continuousClock = TestClock()
        }

        await store.send(.selectResult(id: result.id)) {
            $0.selectedResultID = result.id
        }
        await store.receive(\.delegate, .selectedFood(
            id: result.id,
            date: date,
            mealSlot: nil,
            generation: generation,
        ))
        await store.finish()
    }

    func testContextUpdatePreservesResultsAndClearsSelection() async {
        let result = result
        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                phase: .loaded(
                    requestID: requestID,
                    query: "oats",
                    scope: .all,
                    results: [result],
                ),
                sessionGeneration: generation,
                selectedResultID: result.id,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { _, _ in [result] }
            $0.uuid = .constant(requestID)
            $0.continuousClock = TestClock()
        }

        await store.send(.updateContext(date: nextDate, mealSlot: nil)) {
            $0.originDate = self.nextDate
            $0.selectedResultID = nil
        }
        XCTAssertEqual(store.state.results, [result])
        await store.finish()
    }

    func testRawQuerySpacesPreservedAndOnlyLatestTrimmedRequestFires() async throws {
        let result = result
        let clock = TestClock()
        let firstRequestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        let secondRequestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))

        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                query: "",
                scope: .all,
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { query, scope in
                XCTAssertEqual(query, "oat m")
                XCTAssertEqual(scope, .all)
                return [result]
            }
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.queryChanged("oat ")) {
            $0.phase = .debouncing(
                requestID: firstRequestID,
                query: "oat ",
                scope: .all,
                previousResults: [],
            )
        }
        XCTAssertEqual(store.state.query, "oat ")

        await store.send(.queryChanged("oat m ")) {
            $0.phase = .debouncing(
                requestID: secondRequestID,
                query: "oat m ",
                scope: .all,
                previousResults: [],
            )
        }
        XCTAssertEqual(store.state.query, "oat m ")

        await clock.advance(by: .milliseconds(300))

        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: secondRequestID,
                query: "oat m ",
                scope: .all,
                previousResults: [],
            )
        }
        XCTAssertEqual(store.state.query, "oat m ")
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: secondRequestID,
                query: "oat m ",
                scope: .all,
                results: [result],
            )
        }
        XCTAssertEqual(store.state.query, "oat m ")
        await store.finish()
    }

    func testTrailingSpaceSurvivesCompletedDebounceAndTypingContinues() async throws {
        let result = result
        let clock = TestClock()
        let firstRequestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        let secondRequestID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let capture = QueryCapture()

        let store = TestStore(
            initialState: FoodSearchQuery.State(
                originDate: date,
                originMealSlot: nil,
                query: "",
                scope: .all,
                sessionGeneration: generation,
            ),
        ) {
            FoodSearchQuery()
        } withDependencies: {
            $0.foodSearchClient = makeClient { query, _ in
                capture.append(query)
                return [result]
            }
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.queryChanged("oat ")) {
            $0.phase = .debouncing(
                requestID: firstRequestID,
                query: "oat ",
                scope: .all,
                previousResults: [],
            )
        }
        XCTAssertEqual(store.state.query, "oat ")
        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: firstRequestID,
                query: "oat ",
                scope: .all,
                previousResults: [],
            )
        }
        XCTAssertEqual(store.state.query, "oat ")
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: firstRequestID,
                query: "oat ",
                scope: .all,
                results: [result],
            )
        }
        XCTAssertEqual(store.state.query, "oat ")

        await store.send(.queryChanged("oat m")) {
            $0.phase = .debouncing(
                requestID: secondRequestID,
                query: "oat m",
                scope: .all,
                previousResults: [result],
            )
        }
        XCTAssertEqual(store.state.query, "oat m")
        await clock.advance(by: .milliseconds(300))
        await store.receive(\.searchDebounced) {
            $0.phase = .loading(
                requestID: secondRequestID,
                query: "oat m",
                scope: .all,
                previousResults: [result],
            )
        }
        XCTAssertEqual(store.state.query, "oat m")
        await store.receive(\.resultReceived) {
            $0.phase = .loaded(
                requestID: secondRequestID,
                query: "oat m",
                scope: .all,
                results: [result],
            )
        }
        XCTAssertEqual(store.state.query, "oat m")
        XCTAssertEqual(capture.queries, ["oat", "oat m"])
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
        XCTAssertEqual(store.state.barcode.barcodeInput, "0012345")

        await store.send(.queryChanged("")) {
            $0.catalog.phase = .idle(query: "", scope: .history, results: [])
            $0.history.categoryLookup = .idle
            $0.history.recents = .loading(
                requestID: UUID(3),
                contextDate: date,
                contextMealSlot: .breakfast,
                priorItems: [],
            )
        }
        await store.receive(\.history.recentsResponse) {
            $0.history.recents = .loaded(requestID: UUID(3), contextDate: date, contextMealSlot: .breakfast, items: [])
        }
        XCTAssertEqual(store.state.barcode.barcodeInput, "0012345")
        await store.send(.scopeChanged(.barcode)) {
            $0.catalog.phase = .idle(query: "", scope: .barcode, results: [])
        }
        XCTAssertEqual(store.state.barcode.barcodeInput, "0012345")
        XCTAssertEqual(barcodeCalls.value, ["0012345"])
        await store.finish()
    }

    func testClearingHistoryQueryLoadsRecentsForContextChangedInCustomScope() async {
        let date = date
        let nextDate = nextDate
        var initial = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        initial.catalog.phase = .idle(query: "oats", scope: .custom, results: [])
        initial.history.recents = .loaded(
            requestID: UUID(99),
            contextDate: date,
            contextMealSlot: .breakfast,
            items: [],
        )
        let calls = LockIsolated<[LocalDiaryDate]>([])
        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
            $0.foodSearchClient = FoodSearchClient { _, _ in [] }
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { from, through, slot in
                    XCTAssertEqual(from, nextDate.addingDays(-30))
                    XCTAssertEqual(through, nextDate)
                    XCTAssertEqual(slot, .dinner)
                    calls.withValue { $0.append(through) }
                    return []
                },
                categorySuggestions: { _, _ in [] },
            )
        }

        await store.send(.updateContext(date: nextDate, mealSlot: .dinner)) {
            $0.catalog.originDate = nextDate
            $0.catalog.originMealSlot = .dinner
            $0.history.contextDate = nextDate
            $0.history.contextMealSlot = .dinner
            $0.history.recents = .idle
        }
        await store.send(.scopeChanged(.history)) {
            $0.catalog.phase = .loading(requestID: UUID(0), query: "oats", scope: .history, previousResults: [])
            $0.history.categoryLookup = .debouncing(requestID: UUID(1), query: "oats", visibleSuggestions: [])
        }
        await store.receive(\.catalog.resultReceived) {
            $0.catalog.phase = .loaded(requestID: UUID(0), query: "oats", scope: .history, results: [])
        }
        XCTAssertTrue(calls.value.isEmpty)

        await store.send(.queryChanged(" ")) {
            $0.catalog.phase = .idle(query: " ", scope: .history, results: [])
            $0.history.categoryLookup = .idle
            $0.history.recents = .loading(
                requestID: UUID(2),
                contextDate: nextDate,
                contextMealSlot: .dinner,
                priorItems: [],
            )
        }
        await store.receive(\.history.recentsResponse) {
            $0.history.recents = .loaded(requestID: UUID(2), contextDate: nextDate, contextMealSlot: .dinner, items: [])
        }
        await store.send(.queryChanged("")) {
            $0.catalog.phase = .idle(query: "", scope: .history, results: [])
        }
        XCTAssertEqual(calls.value, [nextDate])
        await store.finish()
    }

    func testComposedBarcodeToHistoryTypedQuerySettles() async {
        let clock = TestClock()
        let date = date
        let generation = generation
        let apple = FoodSearchResult(id: "qa-apple", name: "QA Apple", brand: "CalCo")
        let stale = FoodSearchResult(id: "qa-stale", name: "Stale", brand: "CalCo")
        let gate = SearchGate()
        let searched = LockIsolated<[(String, FoodSearchScope)]>([])
        var initial = FoodSearch.State(date: date, mealSlot: nil, generation: generation)
        initial.catalog.phase = .idle(query: "", scope: .barcode, results: [])

        let store = TestStore(initialState: initial) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = makeClient { query, scope in
                searched.withValue { $0.append((query, scope)) }
                if query == "apple" {
                    await gate.wait(); return [stale]
                }
                return [apple]
            }
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.scopeChanged(.history)) {
            $0.catalog.phase = .idle(query: "", scope: .history, results: [])
            $0.history.recents = .loading(requestID: UUID(0), contextDate: date, contextMealSlot: nil, priorItems: [])
        }
        await store.receive { action in
            guard case let .history(.recentsResponse(id, responseDate, slot, .success(items))) = action
            else { return false }
            return id == UUID(0) && responseDate == date && slot == nil && items.isEmpty
        } assert: {
            $0.history.recents = .loaded(requestID: UUID(0), contextDate: date, contextMealSlot: nil, items: [])
        }
        await store.send(.appeared)

        await store.send(.queryChanged("apple")) {
            $0.catalog.phase = .debouncing(requestID: UUID(1), query: "apple", scope: .history, previousResults: [])
            $0.history.categoryLookup = .debouncing(requestID: UUID(2), query: "apple", visibleSuggestions: [])
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive { action in
            guard case let .catalog(.searchDebounced(id, query, scope)) = action else { return false }
            return id == UUID(1) && query == "apple" && scope == .history
        } assert: {
            $0.catalog.phase = .loading(requestID: UUID(1), query: "apple", scope: .history, previousResults: [])
        }
        await store.receive { action in
            guard case let .history(.categoryDebounceElapsed(id, query)) = action else { return false }
            return id == UUID(2) && query == "apple"
        } assert: {
            $0.history.categoryLookup = .loading(requestID: UUID(2), query: "apple", visibleSuggestions: [])
        }
        await store.receive { action in
            guard case let .history(.categoryResponse(id, query, .success(items))) = action else { return false }
            return id == UUID(2) && query == "apple" && items.isEmpty
        } assert: {
            $0.history.categoryLookup = .loaded(requestID: UUID(2), query: "apple", suggestions: [])
        }

        await store.send(.queryChanged("apple pie")) {
            $0.catalog.phase = .debouncing(requestID: UUID(3), query: "apple pie", scope: .history, previousResults: [])
            $0.history.categoryLookup = .debouncing(requestID: UUID(4), query: "apple pie", visibleSuggestions: [])
        }
        await clock.advance(by: .milliseconds(300))
        await store.receive { action in
            guard case let .catalog(.searchDebounced(id, query, scope)) = action else { return false }
            return id == UUID(3) && query == "apple pie" && scope == .history
        } assert: {
            $0.catalog.phase = .loading(requestID: UUID(3), query: "apple pie", scope: .history, previousResults: [])
        }
        await store.receive { action in
            guard case let .catalog(.resultReceived(id, query, scope, .success(items))) = action else { return false }
            return id == UUID(3) && query == "apple pie" && scope == .history && items == [apple]
        } assert: {
            $0.catalog.phase = .loaded(requestID: UUID(3), query: "apple pie", scope: .history, results: [apple])
        }
        await store.receive { action in
            guard case let .history(.categoryDebounceElapsed(id, query)) = action else { return false }
            return id == UUID(4) && query == "apple pie"
        } assert: {
            $0.history.categoryLookup = .loading(requestID: UUID(4), query: "apple pie", visibleSuggestions: [])
        }
        await store.receive { action in
            guard case let .history(.categoryResponse(id, query, .success(items))) = action else { return false }
            return id == UUID(4) && query == "apple pie" && items.isEmpty
        } assert: {
            $0.history.categoryLookup = .loaded(requestID: UUID(4), query: "apple pie", suggestions: [])
        }

        await gate.open()
        XCTAssertFalse(store.state.catalog.isSearching)
        XCTAssertEqual(store.state.catalog.results, [apple])
        XCTAssertEqual(searched.value.map(\.0), ["apple", "apple pie"])
        XCTAssertEqual(searched.value.map(\.1), [.history, .history])
        await store.finish()
    }

    func testRecentsVisibleItemsKeepPriorRowsWhileReloading() {
        let item = RecentLogItem(
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            lastUsedDate: date.addingDays(-1),
            mealSlot: .breakfast,
            quantity: NutritionQuantity(amount: "75", unit: "g"),
        )
        let loading = FoodSearchHistory.RecentsLoad.loading(
            requestID: UUID(0),
            contextDate: date,
            contextMealSlot: .breakfast,
            priorItems: [item],
        )
        XCTAssertEqual(loading.visibleItems, [item])
        XCTAssertTrue(loading.isLoading)

        let failed = FoodSearchHistory.RecentsLoad.failed(
            requestID: UUID(1),
            contextDate: date,
            contextMealSlot: .breakfast,
            message: "offline",
        )
        XCTAssertTrue(failed.visibleItems.isEmpty)
    }
}

/// Deterministic in-flight gate: holds the first catalog request open so a
/// newer query can supersede it without any real-time sleep.
private actor SearchGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}
