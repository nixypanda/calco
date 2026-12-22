@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class FoodSearchScannerTests {
    private let code = "0123456789012"
    private let generation: UInt64 = 42

    private func makeStore(
        init state: FoodSearch.State? = nil,
        barcode: @escaping @Sendable (String) async throws -> BarcodeLookup = { barcode in
            throw BarcodeServiceError.notFound(barcode: barcode)
        },
    ) -> TestStore<FoodSearch.State, FoodSearch.Action> {
        TestStore(
            initialState: state ?? FoodSearch.State(
                date: searchDate, mealSlot: .dinner, generation: generation,
            ),
        ) {
            FoodSearch()
        } withDependencies: {
            $0.foodSearchClient = FoodSearchClient(search: { _, _, _ in
                LogItemSearchPage(items: [], nextOffset: nil)
            })
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { _, _, _ in [] },
                categorySuggestions: { _, _ in [] },
            )
            $0.barcodeClient = BarcodeClient(lookup: barcode)
            $0.barcodeCameraClient = BarcodeCameraClient { .ready }
            $0.uuid = .incrementing
            $0.continuousClock = TestClock()
        }
    }

    private func presentedState(
        barcode: BarcodeScan.State,
    ) -> FoodSearch.State {
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: generation)
        state.isScannerPresented = true
        state.barcode = barcode
        return state
    }

    @Test func scanTappedPresentsScannerAndStartsCamera() async {
        let store = makeStore()

        await store.send(.scanTapped) {
            $0.isScannerPresented = true
            $0.barcode = .init(camera: .preparing(sessionID: UUID(0)), sessionGeneration: self.generation)
        }
        await store.receive(\.barcode.cameraPrepared) {
            $0.barcode = .init(camera: .active(sessionID: UUID(0)), sessionGeneration: self.generation)
        }
        await store.finish()
    }

    @Test func scannerHitIsEmittedExactlyOnceAfterDismiss() async throws {
        let hit = try barcodeLookupFixture()
        let store = makeStore(
            init: presentedState(barcode: .init(
                barcodeInput: code,
                lookup: .lookingUp(requestID: UUID(1), barcode: code),
                sessionGeneration: generation,
            )),
            barcode: { _ in hit },
        )
        let route = FoodSearch.Delegate.selectedFood(
            id: "qa-apple",
            date: searchDate,
            mealSlot: .dinner,
            generation: generation,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: "Imported from Open Food Facts",
        )

        await store.send(.barcode(.lookupResponse(requestID: UUID(1), barcode: code, .success(hit)))) {
            $0.barcode = .init(barcodeInput: self.code, sessionGeneration: self.generation)
            $0.pendingScannerRoute = route
            $0.isScannerPresented = false
        }
        await store.send(.scannerDismissed) {
            $0.pendingScannerRoute = nil
        }
        await store.receive(\.delegate, route)

        await store.send(.scannerDismissed)
        await store.send(.barcode(.lookupResponse(requestID: UUID(1), barcode: code, .success(hit))))
        await store.finish()
    }

    @Test func scannerNotFoundManualEntryEmitsAdHocDelegateOnlyAfterDismiss() async {
        let store = makeStore(
            init: presentedState(barcode: .init(
                barcodeInput: code,
                lookup: .notFound(barcode: code),
                sessionGeneration: generation,
            )),
        )
        let route = FoodSearch.Delegate.enterAdHocManually(
            date: searchDate, mealSlot: .dinner, generation: generation,
        )

        await store.send(.barcode(.enterManually)) {
            $0.isScannerPresented = false
            $0.pendingScannerRoute = route
        }
        await store.send(.scannerDismissed) {
            $0.pendingScannerRoute = nil
        }
        await store.receive(\.delegate, route)
        await store.finish()
    }

    @Test func scannerNotFoundCreateWithAIEmitsDelegateOnlyAfterDismiss() async {
        let store = makeStore(
            init: presentedState(barcode: .init(
                barcodeInput: code,
                lookup: .notFound(barcode: code),
                sessionGeneration: generation,
            )),
        )
        let route = FoodSearch.Delegate.createAdHocWithAI(
            date: searchDate, mealSlot: .dinner, generation: generation,
        )

        await store.send(.barcode(.createWithAI)) {
            $0.isScannerPresented = false
            $0.pendingScannerRoute = route
        }
        await store.send(.scannerDismissed) {
            $0.pendingScannerRoute = nil
        }
        await store.receive(\.delegate, route)
        await store.finish()
    }

    @Test func scannerCancelStopsWorkAndEmitsNothing() async {
        let store = makeStore(
            init: presentedState(barcode: .init(
                barcodeInput: code,
                lookup: .lookingUp(requestID: UUID(1), barcode: code),
                sessionGeneration: generation,
            )),
        )

        await store.send(.scannerCloseRequested) {
            $0.isScannerPresented = false
        }
        await store.send(.scannerDismissed) {
            $0.barcode = .init(barcodeInput: self.code, sessionGeneration: self.generation)
        }
        await store.finish()
    }

    @Test func scannerDismissedClearsPresentationWithoutCloseRequest() async {
        let store = makeStore(init: presentedState(barcode: .init(
            barcodeInput: code,
            sessionGeneration: generation,
        )))

        // A system-driven onDismiss can arrive without the binding setter.
        await store.send(.scannerDismissed) {
            $0.isScannerPresented = false
        }
        await store.finish()
    }

    @Test func scanTappedIsIgnoredWhileRouteIsPending() async {
        var state = FoodSearch.State(date: searchDate, mealSlot: .dinner, generation: generation)
        state.pendingScannerRoute = .enterAdHocManually(
            date: searchDate, mealSlot: .dinner, generation: generation,
        )
        let store = makeStore(init: state)

        // The parked route still owns the dismissal; scanning again would
        // reset the child and strand it.
        await store.send(.scanTapped)
        await store.finish()
    }

    @Test func lateLookupResponseAfterDismissIsIgnored() async throws {
        let hit = try barcodeLookupFixture()
        let store = makeStore(
            init: presentedState(barcode: .init(
                barcodeInput: code,
                lookup: .lookingUp(requestID: UUID(1), barcode: code),
                sessionGeneration: generation,
            )),
            barcode: { _ in hit },
        )

        // The close only clears presentation; the child's request is still
        // active until onDismiss stops its work. A matching response in that
        // window must be dropped by the scanner guard, not the child's.
        await store.send(.scannerCloseRequested) {
            $0.isScannerPresented = false
        }
        await store.send(.barcode(.lookupResponse(requestID: UUID(1), barcode: code, .success(hit))))
        await store.send(.scannerDismissed) {
            $0.barcode = .init(barcodeInput: self.code, sessionGeneration: self.generation)
        }
        await store.send(.barcode(.lookupResponse(requestID: UUID(1), barcode: code, .success(hit))))
        await store.finish()
    }

    @Test func scannerPresentationIgnoresAdHocEntryActions() async {
        var state = presentedState(barcode: .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: generation,
        ))
        state.catalog.phase = .idle(query: "", scope: .all, results: [])
        let store = makeStore(init: state)

        await store.send(.adHocCreateWithAITapped)
        await store.send(.adHocEnterManuallyTapped)
        await store.finish()
    }

    @Test func updateContextWhileScannerPresentedClosesAndClearsPending() async {
        var state = presentedState(barcode: .init(
            barcodeInput: code,
            lookup: .notFound(barcode: code),
            sessionGeneration: generation,
        ))
        state.catalog.phase = .idle(query: "oats", scope: .myMeals, results: [])
        state.pendingScannerRoute = .enterAdHocManually(
            date: searchDate, mealSlot: .dinner, generation: generation,
        )
        let store = makeStore(init: state)

        await store.send(.updateContext(date: searchNextDate, mealSlot: .lunch)) {
            $0.isScannerPresented = false
            $0.pendingScannerRoute = nil
            $0.catalog.originDate = searchNextDate
            $0.catalog.originMealSlot = .lunch
            $0.history.contextDate = searchNextDate
            $0.history.contextMealSlot = .lunch
        }
        await store.finish()
    }
}
