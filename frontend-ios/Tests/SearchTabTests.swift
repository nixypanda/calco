@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class SearchTabTests: XCTestCase {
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
