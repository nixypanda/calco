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

    func testLibraryOpenEditorBuildsFoodCreationSheet() async {
        let store = makeStore()
        let presentationID = UUID(9)
        await store.send(.library(.delegate(.openEditor(
            mode: .edit(id: "food-1"),
            date: date,
            slot: .dinner,
            generation: 7,
            presentationID: presentationID,
        )))) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .editor,
                accountID: "acct-1",
                generation: 7,
                today: self.date,
                logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: presentationID,
                editorMode: .edit(id: "food-1"),
            ))
        }
    }
}
