@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class FoodSearchRoutingTests {
    private func makeStore(
        _ state: FoodSearch.State,
        search: @escaping @Sendable (String, SearchScopeOption, Int) async throws -> LogItemSearchPage
            = { _, _, _ in LogItemSearchPage(items: [], nextOffset: nil) },
    ) -> TestStore<FoodSearch.State, FoodSearch.Action> {
        TestStore(initialState: state) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: search)
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { _ in
                throw BarcodeServiceError.notFound(barcode: "")
            })
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }
    }

    private func loadedState(
        results: [LogItemSearchResult] = [mealItem, productItem],
    ) -> FoodSearch.State {
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: 42)
        state.catalog.phase = .loaded(
            requestID: UUID(0),
            query: "",
            scope: .all,
            results: results,
        )
        return state
    }

    @Test func mealSelectionEmitsSelectedMealWithNilQuantityAndName() async {
        let store = makeStore(loadedState())

        await store.send(.selectSearchResult(mealItem)) {
            $0.catalog.selectedResultID = "meal:meal-1"
        }
        #expect(store.state.catalog.selectedResultID == "meal:meal-1")
        await store.receive { action in
            guard case let .delegate(.selectedMeal(id, name, date, mealSlot, quantity, generation)) = action
            else {
                return false
            }
            return id == "meal-1"
                && name == "Chicken Rice Bowl"
                && date == searchDate
                && mealSlot == .dinner
                && quantity == nil
                && generation == 42
        }
        await store.finish()
    }

    @Test func productSelectionStillUsesRawProductID() async {
        let store = makeStore(loadedState())

        await store.send(.selectSearchResult(productItem)) {
            $0.catalog.selectedResultID = "product:food-1"
        }
        await store.receive { action in
            guard case let .delegate(.selectedFood(
                id,
                date,
                mealSlot,
                generation,
                initialQuantity,
                shortcuts,
                lookupNote,
            )) = action
            else {
                return false
            }
            return id == "food-1"
                && date == searchDate
                && mealSlot == .dinner
                && generation == 42
                && initialQuantity == nil
                && shortcuts.isEmpty
                && lookupNote == nil
        }
        await store.finish()
    }

    @Test func mealRecentSelectionEmitsSelectedMealWithNameAndLastQuantity() async {
        let quantity = NutritionQuantity(amount: "1", unit: "bowl")
        let recent = RecentLogItem(
            item: .meal(MealLogItemSnapshot(id: "meal-1", name: "Chicken Rice Bowl")),
            lastUsedDate: searchDate.addingDays(-1),
            mealSlot: .dinner,
            quantity: quantity,
        )
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: 42)
        state.history.recents = .loaded(
            requestID: UUID(0),
            contextDate: searchDate,
            contextMealSlot: .dinner,
            items: [recent],
        )
        let store = makeStore(state)

        await store.send(.selectRecent(item: recent))
        await store.receive { action in
            guard case let .delegate(.selectedMeal(
                id,
                name,
                date,
                mealSlot,
                recentQuantity,
                generation,
            )) = action
            else {
                return false
            }
            return id == "meal-1"
                && name == "Chicken Rice Bowl"
                && date == searchDate
                && mealSlot == .dinner
                && recentQuantity == quantity
                && generation == 42
        }
        await store.finish()
    }

    @Test func appearedInMyFoodsLoadsBrowsePageInsteadOfRecents() async {
        let recentCalls = LockIsolated(0)
        let searchCalls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        let page = searchPage([mealItem, productItem])
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: 42)
        state.catalog.phase = .idle(query: "", scope: .myFoods, results: [])
        let store = TestStore(initialState: state) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { query, scope, offset in
                searchCalls.withValue { $0.append((query, scope, offset)) }
                return page
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in
                    recentCalls.withValue { $0 += 1 }
                    return []
                },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { _ in
                throw BarcodeServiceError.notFound(barcode: "")
            })
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }

        await store.send(.appeared) {
            $0.catalog.phase = .loading(
                requestID: UUID(0),
                query: "",
                scope: .myFoods,
                previousResults: [],
            )
        }
        await store.receive { action in
            guard case let .catalog(.resultReceived(requestID, query, scope, .success(received))) = action
            else {
                return false
            }
            return requestID == UUID(0) && query == "" && scope == .myFoods && received == page
        } assert: {
            $0.catalog.phase = .loaded(
                requestID: UUID(0),
                query: "",
                scope: .myFoods,
                results: [mealItem, productItem],
            )
        }
        #expect(searchCalls.value.map(\.0) == [""])
        #expect(searchCalls.value.map(\.1) == [.myFoods])
        #expect(searchCalls.value.map(\.2) == [0])
        #expect(recentCalls.value == 0)
        await store.finish()
    }

    @Test func appearedInAllLoadsRecentsOnly() async {
        let searchCalls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: 42)
        state.catalog.phase = .idle(query: "", scope: .all, results: [])
        let store = TestStore(initialState: state) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { query, scope, offset in
                searchCalls.withValue { $0.append((query, scope, offset)) }
                return LogItemSearchPage(items: [], nextOffset: nil)
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { _ in
                throw BarcodeServiceError.notFound(barcode: "")
            })
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }

        await store.send(.appeared) {
            $0.history.recents = .loading(
                requestID: UUID(0),
                contextDate: searchDate,
                contextMealSlot: .dinner,
                priorItems: [],
            )
        }
        await store.receive(\.history.recentsResponse) {
            $0.history.recents = .loaded(
                requestID: UUID(0),
                contextDate: searchDate,
                contextMealSlot: .dinner,
                items: [],
            )
        }
        #expect(searchCalls.value.isEmpty)
        await store.finish()
    }

    @Test func categoryChipInAllStillSearches() async {
        let searchCalls = LockIsolated<[(String, SearchScopeOption, Int)]>([])
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: 42)
        state.catalog.phase = .idle(query: "", scope: .all, results: [])
        let page = searchPage([productItem])
        let store = TestStore(initialState: state) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { query, scope, offset in
                searchCalls.withValue { $0.append((query, scope, offset)) }
                return page
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { _ in
                throw BarcodeServiceError.notFound(barcode: "")
            })
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }

        await store.send(.categorySuggestionSelected(CategorySuggestion(value: "Grains", count: 3))) {
            // The chip writes `category:` into the query, then submits it.
            $0.catalog.phase = .loading(
                requestID: UUID(1),
                query: "category:Grains",
                scope: .all,
                previousResults: [],
            )
        }
        await store.receive { action in
            guard case let .catalog(.resultReceived(requestID, query, scope, .success(received))) = action
            else {
                return false
            }
            return requestID == UUID(1) && query == "category:Grains" && scope == .all && received == page
        } assert: {
            $0.catalog.phase = .loaded(
                requestID: UUID(1),
                query: "category:Grains",
                scope: .all,
                results: [productItem],
            )
        }
        #expect(searchCalls.value.map(\.0) == ["category:Grains"])
        #expect(searchCalls.value.map(\.1) == [.all])
        #expect(searchCalls.value.map(\.2) == [0])
        await store.finish()
    }
}
