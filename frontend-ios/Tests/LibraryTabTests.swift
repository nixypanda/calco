@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class LibraryTabTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)

    private func makeStore(
        initialState: LibraryTab.State? = nil,
    ) -> TestStore<LibraryTab.State, LibraryTab.Action> {
        TestStore(
            initialState: initialState ?? LibraryTab.State(
                sessionGeneration: 7,
                accountID: "acct-1",
                today: date,
                libraryPresentationID: UUID(0),
                mealsContextID: UUID(1),
            ),
        ) {
            LibraryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.libraryClient = Library.Client(
                list: { _ in [] },
                customFood: { _, _ in Issue.record("unexpected food request"); throw CancellationError() },
                delete: { _, _ in },
            )
        }
    }

    @Test func segmentSwitchPreservesLibraryAndMealsState() async {
        var state = LibraryTab.State(
            sessionGeneration: 7,
            accountID: "acct-1",
            today: date,
            libraryPresentationID: UUID(0),
            mealsContextID: UUID(1),
        )
        let food = LibraryTestFixtures.food(id: "food-1", name: "Oats")
        state.library.phase = .loaded
        state.library.foods = [food]
        state.library.searchText = "oats"
        state.meals.path.append(.detail(MealShow.State(context: state.meals.context, mealID: "meal-1")))
        let store = makeStore(initialState: state)
        await store.send(.meals(.list(.searchChanged("porridge")))) {
            $0.meals.list.searchText = "porridge"
        }
        await store.send(.segmentChanged(.meals)) {
            $0.segment = .meals
        }
        #expect(store.state.library.foods == [food])
        #expect(store.state.meals.list.searchText == "porridge")
        #expect(store.state.meals.path.count == 1)
        let mealDetail = store.state.meals.path[0]
        await store.send(.segmentChanged(.foods)) {
            $0.segment = .foods
        }
        #expect(store.state.library.foods == [food])
        #expect(store.state.library.searchText == "oats")
        #expect(store.state.meals.list.searchText == "porridge")
        #expect(store.state.meals.path[0] == mealDetail)
    }

    @Test func mealsLoggingDeliversDiaryMutation() async {
        let store = makeStore()
        let payload = MealsLoggedPayload(
            requestID: UUID(3),
            drafts: [LogSubmissionDraft(
                item: .product(id: "food-1"),
                date: date,
                mealSlot: .lunch,
                amount: "1",
                unit: "serving",
                notes: nil,
                timeZone: "UTC",
            )],
            context: LibraryLogContext(date: date, mealSlot: .lunch),
            accountID: "acct-1",
            generation: 7,
            presentationID: UUID(4),
            result: .success([FoodLog(
                id: "log-1",
                logDate: date,
                mealSlot: .lunch,
                item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
                quantity: NutritionQuantity(amount: "1", unit: "serving"),
            )]),
        )
        await store.send(.meals(.delegate(.logged(payload))))
        await store.receive(
            \.delegate,
            .diaryMutated(DiaryMutationDelivery(
                generation: 7,
                drafts: payload.drafts,
                logs: payload.logs,
            )),
        )
    }

    @Test func detailEditAndManualCreateUsePathPages() async throws {
        let store = makeStore()
        let food = LibraryTestFixtures.food(id: "food-1")
        store.dependencies.libraryClient = .init(
            list: { _ in [] }, customFood: { _, _ in food }, delete: { _, _ in },
        )
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in Issue.record("No create"); return "wrong" },
            update: { _, _, _ in Issue.record("No update"); return "wrong" },
        )
        await store.send(.library(.openDetail(id: "food-1"))) {
            $0.library.path[id: 0] = .detail(CustomFoodShow.State(
                foodID: "food-1", accountID: "acct-1", generation: 7, presentationID: UUID(0),
            ))
        }
        await store.send(.library(.path(.element(id: 0, action: .detail(.load))))) {
            $0.library.path[id: 0, case: \.detail]?.loadRequestID = UUID(1)
        }
        await store.receive(\.library, .path(.element(id: 0, action: .detail(.loadCompleted(
            requestID: UUID(1),
            context: RequestContext(accountID: "acct-1", generation: 7, presentationID: UUID(0)),
            result: .success(food),
        ))))) {
            $0.library.path[id: 0, case: \.detail]?.loadRequestID = nil
            $0.library.path[id: 0, case: \.detail]?.phase = .loaded(food)
        }
        await store.send(.library(.path(.element(
            id: 0, action: .detail(.delegate(.edit(id: "food-1", generation: 7))),
        )))) {
            $0.library.path[id: 1] = .editor(FoodEditor.State(
                mode: .edit(id: "food-1"), accountID: "acct-1", generation: 7, presentationID: UUID(2),
            ))
        }
        #expect(store.state.library.path.count == 2)
        await store.send(.library(.path(.element(id: 1, action: .editor(.load))))) {
            $0.library.path[id: 1, case: \.editor]?.loadRequestID = UUID(3)
        }
        try await store.receive(\.library, .path(.element(id: 1, action: .editor(.loadCompleted(
            requestID: UUID(3),
            context: #require(store.state.library.path[id: 1, case: \.editor]?.requestContext),
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: food)),
        ))))) {
            $0.library.path[id: 1, case: \.editor]?.loadRequestID = nil
            $0.library.path[id: 1, case: \.editor]?.loadPhase = .loaded
            $0.library.path[id: 1, case: \.editor]?.name = food.name
            $0.library.path[id: 1, case: \.editor]?.defaultQuantity = food.defaultQuantity ?? ""
            $0.library.path[id: 1, case: \.editor]?.defaultUnit = food.defaultUnit ?? ""
            $0.library.path[id: 1, case: \.editor]?.nutrientEditor = .init(
                definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g,
            )
            let saved = $0.library.path[id: 1, case: \.editor]?.formValues()
            $0.library.path[id: 1, case: \.editor]?.savedValues = saved
        }
        await store.send(.library(.path(.element(id: 1, action: .editor(.nameChanged("Discard")))))) {
            $0.library.path[id: 1, case: \.editor]?.name = "Discard"
            $0.library.path[id: 1, case: \.editor]?.isDirty = true
        }
        await store.send(.library(.path(.element(id: 1, action: .editor(.discardTapped)))))
        await store.receive(\.library, .path(.element(
            id: 1, action: .editor(.delegate(.discarded)),
        ))) {
            $0.library.path[id: 1] = nil
        }
        #expect(store.state.library.path[id: 0, case: \.detail]?.foodID == "food-1")
        await store.send(.library(.openCreation(entry: .editor))) {
            $0.library.path[id: 0] = nil
            $0.library.path[id: 2] = .creation(CustomFoodCreate.State(
                entry: .editor, accountID: "acct-1", generation: 7, today: self.date,
                logContext: LibraryLogContext(date: self.date), presentationID: UUID(4),
            ))
        }
        #expect(store.state.library.path.count == 1)
        #expect(store.state.library.path[id: 2, case: \.creation] != nil)
    }
}
