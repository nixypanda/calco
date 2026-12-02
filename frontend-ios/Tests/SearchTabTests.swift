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

    func testBarcodeFoodCreationSheetFinishesAndDismisses() async {
        let store = makeStore()
        await store.send(.search(.delegate(.createCustomFoodDraft(
            barcode: "0123456789012",
            date: date,
            mealSlot: nil,
            generation: 7,
        )))) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .assistant(purpose: .customFood, barcode: "0123456789012"),
                accountID: "acct-1",
                generation: 7,
                today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: nil),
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
