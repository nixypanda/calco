@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class SearchTabTests {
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

    @Test func foodLogSuccessClosesSheetPreservesSearchRefreshesRecentsAndOpensNextSelectionImmediately() async {
        let result = LogItemSearchResult.product(FoodSearchResult(id: "food-1", name: "Oats"), lastUsed: nil)
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        search.catalog.phase = .loaded(
            requestID: UUID(4),
            query: "oats",
            scope: .history,
            results: [result],
        )
        let recentRequests = LockIsolated<[RecentRequest]>([])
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
            $0.continuousClock = TestClock()
            $0.searchHistoryClient = SearchHistoryClient(
                recentItems: { from, endDate, mealSlot in
                    recentRequests.withValue {
                        $0.append(RecentRequest(from: from, endDate: endDate, mealSlot: mealSlot))
                    }
                    return []
                },
                categorySuggestions: { _, _ in [] },
            )
        }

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
                contextMealSlot: .dinner,
                priorItems: [],
            )
        }
        await store.receive { action in
            guard case let .search(.history(.recentsResponse(requestID, contextDate, slot, .success(items)))) =
                action
            else {
                return false
            }
            return requestID == UUID(1) && contextDate == date && slot == .dinner && items.isEmpty
        } assert: {
            $0.search.history.recents = .loaded(
                requestID: UUID(1),
                contextDate: self.date,
                contextMealSlot: .dinner,
                items: [],
            )
        }
        #expect(recentRequests.value == [
            RecentRequest(from: date.addingDays(-30), endDate: date, mealSlot: .dinner),
        ])
        #expect(store.state.search.catalog.query == "oats")
        #expect(store.state.search.catalog.results == [result])
        #expect(store.state.sheet == nil)

        // A new selection opens immediately after the log, with no dismissal step.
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
                presentationID: UUID(2),
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.finish()
    }

    @Test func foodLogSessionExpiryClosesSheetAndStaleLoggedEventIsIgnored() async {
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
        #expect(store.state.sheet == nil)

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
        let staleLog = foodLog()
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
        #expect(store.state.sheet == .foodLog(FoodLogCreate.State(
            foodID: "food-current",
            date: date,
            slot: .dinner,
            generation: 7,
            accountID: "acct-1",
            presentationID: UUID(1),
        )))
        await store.finish()
    }

    @Test func selectingSecondFoodReplacesOpenLogFormWithNewPresentationID() async {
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
        await store.send(.sheet(.presented(.foodLog(.amountChanged("50"))))) {
            var edited = FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(0),
            )
            edited.amount = "50"
            edited.quantityWasEdited = true
            edited.formWasEdited = true
            $0.sheet = .foodLog(edited)
        }
        await store.send(.search(.delegate(.selectedFood(
            id: "food-2",
            date: date,
            mealSlot: .dinner,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        )))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-2",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(1),
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.finish()
    }

    @Test func selectingFoodWhileLogFormIsBusyDoesNothing() async {
        var busyLog = FoodLogCreate.State(
            foodID: "food-1",
            date: date,
            slot: .dinner,
            generation: 7,
            accountID: "acct-1",
            presentationID: UUID(0),
        )
        busyLog.submit = .submitting
        var state = SearchTab.State(
            sessionGeneration: 7,
            accountID: "acct-1",
            today: today,
            search: FoodSearch.State(date: date, mealSlot: .dinner, generation: 7),
        )
        state.sheet = .foodLog(busyLog)
        let store = TestStore(initialState: state) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.search(.delegate(.selectedFood(
            id: "food-2",
            date: date,
            mealSlot: .dinner,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        ))))
        #expect(store.state.sheet == .foodLog(busyLog))
        await store.finish()
    }

    @Test func selectedMealReplacesNonBusyLogForm() async {
        let store = makeStore()
        let portion = NutritionQuantity(amount: "2", unit: "serving")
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
        await store.send(.search(.delegate(.selectedMeal(
            id: "meal-1",
            name: "Chicken Rice Bowl",
            date: date,
            mealSlot: .lunch,
            quantity: portion,
            generation: 7,
        )))) {
            $0.sheet = .meals(MealFlow.State(
                context: MealsCaptureContext(
                    id: UUID(1),
                    date: self.date,
                    mealSlot: .lunch,
                    accountID: "acct-1",
                    generation: 7,
                    origin: .sheet,
                ),
                initialMealID: "meal-1",
                initialPortion: portion,
                initialMealName: "Chicken Rice Bowl",
            ))
        }
        await store.send(.sheet(.presented(.meals(.delegate(.close(
            generation: 7,
            presentationID: UUID(1),
        )))))) {
            $0.sheet = nil
        }
        await store.finish()
    }

    @Test func enterAdHocManuallyReplacesNonBusyLogForm() async {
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
        await store.send(.search(.delegate(.enterAdHocManually(
            date: date,
            mealSlot: .dinner,
            generation: 7,
        )))) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .adHocLog,
                accountID: "acct-1",
                generation: 7,
                today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: UUID(1),
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.finish()
    }

    @Test func enterAdHocManuallyDoesNothingWhileLogFormIsBusy() async {
        var busyLog = FoodLogCreate.State(
            foodID: "food-1",
            date: date,
            slot: .dinner,
            generation: 7,
            accountID: "acct-1",
            presentationID: UUID(0),
        )
        busyLog.submit = .submitting
        var state = SearchTab.State(
            sessionGeneration: 7,
            accountID: "acct-1",
            today: today,
            search: FoodSearch.State(date: date, mealSlot: .dinner, generation: 7),
        )
        state.sheet = .foodLog(busyLog)
        let store = TestStore(initialState: state) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.search(.delegate(.enterAdHocManually(
            date: date,
            mealSlot: .dinner,
            generation: 7,
        ))))
        #expect(store.state.sheet == .foodLog(busyLog))
        await store.finish()
    }

    @Test func createAdHocWithAIDoesNothingWhileLogFormIsBusy() async {
        var busyLog = FoodLogCreate.State(
            foodID: "food-1",
            date: date,
            slot: .dinner,
            generation: 7,
            accountID: "acct-1",
            presentationID: UUID(0),
        )
        busyLog.submit = .submitting
        var state = SearchTab.State(
            sessionGeneration: 7,
            accountID: "acct-1",
            today: today,
            search: FoodSearch.State(date: date, mealSlot: .dinner, generation: 7),
        )
        state.sheet = .foodLog(busyLog)
        let store = TestStore(initialState: state) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.search(.delegate(.createAdHocWithAI(
            date: date,
            mealSlot: .dinner,
            generation: 7,
        ))))
        #expect(store.state.sheet == .foodLog(busyLog))
        await store.finish()
    }

    @Test func adHocDelegateActionsIgnoreStaleGeneration() async {
        let store = makeStore()
        for generation in [UInt64(6), UInt64(8)] {
            await store.send(.search(.delegate(.createAdHocWithAI(
                date: date,
                mealSlot: .dinner,
                generation: generation,
            ))))
            await store.send(.search(.delegate(.enterAdHocManually(
                date: date,
                mealSlot: .dinner,
                generation: generation,
            ))))
        }
        #expect(store.state.sheet == nil)
        await store.finish()
    }

    @Test func selectionOpensImmediatelyAfterLogged() async {
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        // A browse scope keeps this focused on reselection: it does not refresh
        // recents after a log the way All or History do.
        search.catalog.phase = .idle(query: "", scope: .myFoods, results: [])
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
        }
        await store.receive { action in
            guard case let .delegate(.diaryMutated(delivery)) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: 7, logs: [log])
        }
        await store.send(.search(.delegate(.selectedFood(
            id: "food-2",
            date: date,
            mealSlot: .dinner,
            generation: 7,
            initialQuantity: nil,
            shortcuts: [],
            lookupNote: nil,
        )))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-2",
                date: self.date,
                slot: .dinner,
                generation: 7,
                accountID: "acct-1",
                presentationID: UUID(1),
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.finish()
    }

    @Test func recentSelectionPrefillsLastQuantityAndShortcutsWithFallback() async {
        let quantity = NutritionQuantity(amount: "75", unit: "g")
        let hundredGrams = NutritionQuantity(amount: "100", unit: "g")
        let fiftyGrams = NutritionQuantity(amount: "50", unit: "g")
        let withTop = recentProduct(topQuantities: [
            QuantityLogUsage(quantity: hundredGrams, logCount: 8),
            QuantityLogUsage(quantity: fiftyGrams, logCount: 4),
        ])
        let withoutTop = recentProduct(topQuantities: [])
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        search.history.recents = .loaded(
            requestID: UUID(20),
            contextDate: date,
            contextMealSlot: .dinner,
            items: [withTop, withoutTop],
        )
        let store = makeStore(search: search)

        await store.send(.search(.selectRecent(item: withTop)))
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
                presentationID: UUID(0),
                initialQuantity: quantity,
                shortcuts: [hundredGrams, fiftyGrams],
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }

        await store.send(.search(.selectRecent(item: withoutTop)))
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
                presentationID: UUID(1),
                initialQuantity: quantity,
                shortcuts: [quantity],
            ))
        }
        await store.finish()
    }

    @Test func foundBarcodeSelectsProductAndIgnoresLateResponseAfterDismiss() async throws {
        let hit = try barcodeLookupFixture()
        let code = "0123456789012"
        let store = makeStore(search: barcodeSearch())
        store.dependencies.barcodeClient = BarcodeClient { barcode in
            #expect(barcode == code)
            return hit
        }
        store.dependencies.foodLogCreateClient.createLog = { _, _ in
            Issue.record("Lookup and Cancel must not write a log")
            throw CancellationError()
        }
        await store.send(.search(.barcode(.barcodeChanged(code)))) {
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
        }
        await store.send(.search(.barcode(.lookupSubmitted))) {
            $0.search.barcode = .init(
                barcodeInput: code, lookup: .lookingUp(requestID: UUID(0), barcode: code), sessionGeneration: 7,
            )
        }
        await store.receive(\.search.barcode.lookupResponse) {
            $0.search.barcode = .init(barcodeInput: code, sessionGeneration: 7)
            $0.search.pendingScannerRoute = .selectedFood(
                id: "qa-apple", date: self.date, mealSlot: .dinner, generation: 7,
                initialQuantity: nil, shortcuts: [], lookupNote: "Imported from Open Food Facts",
            )
            $0.search.isScannerPresented = false
        }
        #expect(store.state.sheet == nil)
        await store.send(.search(.scannerDismissed)) {
            $0.search.pendingScannerRoute = nil
        }
        await store.receive(\.search.delegate, .selectedFood(
            id: "qa-apple", date: date, mealSlot: .dinner, generation: 7,
            initialQuantity: nil, shortcuts: [], lookupNote: "Imported from Open Food Facts",
        )) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "qa-apple", date: self.date, slot: .dinner, generation: 7,
                accountID: "acct-1", presentationID: UUID(1), lookupNote: "Imported from Open Food Facts",
            ))
        }
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.send(.search(.barcode(.lookupResponse(requestID: UUID(0), barcode: code, .success(hit)))))
        #expect(store.state.sheet == nil)
        #expect(store.state.search.catalog.query == "oats")
        #expect(!store.state.search.isScannerPresented)
        #expect(store.state.search.barcode.barcodeInput == code)
    }

    @Test func selectedMealOpensSheetWithInitialPortionThenCloses() async {
        let store = makeStore()
        let portion = NutritionQuantity(amount: "2", unit: "serving")
        await store.send(.search(.delegate(.selectedMeal(
            id: "meal-1",
            name: "Chicken Rice Bowl",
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
                initialMealName: "Chicken Rice Bowl",
            ))
        }
        await store.send(.sheet(.presented(.meals(.delegate(.close(
            generation: 7,
            presentationID: UUID(0),
        )))))) {
            $0.sheet = nil
        }
        await store.finish()
    }

    @Test func foodCreationSessionExpiryClosesSheetAndBubbles() async {
        var state = SearchTab.State(
            sessionGeneration: 7,
            accountID: "acct-1",
            today: today,
            search: FoodSearch.State(date: date, mealSlot: .dinner, generation: 7),
        )
        state.sheet = .foodCreation(CustomFoodCreate.State(
            entry: .adHocLog,
            accountID: "acct-1",
            generation: 7,
            today: today,
            logContext: LibraryLogContext(date: date, mealSlot: .dinner),
            presentationID: UUID(0),
        ))
        let store = TestStore(initialState: state) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }
        await store.send(.sheet(.presented(.foodCreation(.delegate(.sessionExpired(generation: 7)))))) {
            $0.sheet = nil
        }
        await store.receive(\.delegate, .sessionExpired)
        await store.finish()
    }

    private func barcodeSearch() -> FoodSearch.State {
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        search.catalog.phase = .idle(query: "oats", scope: .all, results: [])
        search.isScannerPresented = true
        return search
    }

    private func notFoundSearch(_ code: String) -> FoodSearch.State {
        var search = barcodeSearch()
        search.barcode = .init(barcodeInput: code, lookup: .notFound(barcode: code), sessionGeneration: 7)
        return search
    }

    @Test func notFoundBarcodeOffersEntriesThenManualLogFinishes() async {
        let code = "0012345"
        let context = LibraryLogContext(date: date, mealSlot: .dinner)

        let aiStore = makeStore(search: notFoundSearch(code))
        await aiStore.send(.search(.barcode(.createWithAI))) {
            $0.search.isScannerPresented = false
            $0.search.pendingScannerRoute = .createAdHocWithAI(
                date: self.date, mealSlot: .dinner, generation: 7,
            )
        }
        await aiStore.send(.search(.scannerDismissed)) {
            $0.search.pendingScannerRoute = nil
        }
        await aiStore.receive(
            \.search.delegate,
            .createAdHocWithAI(date: date, mealSlot: .dinner, generation: 7),
        ) {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .assistant(purpose: .adHocLog), accountID: "acct-1", generation: 7,
                today: self.today, logContext: context, presentationID: UUID(0),
            ))
        }
        await aiStore.send(.sheet(.dismiss)) { $0.sheet = nil }

        let store = makeStore(search: notFoundSearch(code))
        await store.send(.search(.barcode(.enterManually))) {
            $0.search.isScannerPresented = false
            $0.search.pendingScannerRoute = .enterAdHocManually(
                date: self.date, mealSlot: .dinner, generation: 7,
            )
        }
        await store.send(.search(.scannerDismissed)) {
            $0.search.pendingScannerRoute = nil
        }
        let manual = CustomFoodCreate.State(
            entry: .adHocLog, accountID: "acct-1", generation: 7,
            today: today, logContext: context, presentationID: UUID(0),
        )
        await store.receive(
            \.search.delegate,
            .enterAdHocManually(date: date, mealSlot: .dinner, generation: 7),
        ) {
            $0.sheet = .foodCreation(manual)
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
        #expect(store.state.sheet != nil)
        await store.send(.sheet(.presented(.foodCreation(.delegate(.finished(
            generation: 7,
            presentationID: UUID(0),
        )))))) {
            $0.sheet = nil
        }
    }

    @Test func catalogSelectionPresentsLogSheetWithCapturedContext() async {
        let result = LogItemSearchResult.product(FoodSearchResult(id: "food-1", name: "Oats"), lastUsed: nil)
        var search = FoodSearch.State(date: date, mealSlot: .dinner, generation: 7)
        search.catalog.phase = .loaded(
            requestID: UUID(4),
            query: "oats",
            scope: .all,
            results: [result],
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
        }
        store.exhaustivity = .off

        await store.send(.search(.selectSearchResult(result)))
        await store.receive { action in
            guard case let .search(.delegate(.selectedFood(
                id,
                capturedDate,
                mealSlot,
                generation,
                _,
                _,
                _,
            ))) = action
            else {
                return false
            }
            return id == "food-1"
                && capturedDate == self.date
                && mealSlot == .dinner
                && generation == 7
        }
        guard case let .foodLog(foodLog)? = store.state.sheet else {
            Issue.record("Catalog selection must present the log sheet directly: \(store.state.sheet as Any)")
            return
        }
        #expect(foodLog.foodID == "food-1")
        #expect(foodLog.originDate == date)
        #expect(foodLog.originMealSlot == .dinner)
        #expect(foodLog.sessionGeneration == 7)
        #expect(foodLog.accountID == "acct-1")
    }

    @Test func adHocEnterManuallyTappedOpensManualAdHocSheetWithSavingAllowed() async throws {
        let store = makeStore()
        await store.send(.search(.adHocEnterManuallyTapped))
        await store.receive { action in
            guard case let .search(.delegate(.enterAdHocManually(capturedDate, slot, generation))) = action
            else { return false }
            return capturedDate == self.date && slot == .dinner && generation == 7
        } assert: {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .adHocLog,
                accountID: "acct-1",
                generation: 7,
                today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: UUID(0),
            ))
        }
        guard case let .foodCreation(creation)? = store.state.sheet else {
            Issue.record("Manual ad-hoc entry must open the creation sheet.")
            return
        }
        #expect(creation.entry == .adHocLog)
        #expect(creation.logContext == LibraryLogContext(date: date, mealSlot: .dinner))
        #expect(creation.sessionGeneration == 7)
        #expect(creation.accountID == "acct-1")
        #expect(creation.assistant == nil)
        #expect(creation.editor == nil)
        let adHoc = try #require(creation.adHoc)
        #expect(adHoc.allowsSavingFood)
        #expect(adHoc.mode == .logOnly)
        #expect(adHoc.loadPhase == .loading)
        await store.finish()
    }

    @Test func adHocCreateWithAITappedOpensAssistantSheetAndAcceptedDraftAllowsSaving() async throws {
        let store = makeStore()
        await store.send(.search(.adHocCreateWithAITapped))
        await store.receive { action in
            guard case let .search(.delegate(.createAdHocWithAI(capturedDate, slot, generation))) = action
            else { return false }
            return capturedDate == self.date && slot == .dinner && generation == 7
        } assert: {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .assistant(purpose: .adHocLog),
                accountID: "acct-1",
                generation: 7,
                today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: UUID(0),
            ))
        }
        guard case let .foodCreation(opened)? = store.state.sheet else {
            Issue.record("AI ad-hoc entry must open the creation sheet.")
            return
        }
        #expect(opened.entry == .assistant(purpose: .adHocLog))
        #expect(opened.assistant?.assistant.purpose == .adHocLog)
        #expect(opened.adHoc == nil)
        #expect(opened.editor == nil)
        await store.finish()

        let reviewed = try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "Review",
            draft: AssistantFoodDraftPayload(
                name: "Millet",
                categories: ["Breakfast"],
                nutrients: [
                    .init(code: "ENERGY_KCAL", amountPer100g: "350"),
                    .init(code: "PROTEIN_G", amountPer100g: "10"),
                    .init(code: "CARBS_G", amountPer100g: "70"),
                    .init(code: "FAT_G", amountPer100g: "3"),
                ],
                servings: [.init(unit: "portion", gramsPerUnit: "100")],
            ),
            suggestedLog: AssistantSuggestedLog(
                amount: "300", unit: "g", totalWeightGrams: "300",
            ),
            warnings: [],
        )
        var creation = CustomFoodCreate.State(
            entry: .assistant(purpose: .adHocLog),
            accountID: "acct-1",
            generation: 7,
            today: today,
            logContext: LibraryLogContext(date: date, mealSlot: .dinner),
            presentationID: UUID(0),
        )
        creation.assistant = FoodAssistantCreation.State(
            assistant: FoodAssistant.State(
                purpose: .adHocLog,
                sessionGeneration: 7,
                draft: .ready(reviewed, accepted: true),
            ),
        )
        var state = SearchTab.State(sessionGeneration: 7, accountID: "acct-1", today: today)
        state.sheet = .foodCreation(creation)
        let acceptStore = TestStore(initialState: state) {
            SearchTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }
        await acceptStore.send(.sheet(.presented(.foodCreation(.assistant(.delegate(
            .acceptedReviewedDraft(purpose: .adHocLog, sessionGeneration: 7, draft: reviewed),
        )))))) {
            var expected = creation
            expected.adHoc = FoodLogCreateAdHoc.State(
                accountID: "acct-1", generation: 7, today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: .dinner),
                presentationID: UUID(0), assistantDraft: reviewed, allowsSavingFood: true,
            )
            expected.acceptedDraft = reviewed
            expected.isReviewPresented = true
            $0.sheet = .foodCreation(expected)
        }
        guard case let .foodCreation(accepted)? = acceptStore.state.sheet else {
            Issue.record("Accepting the AI ad-hoc draft must keep the creation sheet.")
            return
        }
        #expect(accepted.isReviewPresented)
        let adHoc = try #require(accepted.adHoc)
        #expect(adHoc.allowsSavingFood)
        #expect(adHoc.initialAssistantDraft == reviewed)
        #expect(adHoc.mode == .logOnly)
        #expect(accepted.acceptedDraft == reviewed)
    }

    @Test func recentSelectionPresentsLogSheetWithCapturedQuantity() async {
        let store = makeStore()
        store.exhaustivity = .off

        let quantity = NutritionQuantity(amount: "75", unit: "g")
        let recent = recentProduct(topQuantities: [])
        await store.send(.search(.selectRecent(item: recent)))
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
                && capturedDate == self.date
                && mealSlot == .dinner
                && generation == 7
                && initialQuantity == quantity
                && shortcuts == [quantity]
                && lookupNote == nil
        }
        guard case let .foodLog(foodLog)? = store.state.sheet else {
            Issue.record("Recent selection must present the log sheet directly: \(store.state.sheet as Any)")
            return
        }
        #expect(foodLog.foodID == "food-1")
        #expect(foodLog.originDate == date)
        #expect(foodLog.originMealSlot == .dinner)
        #expect(foodLog.initialQuantity == quantity)
        #expect(foodLog.shortcuts == [quantity])
    }
}
