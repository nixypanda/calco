@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class FoodSearchAdHocTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 18)
    private let generation: UInt64 = 42

    private func makeStore(
        state: FoodSearch.State,
    ) -> TestStore<FoodSearch.State, FoodSearch.Action> {
        TestStore(initialState: state) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { _, _, _ in
                LogItemSearchPage(items: [], nextOffset: nil)
            })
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

    @Test func adHocCreateWithAITappedEmitsOriginContextInEveryTextScope() async {
        for scope in [SearchScopeOption.all, .history, .myFoods, .myMeals] {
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
            #expect(store.state == before)
            await store.finish()
        }
    }

    @Test func adHocEnterManuallyTappedEmitsOriginContextInEveryTextScope() async {
        for scope in [SearchScopeOption.all, .history, .myFoods, .myMeals] {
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
            #expect(store.state == before)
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
        #expect(nilSlotStore.state == before)
        await nilSlotStore.finish()
    }

    @Test func adHocEntryActionsIgnoredWhileScannerPresented() async {
        let code = "0012345"
        var state = FoodSearch.State(date: date, mealSlot: .dinner, generation: generation)
        state.isScannerPresented = true
        state.barcode = .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: generation,
        )
        let initial = state
        let store = makeStore(state: state)

        await store.send(.adHocCreateWithAITapped)
        await store.send(.adHocEnterManuallyTapped)
        #expect(store.state == initial)
        #expect(store.state.barcode.lookup == .notFound(barcode: code))
        await store.finish()
    }

    @Test func scannerParksAdHocDelegatesUntilDismissed() async {
        let code = "0012345"
        for (action, route) in [
            (
                BarcodeScan.Action.createWithAI,
                FoodSearch.Delegate.createAdHocWithAI(date: otherDate, mealSlot: .lunch, generation: 99),
            ),
            (
                BarcodeScan.Action.enterManually,
                FoodSearch.Delegate.enterAdHocManually(date: otherDate, mealSlot: .lunch, generation: 99),
            ),
        ] {
            var state = FoodSearch.State(date: otherDate, mealSlot: .lunch, generation: 99)
            state.isScannerPresented = true
            state.barcode = .init(
                barcodeInput: code,
                lookup: .notFound(barcode: code),
                sessionGeneration: 99,
            )
            let store = makeStore(state: state)

            await store.send(.barcode(action)) {
                $0.isScannerPresented = false
                $0.pendingScannerRoute = route
            }
            await store.send(.scannerDismissed) {
                $0.pendingScannerRoute = nil
            }
            await store.receive(\.delegate, route)
            await store.finish()
        }
    }

    @Test func scannerWithoutPresentationOrDuringLookupRoutesNothing() async {
        let code = "0012345"
        var state = FoodSearch.State(date: otherDate, mealSlot: .lunch, generation: 99)
        state.isScannerPresented = true
        state.barcode = .init(
            barcodeInput: code,
            lookup: .lookingUp(requestID: UUID(0), barcode: code),
            sessionGeneration: 99,
        )
        let inFlight = makeStore(state: state)
        await inFlight.send(.barcode(.createWithAI))
        await inFlight.send(.barcode(.enterManually))
        await inFlight.finish()

        state.isScannerPresented = false
        state.barcode = .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: 99,
        )
        let dismissed = makeStore(state: state)
        await dismissed.send(.barcode(.createWithAI))
        await dismissed.send(.barcode(.enterManually))
        await dismissed.finish()
    }
}
