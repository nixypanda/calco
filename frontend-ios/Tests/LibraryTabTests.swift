@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class LibraryTabTests: XCTestCase {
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
                customFood: { _, _ in XCTFail("unexpected food request"); throw CancellationError() },
                delete: { _, _ in },
            )
        }
    }

    func testSegmentSwitchPreservesLibraryAndMealsState() async {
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
        XCTAssertEqual(store.state.library.foods, [food])
        XCTAssertEqual(store.state.meals.list.searchText, "porridge")
        XCTAssertEqual(store.state.meals.path.count, 1)
        let mealDetail = store.state.meals.path[0]
        await store.send(.segmentChanged(.foods)) {
            $0.segment = .foods
        }
        XCTAssertEqual(store.state.library.foods, [food])
        XCTAssertEqual(store.state.library.searchText, "oats")
        XCTAssertEqual(store.state.meals.list.searchText, "porridge")
        XCTAssertEqual(store.state.meals.path[0], mealDetail)
    }

    func testSavedFoodForwardsToLibraryAndOnlyFinishedDismissesSheet() async {
        let store = makeStore()
        await store.send(.library(.openCreation(entry: .editor)))
        await store.receive(
            \.library,
            .delegate(.openCreation(
                entry: .editor,
                date: date,
                slot: nil,
                generation: 7,
                presentationID: UUID(0),
            )),
        ) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .editor,
                accountID: "acct-1",
                generation: 7,
                today: self.date,
                logContext: LibraryLogContext(date: self.date, mealSlot: nil),
                presentationID: UUID(0),
            ))
        }
        await store.send(.sheet(.presented(.foodCreation(.delegate(.foodSaved(
            id: "food-1",
            generation: 7,
            presentationID: UUID(0),
        ))))))
        await store.receive(\.library, .foodSaved(id: "food-1"))
        await store.receive(\.library, .refresh) {
            $0.library.loadRequestID = UUID(1)
        }
        await store.receive(
            \.library,
            .loadCompleted(
                requestID: UUID(1),
                context: RequestContext(
                    accountID: "acct-1",
                    generation: 7,
                    presentationID: UUID(0),
                ),
                result: .success([]),
            ),
        ) {
            $0.library.phase = .loaded
        }
        XCTAssertNotNil(store.state.sheet)
        await store.send(.sheet(.presented(.foodCreation(.delegate(.finished(
            generation: 7,
            presentationID: UUID(0),
        )))))) {
            $0.sheet = nil
        }
    }

    func testMealsLoggingDeliversDiaryMutation() async {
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

    func testLibraryCreateEditorStillBuildsFoodCreationSheet() async {
        var state = LibraryTab.State(
            sessionGeneration: 7, accountID: "acct-1", today: date,
            libraryPresentationID: UUID(100), mealsContextID: UUID(101),
        )
        state.library = Library.State(
            accountID: "acct-1", generation: 7,
            logContext: LibraryLogContext(date: date, mealSlot: .dinner), today: date,
        )
        let store = makeStore(initialState: state)
        let presentationID = UUID(0)
        await store.send(.library(.openCustomFoodEditor))
        await store.receive(\.library, .delegate(.openEditor(
            mode: .create,
            date: date,
            slot: .dinner,
            generation: 7,
            presentationID: presentationID,
        ))) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .editor,
                accountID: "acct-1",
                generation: 7,
                today: self.date,
                logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: presentationID,
                editorMode: .create,
            ))
        }
    }

    func testDetailEditNeverPresentsSheetButManualCreateStillDoes() async throws {
        var state = LibraryTab.State(
            sessionGeneration: 7, accountID: "acct-1", today: date,
            libraryPresentationID: UUID(100), mealsContextID: UUID(101),
        )
        state.library.detail = CustomFoodShow.State(
            foodID: "food-1", accountID: "acct-1", generation: 7,
        )
        state.library.detail?.phase = .loaded(LibraryTestFixtures.food(id: "food-1"))
        let store = makeStore(initialState: state)
        let food = LibraryTestFixtures.food(id: "food-1")
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, _, _ in XCTFail("No update"); return "wrong" },
        )
        await store.send(.library(.detail(.delegate(.edit(id: "food-1", generation: 7))))) {
            $0.library.editor = FoodEditor.State(
                mode: .edit(id: "food-1"), accountID: "acct-1", generation: 7, presentationID: UUID(0),
            )
        }
        XCTAssertNil(store.state.sheet)
        await store.send(.library(.editor(.load))) { $0.library.editor?.loadRequestID = UUID(1) }
        try await store.receive(\.library, .editor(.loadCompleted(
            requestID: UUID(1), context: XCTUnwrap(store.state.library.editor?.requestContext),
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: food)),
        ))) {
            $0.library.editor?.loadRequestID = nil
            $0.library.editor?.loadPhase = .loaded
            $0.library.editor?.name = food.name
            $0.library.editor?.defaultQuantity = food.defaultQuantity ?? ""
            $0.library.editor?.defaultUnit = food.defaultUnit ?? ""
            $0.library.editor?.nutrientEditor = .init(
                definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g,
            )
        }
        await store.send(.library(.editor(.nameChanged("Discard")))) {
            $0.library.editor?.name = "Discard"
            $0.library.editor?.isDirty = true
        }
        await store.send(.library(.editor(.discardTapped)))
        await store.receive(\.library, .editor(.delegate(.discarded))) { $0.library.editor = nil }
        XCTAssertNotNil(store.state.library.detail)
        await store.send(.library(.openCustomFoodEditor))
        await store.receive(\.library, .delegate(.openEditor(
            mode: .create, date: date, slot: nil, generation: 7, presentationID: UUID(2),
        ))) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .editor, accountID: "acct-1", generation: 7, today: self.date,
                logContext: LibraryLogContext(date: self.date), presentationID: UUID(2),
            ))
        }
        await store.send(.library(.delegate(.openEditor(
            mode: .edit(id: "food-1"), date: date, slot: nil, generation: 7, presentationID: UUID(9),
        ))))
    }
}
