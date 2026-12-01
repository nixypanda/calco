@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class SearchTabTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    private func makeStore() -> TestStore<SearchTab.State, SearchTab.Action> {
        TestStore(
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
        }
    }

    func testSelectFoodUsesSearchStackAndLoggingKeepsDetail() async {
        let store = makeStore()
        await store.send(.search(.delegate(.selectedFood(
            id: "food-1",
            date: date,
            mealSlot: .dinner,
            generation: 7,
        )))) {
            $0.path.append(.foodDetail(FoodShow.State(
                foodID: "food-1",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(0),
            )))
        }
        let foodID = store.state.path.ids[0]
        await store.send(.path(.element(
            id: foodID,
            action: .foodDetail(.delegate(.logged(
                date: date,
                slot: .dinner,
                generation: 7,
                submission: FoodLogSubmissionSuccess(
                    submissionID: "submission-1",
                    accountID: "acct-1",
                    foodID: "food-1",
                    foodName: "Oats",
                    date: date,
                    mealSlot: .dinner,
                    logID: "log-1",
                    replayed: false,
                ),
            ))),
        )))
        await store.receive { action in
            guard case let .delegate(.diaryMutated(delivery)) = action else { return false }
            return delivery.affectedDates == [self.date]
        }
        XCTAssertEqual(store.state.path.count, 1)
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
