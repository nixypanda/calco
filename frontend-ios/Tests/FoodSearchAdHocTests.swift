@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class FoodSearchAdHocTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 18)
    private let generation: UInt64 = 42

    private func makeStore(
        state: FoodSearch.State,
    ) -> TestStore<FoodSearch.State, FoodSearch.Action> {
        TestStore(initialState: state) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { _, _ in [] })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: { barcode in
                throw BarcodeServiceError.notFound(barcode: barcode)
            })
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }
    }

    private func makeStore(
        scope: SearchScopeOption,
        date: LocalDiaryDate,
        mealSlot: MealSlot? = .dinner,
        generation: UInt64 = 42,
    ) -> TestStore<FoodSearch.State, FoodSearch.Action> {
        var state = FoodSearch.State(date: date, mealSlot: mealSlot, generation: generation)
        state.catalog.phase = .idle(query: "", scope: scope, results: [])
        return makeStore(state: state)
    }

    func testAdHocCreateWithAITappedEmitsOriginContextInEveryTextScope() async {
        for scope in [SearchScopeOption.all, .history, .custom] {
            let store = makeStore(
                scope: scope, date: otherDate, mealSlot: .lunch, generation: 99,
            )
            let before = store.state
            await store.send(.adHocCreateWithAITapped)
            await store.receive { action in
                guard case let .delegate(.createAdHocWithAI(
                    capturedDate, capturedSlot, capturedGeneration,
                )) = action else { return false }
                return capturedDate == self.otherDate
                    && capturedSlot == .lunch
                    && capturedGeneration == 99
            }
            XCTAssertEqual(store.state, before)
            await store.finish()
        }
    }

    func testAdHocEnterManuallyTappedEmitsOriginContextInEveryTextScope() async {
        for scope in [SearchScopeOption.all, .history, .custom] {
            let store = makeStore(
                scope: scope, date: otherDate, mealSlot: .lunch, generation: 99,
            )
            let before = store.state
            await store.send(.adHocEnterManuallyTapped)
            await store.receive { action in
                guard case let .delegate(.enterAdHocManually(
                    capturedDate, capturedSlot, capturedGeneration,
                )) = action else { return false }
                return capturedDate == self.otherDate
                    && capturedSlot == .lunch
                    && capturedGeneration == 99
            }
            XCTAssertEqual(store.state, before)
            await store.finish()
        }

        let nilSlotStore = makeStore(
            scope: .all, date: otherDate, mealSlot: nil, generation: 99,
        )
        let before = nilSlotStore.state
        await nilSlotStore.send(.adHocEnterManuallyTapped)
        await nilSlotStore.receive { action in
            guard case let .delegate(.enterAdHocManually(
                capturedDate, capturedSlot, capturedGeneration,
            )) = action else { return false }
            return capturedDate == self.otherDate
                && capturedSlot == nil
                && capturedGeneration == 99
        }
        XCTAssertEqual(nilSlotStore.state, before)
        await nilSlotStore.finish()
    }

    func testAdHocEntryActionsIgnoredInBarcodeScope() async {
        let code = "0012345"
        var state = FoodSearch.State(date: date, mealSlot: .dinner, generation: generation)
        state.catalog.phase = .idle(query: "", scope: .barcode, results: [])
        state.barcode = .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: generation,
        )
        let initial = state
        let store = makeStore(state: state)

        await store.send(.adHocCreateWithAITapped)
        await store.send(.adHocEnterManuallyTapped)
        XCTAssertEqual(store.state, initial)
        XCTAssertEqual(store.state.barcode.lookup, .notFound(barcode: code))
        await store.finish()
    }

    func testTakeBarcodeRouteStillEmitsAdHocDelegatesForNotFound() {
        let code = "0012345"
        var state = FoodSearch.State(date: otherDate, mealSlot: .lunch, generation: 99)
        state.catalog.phase = .idle(query: "", scope: .barcode, results: [])
        state.barcode = .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: 99,
        )
        XCTAssertEqual(
            FoodSearch.takeBarcodeRoute(&state, action: .barcode(.createWithAI)),
            .createAdHocWithAI(date: otherDate, mealSlot: .lunch, generation: 99),
        )
        XCTAssertEqual(
            FoodSearch.takeBarcodeRoute(&state, action: .barcode(.enterManually)),
            .enterAdHocManually(date: otherDate, mealSlot: .lunch, generation: 99),
        )

        state.barcode = .init(
            barcodeInput: code,
            lookup: .lookingUp(requestID: UUID(0), barcode: code),
            sessionGeneration: 99,
        )
        XCTAssertNil(FoodSearch.takeBarcodeRoute(&state, action: .barcode(.createWithAI)))
        XCTAssertNil(FoodSearch.takeBarcodeRoute(&state, action: .barcode(.enterManually)))

        state.catalog.phase = .idle(query: "", scope: .all, results: [])
        state.barcode = .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: 99,
        )
        XCTAssertNil(FoodSearch.takeBarcodeRoute(&state, action: .barcode(.createWithAI)))
        XCTAssertNil(FoodSearch.takeBarcodeRoute(&state, action: .barcode(.enterManually)))
    }
}
