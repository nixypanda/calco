@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryTabTests: XCTestCase {
    private let generation: UInt64 = 7
    private let accountID = "acct-1"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 16)

    private func makeStore(
        diary: DiaryDay.State? = nil,
        clock: TestClock<Duration>? = nil,
    ) -> TestStore<DiaryTab.State, DiaryTab.Action> {
        TestStore(
            initialState: DiaryTab.State(
                sessionGeneration: generation,
                accountID: accountID,
                today: today,
                diary: diary,
            ),
        ) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            if let clock {
                $0.continuousClock = clock
            }
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in
                DiaryDaySnapshot(date: date)
            })
        }
    }

    private func diaryLog(id: String = "log-1", amount: String = "150") -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: .breakfast,
            title: "Oats",
            quantity: NutritionQuantity(amount: amount, unit: "g"),
            notes: "original",
        )
    }

    private func loadedDiary(logs: [DiaryLog]) -> DiaryDay.State {
        let snapshot = DiaryDaySnapshot(date: date, logs: logs)
        var entries = DiaryEntries.State(
            date: date,
            today: today,
            sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(date, value: snapshot),
        )
        entries.phase = .loaded(day: snapshot, activity: .settled)
        return DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(
                destinationDate: date,
                today: today,
                sessionGeneration: generation,
            ),
        )
    }

    func testAddFoodLogDismissesSheetPopsToDiaryAndDeliversLog() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .breakfast, date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .addFood(FoodSearch.State(
                date: self.date,
                mealSlot: .breakfast,
                generation: self.generation,
            ))
        }
        let addID: StackElementID = 0
        await store.send(.path(.element(
            id: addID,
            action: .addFood(.delegate(.selectedFood(
                id: "food-1",
                date: date,
                mealSlot: .breakfast,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))),
        ))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .breakfast,
                generation: self.generation,
                accountID: self.accountID,
                presentationID: UUID(0),
            ))
        }
        XCTAssertEqual(store.state.path.count, 1)
        let log = FoodLog(
            id: "log-2",
            logDate: otherDate,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "150", unit: "g"),
            nutrients: [NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "240", unit: "kcal")],
            notes: "oat milk",
        )
        let submission = FoodLogSubmissionSuccess(
            log: log,
            submissionID: "submission-1",
            accountID: accountID,
            foodID: "food-1",
            foodName: "Oats",
            date: otherDate,
            mealSlot: .breakfast,
            logID: "log-2",
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: otherDate,
            slot: .breakfast,
            generation: generation,
            submission: submission,
        )))))) {
            $0.sheet = nil
            $0.path = StackState()
            $0.pendingFoodLogFeedback = log
            $0.pendingFoodLogFeedbackOwnerID = UUID(0)
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: self.generation, logs: [log])
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.otherDate))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.otherDate)
        }
        let diaryLog = CalCoStoreMapping.diaryLog(from: log)
        await store.receive { action in
            if case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: diaryLog,
                replacingID: "log-2",
                onDate: self.otherDate,
            ))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.savedLogOverrides[self.otherDate] = ["log-2": diaryLog]
        }
        XCTAssertEqual(store.state.path.count, 0)
        XCTAssertNil(store.state.sheet)
        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        await store.receive(\.delegate, .foodLogged(log, presentation: .diaryAddFood))
        await store.send(.sheetDidDismiss)
        await store.finish()
    }

    func testBarcodeAdHocChoicesKeepHistoricalAddFoodContext() async throws {
        let date = date
        let generation = generation
        let code = "0012345"
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
        search.barcode = .init(barcodeInput: code, lookup: .notFound(barcode: code), sessionGeneration: generation)
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let pathID = try XCTUnwrap(state.path.ids.last)
        let store = TestStore(initialState: state) { DiaryTab() } withDependencies: { $0.uuid = .incrementing }
        let context = LibraryLogContext(date: date, mealSlot: .breakfast)
        for (id, action, entry) in [
            (UUID(0), BarcodeScan.Action.createWithAI, FoodCreationEntry.assistant(purpose: .adHocLog)),
            (UUID(1), .enterManually, .adHocLog),
        ] {
            let sheet = CustomFoodCreate.State(
                entry: entry, accountID: accountID, generation: generation,
                today: today, logContext: context, presentationID: id,
            )
            await store.send(.path(.element(id: pathID, action: .addFood(.barcode(action))))) {
                $0.sheet = .foodCreation(sheet)
            }
            await store.send(.sheet(.dismiss)) { $0.sheet = nil }
            XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
        }
        let manual = CustomFoodCreate.State(
            entry: .adHocLog, accountID: accountID, generation: generation,
            today: today, logContext: context, presentationID: UUID(2),
        )
        await store.send(.path(.element(id: pathID, action: .addFood(.barcode(.enterManually))))) {
            $0.sheet = .foodCreation(manual)
        }
        let expiry = CustomFoodCreate.Delegate.sessionExpired(generation: generation)
        await store.send(.sheet(.presented(.foodCreation(.adHoc(.delegate(.sessionExpired(generation: generation)))))))
        await store.receive { action in
            guard case let .sheet(.presented(.foodCreation(.delegate(delegate)))) = action else { return false }
            return delegate == expiry
        } assert: { $0.sheet = nil }
        await store.receive(\.delegate, .sessionExpired(selectedDate: today))
        XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
    }

    func testBarcodeAdHocSuccessReturnsToDiaryWithoutPortionFeedback() async throws {
        let date = date
        let generation = generation
        let code = "0012345"
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "", scope: .barcode, results: [])
        search.barcode = .init(barcodeInput: code, lookup: .notFound(barcode: code), sessionGeneration: generation)
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let id = try XCTUnwrap(state.path.ids.last)
        let store = TestStore(initialState: state) { DiaryTab() } withDependencies: { $0.uuid = .incrementing }
        let creation = CustomFoodCreate.State(
            entry: .adHocLog, accountID: accountID, generation: generation, today: today,
            logContext: LibraryLogContext(date: date, mealSlot: .breakfast), presentationID: UUID(0),
        )
        await store.send(.path(.element(id: id, action: .addFood(.barcode(.enterManually))))) {
            $0.sheet = .foodCreation(creation)
        }
        let log = FoodLog(
            id: "server-ad-hoc", logDate: date, mealSlot: .breakfast,
            item: .adHoc(AdHocLogItemSnapshot(name: "Soup")),
            quantity: NutritionQuantity(amount: "250", unit: "g"),
            nutrients: [.init(code: NutrientCodes.energyKcal, amount: "123", unit: "kcal")],
        )
        let event = LibraryLoggedEvent(
            intentID: "one-off", drafts: [], logs: [log], accountID: accountID,
            generation: generation, date: date, slot: .breakfast, presentationID: UUID(0),
        )
        await store.send(.sheet(.presented(.foodCreation(.delegate(.logged(event: event)))))) {
            $0.path.pop(from: id)
        }
        await store.receive(\.applyAuthoritativeMutation, DiaryMutationDelivery(generation: generation, logs: [log]))
        await store.receive(\.diary, .latest(.invalidateCachedSuggestions(generation: generation)))
        await store.receive(\.diary, .diary(.invalidateCachedDay(generation: generation, date: date))) {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(date)
        }
        let row = CalCoStoreMapping.diaryLog(from: log)
        await store.receive(\.diary, .diary(.applySavedLog(
            generation: generation, log: row, replacingID: log.id, onDate: date,
        ))) {
            $0.diary.diary.savedLogOverrides[date] = [log.id: row]
        }
        await store.send(.sheet(.presented(.foodCreation(.delegate(.finished(
            generation: generation, presentationID: UUID(0),
        )))))) { $0.sheet = nil }
        await store.send(.sheetDidDismiss)
    }

    func testFoodLogSessionExpiryClosesSheetAndBubbles() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .breakfast, date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .addFood(FoodSearch.State(
                date: self.date,
                mealSlot: .breakfast,
                generation: self.generation,
            ))
        }
        await store.send(.path(.element(
            id: 0,
            action: .addFood(.delegate(.selectedFood(
                id: "food-1",
                date: date,
                mealSlot: .breakfast,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))),
        ))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .breakfast,
                generation: self.generation,
                accountID: self.accountID,
                presentationID: UUID(0),
            ))
        }

        await store.send(.sheet(.presented(.foodLog(.delegate(.sessionExpired(generation: generation)))))) {
            $0.sheet = nil
        }
        await store.receive(\.delegate, .sessionExpired(selectedDate: today))
        XCTAssertNil(store.state.sheet)
        XCTAssertEqual(store.state.path.count, 1)

        await store.send(.path(.element(
            id: 0,
            action: .addFood(.delegate(.selectedFood(
                id: "food-current",
                date: date,
                mealSlot: .breakfast,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))),
        ))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-current",
                date: self.date,
                slot: .breakfast,
                generation: self.generation,
                accountID: self.accountID,
                presentationID: UUID(1),
            ))
        }
        let staleLog = FoodLog(
            id: "stale-generation-log",
            logDate: date,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-old", name: "Old Apple")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let staleSubmission = FoodLogSubmissionSuccess(
            log: staleLog,
            submissionID: "old-submission",
            accountID: accountID,
            foodID: "food-old",
            foodName: "Old Apple",
            date: date,
            mealSlot: .breakfast,
            logID: staleLog.id,
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: date,
            slot: .breakfast,
            generation: generation - 1,
            submission: staleSubmission,
        ))))))
        XCTAssertNil(store.state.pendingFoodLogFeedback)
        XCTAssertNil(store.state.pendingFoodLogFeedbackOwnerID)
        XCTAssertEqual(store.state.sheet, .foodLog(FoodLogCreate.State(
            foodID: "food-current",
            date: date,
            slot: .breakfast,
            generation: generation,
            accountID: accountID,
            presentationID: UUID(1),
        )))
        XCTAssertTrue(store.state.diary.diary.savedLogOverrides.isEmpty)
        await store.finish()
    }

    func testAddFoodLogHighlightsVisibleRowAndClearsAfterTwoSeconds() async {
        let clock = TestClock()
        let log = FoodLog(
            id: "highlight-log",
            logDate: date,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        var initialState = DiaryTab.State(
            sessionGeneration: generation,
            accountID: accountID,
            today: today,
            diary: loadedDiary(logs: [diaryLog(id: "highlight-log"), diaryLog(id: "second-log")]),
        )
        initialState.pendingFoodLogFeedback = log
        initialState.pendingFoodLogFeedbackOwnerID = UUID(50)
        let store = TestStore(initialState: initialState) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                DiaryDaySnapshot(date: requestedDate)
            })
        }

        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        await store.receive { action in
            guard case .diary(.highlightLog(id: "highlight-log", date: self.date)) = action else { return false }
            return true
        } assert: {
            $0.diary.highlightedLogID = "highlight-log"
            $0.diary.highlightTargetDate = self.date
            $0.diary.highlightRevision = UUID(0)
            $0.diary.highlightTimerArmed = false
        }
        await store.receive(\.delegate, .foodLogged(log, presentation: .diaryAddFood))
        await store.send(.diary(.highlightScrollCompleted(id: "highlight-log", revision: UUID(0)))) {
            $0.diary.highlightTimerArmed = true
        }
        await clock.advance(by: .milliseconds(1999))
        XCTAssertEqual(store.state.diary.highlightedLogID, log.id)
        await clock.advance(by: .milliseconds(1))
        await store.receive { action in
            guard case .diary(.clearHighlight(id: "highlight-log", revision: UUID(0))) = action else {
                return false
            }
            return true
        } assert: {
            $0.diary.highlightedLogID = nil
            $0.diary.highlightTargetDate = nil
            $0.diary.highlightRevision = nil
            $0.diary.highlightTimerArmed = false
        }

        await store.send(.diary(.highlightLog(id: "highlight-log", date: date))) {
            $0.diary.highlightedLogID = "highlight-log"
            $0.diary.highlightTargetDate = self.date
            $0.diary.highlightRevision = UUID(1)
            $0.diary.highlightTimerArmed = false
        }
        await store.send(.diary(.highlightScrollCompleted(id: "highlight-log", revision: UUID(1)))) {
            $0.diary.highlightTimerArmed = true
        }
        await clock.advance(by: .seconds(1))
        await store.send(.diary(.highlightLog(id: "second-log", date: date))) {
            $0.diary.highlightedLogID = "second-log"
            $0.diary.highlightRevision = UUID(2)
            $0.diary.highlightTimerArmed = false
        }
        await store.send(.diary(.highlightScrollCompleted(id: "highlight-log", revision: UUID(1))))
        await store.send(.diary(.highlightScrollCompleted(id: "second-log", revision: UUID(2)))) {
            $0.diary.highlightTimerArmed = true
        }
        await clock.advance(by: .seconds(1))
        XCTAssertEqual(store.state.diary.highlightedLogID, "second-log")
        await clock.advance(by: .seconds(1))
        await store.receive { action in
            guard case .diary(.clearHighlight(id: "second-log", revision: UUID(2))) = action else {
                return false
            }
            return true
        } assert: {
            $0.diary.highlightedLogID = nil
            $0.diary.highlightTargetDate = nil
            $0.diary.highlightRevision = nil
            $0.diary.highlightTimerArmed = false
        }
        await store.finish()
    }

    func testLatestSessionExpiryClearsAndCancelsHighlight() async {
        let clock = TestClock()
        var initialState = loadedDiary(logs: [diaryLog(id: "highlight-log")])
        initialState.highlightedLogID = "highlight-log"
        initialState.highlightTargetDate = date
        initialState.highlightRevision = UUID(20)
        let store = TestStore(initialState: initialState) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.highlightScrollCompleted(id: "highlight-log", revision: UUID(20))) {
            $0.highlightTimerArmed = true
        }
        await store.send(.latest(.delegate(.sessionExpired(destinationDate: date, generation: generation)))) {
            $0.sessionExpiryForwarded = self.generation
            $0.highlightedLogID = nil
            $0.highlightTargetDate = nil
            $0.highlightRevision = nil
            $0.highlightTimerArmed = false
        }
        await store.receive { action in
            guard case .diary(.expireSession) = action else { return false }
            return true
        } assert: {
            $0.diary.cache = $0.diary.cache.reset()
            $0.diary.phase = .sessionExpired(requestDate: self.date)
        }
        await store.receive { action in
            guard case .latest(.expireSession) = action else { return false }
            return true
        } assert: {
            $0.latest.cache = $0.latest.cache.reset()
            $0.latest.phase = .sessionExpired(destinationDate: self.date)
        }
        await store.receive { action in
            guard case let .delegate(.sessionExpired(selectedDate, generation)) = action else { return false }
            return selectedDate == self.date && generation == self.generation
        }

        await clock.advance(by: .seconds(2))
        await store.finish()
    }

    func testDiaryRowEditorUsesCurrentLogAndDeduplicatesTopEditor() async {
        let store = makeStore(diary: loadedDiary(logs: [diaryLog(), diaryLog(id: "log-2")]))
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .logEditor(FoodLogEntry.State(
                log: self.diaryLog(),
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            ))
        }
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: date, generation: generation))))
        XCTAssertEqual(store.state.path.count, 1)
        await store.finish()
    }

    func testDirtyEditorBackDismissesOnlyEditorAndPreservesParentRoute() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .dinner, date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .addFood(FoodSearch.State(
                date: self.date,
                mealSlot: .dinner,
                generation: self.generation,
            ))
        }
        let original = diaryLog()
        await store.send(.path(.push(id: 1, state: .logEditor(FoodLogEntry.State(
            log: original,
            date: date,
            accountID: accountID,
            sessionGeneration: generation,
            presentationID: UUID(0),
        ))))) {
            $0.path[id: 1] = .logEditor(FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            ))
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.amountChanged("275"))))) {
            var editor = FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            )
            editor.amount = "275"
            $0.path[id: 1] = .logEditor(editor)
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.backTapped)))) {
            var editor = FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            )
            editor.amount = "275"
            editor.isDiscardConfirmationPresented = true
            $0.path[id: 1] = .logEditor(editor)
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.discardCancelled)))) {
            var editor = FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            )
            editor.amount = "275"
            $0.path[id: 1] = .logEditor(editor)
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.discardConfirmed))))
        await store.receive { action in
            if case .path(.element(id: 1, action: .logEditor(.delegate(.dismiss)))) = action {
                return true
            }
            return false
        } assert: {
            $0.path[id: 1] = nil
        }
        XCTAssertEqual(store.state.path.count, 1)
        guard case .addFood? = store.state.path[id: 0] else {
            return XCTFail("Discarding the editor should preserve its Add Food parent")
        }
        await store.finish()
    }

    func testEditorSaveAndDeleteDeliverAuthoritativeChanges() async {
        let store = makeStore(diary: loadedDiary(logs: [diaryLog()]))
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: otherDate, generation: generation)))) {
            $0.path[id: 0] = .logEditor(FoodLogEntry.State(
                log: self.diaryLog(),
                date: self.otherDate,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            ))
        }
        let savedLog = diaryLog(amount: "225")
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        await store.send(.path(.element(
            id: 0,
            action: .logEditor(.delegate(.saved(
                presentationID: UUID(0),
                logID: "log-1",
                date: otherDate,
                authoritativeDiaryLog: savedLog,
                notice: notice,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 0] = nil
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .saved(originalID: "log-1", date: self.otherDate, log: savedLog, notice: notice),
            )
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.otherDate))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.otherDate)
        }
        await store.receive { action in
            if case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: savedLog,
                replacingID: "log-1",
                onDate: self.otherDate,
            ))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.savedLogOverrides[self.otherDate] = ["log-1": savedLog]
        }
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: otherDate, generation: generation)))) {
            $0.path[id: 1] = .logEditor(FoodLogEntry.State(
                log: self.diaryLog(),
                date: self.otherDate,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(1),
            ))
        }
        let deleteNotice = DiaryMutationNotice(kind: .deleted, title: "Oats")
        await store.send(.path(.element(
            id: 1,
            action: .logEditor(.delegate(.deleted(
                presentationID: UUID(1),
                logID: "log-1",
                date: otherDate,
                notice: deleteNotice,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 1] = nil
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .deleted(id: "log-1", date: self.otherDate, notice: deleteNotice),
            )
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.otherDate))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.applyDeletedLog(
                generation: self.generation,
                id: "log-1",
                onDate: self.otherDate,
            ))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.savedLogOverrides[self.otherDate] = nil
            $0.diary.diary.deletedIDs[self.otherDate] = ["log-1"]
        }
        await store.finish()
    }

    func testEditorSaveOnVisibleDayWaitsForAuthoritativeReadBeforeNotice() async {
        let held = DiaryTabHeldFetch()
        let original = diaryLog(amount: "150")
        let saved = diaryLog(amount: "200")
        let initialDay = DiaryDaySnapshot(date: date, logs: [original])
        let authoritativeDay = DiaryDaySnapshot(date: date, logs: [saved])
        var diaryEntries = DiaryEntries.State(
            date: date,
            today: date,
            sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
        )
        diaryEntries.phase = .loaded(day: initialDay, activity: .settled)
        let diary = DiaryDay.State(
            diary: diaryEntries,
            latest: DiaryLatest.State(
                destinationDate: date,
                today: date,
                sessionGeneration: generation,
                phase: .idle(destinationDate: date),
            ),
        )
        let presentationID = UUID(0)
        var editor = FoodLogEntry.State(
            log: original,
            date: date,
            accountID: accountID,
            sessionGeneration: generation,
            presentationID: presentationID,
        )
        editor.amount = "200"
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        var initialState = DiaryTab.State(
            sessionGeneration: generation,
            accountID: accountID,
            today: date,
            diary: diary,
        )
        initialState.path.append(.logEditor(editor))
        let store = TestStore(initialState: initialState) {
            DiaryTab()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, expectedGeneration in
                try await held.fetch(requestedDate, expectedGeneration)
            })
        }

        await store.send(.path(.element(
            id: 0,
            action: .logEditor(.delegate(.saved(
                presentationID: presentationID,
                logID: "log-1",
                date: date,
                authoritativeDiaryLog: saved,
                notice: notice,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 0] = nil
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .saved(originalID: "log-1", date: self.date, log: saved, notice: notice),
            )
        }
        await store.receive { action in
            guard case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action else {
                return false
            }
            return true
        }
        await store.receive { action in
            guard case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.date))) = action
            else {
                return false
            }
            return true
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.date)
        }
        await store.receive { action in
            guard case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: saved,
                replacingID: "log-1",
                onDate: self.date,
            ))) = action else { return false }
            return true
        } assert: {
            let updatedDay = DiaryDaySnapshot(date: self.date, logs: [saved])
            $0.diary.diary.savedLogOverrides[self.date] = ["log-1": saved]
            $0.diary.diary.phase = .loaded(day: updatedDay, activity: .settled)
        }
        await store.receive { action in
            guard case .diary(.diary(.queueMutationNotice(
                generation: self.generation,
                date: self.date,
                notice: notice,
            ))) = action else { return false }
            return true
        } assert: {
            $0.diary.diary.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation,
                date: self.date,
                notice: notice,
            )
        }
        await store.receive { action in
            guard case .diary(.diary(.refresh)) = action else { return false }
            return true
        } assert: {
            let updatedDay = DiaryDaySnapshot(date: self.date, logs: [saved])
            var cache = $0.diary.diary.cache.invalidate(self.date)
            guard let (inFlight, token) = cache.request(self.date) else {
                XCTFail("Expected the refresh to issue a fresh token")
                return
            }
            cache = inFlight
            $0.diary.diary.cache = cache
            $0.diary.diary.phase = .loaded(
                day: updatedDay,
                activity: .refreshing(requestDate: self.date, token: token),
            )
            $0.diary.diary.pendingGoalOverride = nil
            $0.diary.diary.pendingPrefsOverride = nil
        }
        await held.waitForEntry()
        let calls = await held.recordedCalls()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].0, date)
        XCTAssertEqual(calls[0].1, generation)
        XCTAssertNil(store.state.diary.diary.mutationNotice)
        XCTAssertNotNil(store.state.diary.diary.pendingMutationNotice)

        guard case let .inFlight(token) = store.state.diary.diary.cache.entry(for: date) else {
            return XCTFail("Expected an in-flight authoritative read")
        }
        await held.release(authoritativeDay)
        await store.receive { action in
            guard case let .diary(.diary(.diaryReceived(
                receivedGeneration,
                receivedDate,
                receivedToken,
                receivedDay,
            ))) = action else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date
                && receivedToken == token
                && receivedDay == authoritativeDay
        } assert: {
            $0.diary.diary.pendingMutationNotice = nil
            $0.diary.diary.completedFetchCount += 1
            $0.diary.diary.savedLogOverrides = [:]
            $0.diary.diary.cache = $0.diary.diary.cache.settling(
                self.date,
                token: token,
                result: .success(authoritativeDay),
            ) ?? $0.diary.diary.cache
            $0.diary.diary.phase = .loaded(day: authoritativeDay, activity: .settled)
        }
        await store.receive { action in
            guard case .diary(.diary(.delegate(.mutationNoticeReady(
                generation: self.generation,
                date: self.date,
                notice: notice,
            )))) = action else { return false }
            return true
        }
        await store.receive { action in
            guard case .diary(.delegate(.mutationNoticeReady(
                generation: self.generation,
                date: self.date,
                notice: notice,
            ))) = action else { return false }
            return true
        }
        await store.receive { action in
            guard case .diary(.diary(.showMutationNotice(
                generation: self.generation,
                date: self.date,
                notice: notice,
            ))) = action else { return false }
            return true
        } assert: {
            $0.diary.diary.mutationNotice = notice
        }
        await store.finish()
        XCTAssertEqual(store.state.diary.diary.visibleDay?.logs.first?.quantity?.amount, "200")
        XCTAssertEqual(store.state.diary.diary.mutationNotice, notice)
    }

    func testOpenNutritionClampsFutureDateAndTodayChangedUpdatesIt() async {
        var diary = loadedDiary(logs: [])
        diary.diary.phase = .loaded(
            day: DiaryDaySnapshot(date: today.addingDays(1)),
            activity: .settled,
        )
        let store = makeStore(diary: diary)
        await store.send(.openNutrition) {
            let id: StackElementID = 0
            $0.path[id: id] = .nutrition(NutritionDetails.State(
                date: self.today.addingDays(1),
                today: self.today,
                sessionGeneration: self.generation,
            ))
        }
        let nutritionID: StackElementID = 0
        XCTAssertEqual(store.state.path[id: nutritionID]?.nutrition?.selectedDate, today)
        let newToday = today.addingDays(2)
        await store.send(.todayChanged(newToday)) {
            $0.today = newToday
        }
        await store.receive { action in
            guard case let .path(.element(id, action)) = action, id == nutritionID else { return false }
            guard case let .nutrition(.todayChanged(date)) = action else { return false }
            return date == newToday
        } assert: {
            $0.path[id: nutritionID] = .nutrition(NutritionDetails.State(
                date: self.today,
                today: newToday,
                sessionGeneration: self.generation,
            ))
        }
        await store.receive { action in
            guard case .diary(.diary(.foregroundRefresh(newToday: self.today.addingDays(2)))) = action else {
                return false
            }
            return true
        } assert: {
            $0.diary.diary.today = newToday
        }
        await store.receive { action in
            if case .diary(.latest(.contextChanged(date: self.today.addingDays(1), today: self.today.addingDays(2)))) =
                action
            {
                return true
            }
            return false
        } assert: {
            let selectedDate = self.today.addingDays(1)
            $0.diary.latest.destinationDate = selectedDate
            $0.diary.latest.today = self.today.addingDays(2)
            $0.diary.latest.phase = .idle(destinationDate: selectedDate)
        }
        await store.finish()
    }

    func testMealsSheetOpenCloseAndLoggedMutation() async {
        let store = makeStore()
        let sheetID = UUID(0)
        store.dependencies.uuid = .constant(sheetID)
        await store.send(.openMeals(date: date, mealSlot: .lunch)) {
            $0.sheet = .meals(MealFlow.State(context: MealsCaptureContext(
                id: sheetID,
                date: self.date,
                mealSlot: .lunch,
                accountID: self.accountID,
                generation: self.generation,
                origin: .sheet,
            )))
        }
        await store.send(.sheet(.presented(.meals(.delegate(.close(
            generation: generation,
            presentationID: sheetID,
        )))))) {
            $0.sheet = nil
        }
        let draft = LogSubmissionDraft(
            item: .product(id: "food-1"),
            date: date,
            mealSlot: .lunch,
            amount: "125",
            unit: "g",
            notes: nil,
            timeZone: "UTC",
        )
        let foodLog = FoodLog(
            id: "log-1",
            logDate: date,
            mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Soup")),
            quantity: NutritionQuantity(amount: "125", unit: "g"),
        )
        await store.send(.openMeals(date: date, mealSlot: .lunch)) {
            $0.sheet = .meals(MealFlow.State(context: MealsCaptureContext(
                id: sheetID,
                date: self.date,
                mealSlot: .lunch,
                accountID: self.accountID,
                generation: self.generation,
                origin: .sheet,
            )))
        }
        let payload = MealsLoggedPayload(
            requestID: UUID(1),
            drafts: [draft],
            context: LibraryLogContext(date: date, mealSlot: .lunch),
            accountID: accountID,
            generation: generation,
            presentationID: sheetID,
            result: .success([foodLog]),
        )
        await store.send(.sheet(.presented(.meals(.delegate(.logged(payload))))))
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                drafts: [draft],
                logs: [foodLog],
            )
        }
        await store.receive {
            guard case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = $0 else {
                return false
            }
            return true
        }
        await store.receive {
            guard case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.date))) = $0 else {
                return false
            }
            return true
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.date)
        }
        let savedDiaryLog = DiaryLog(
            id: "log-1",
            mealSlot: .lunch,
            title: "Soup",
            quantity: NutritionQuantity(amount: "125", unit: "g"),
            itemReference: ItemReference(itemType: .product, id: "food-1"),
            logItem: .product(id: "food-1"),
        )
        await store.receive {
            guard case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: savedDiaryLog,
                replacingID: "log-1",
                onDate: self.date,
            ))) = $0 else { return false }
            return true
        } assert: {
            $0.diary.diary.savedLogOverrides[self.date] = ["log-1": savedDiaryLog]
        }
        await store.finish()
    }

    func testChildSessionExpiryAndOpenSettingsDelegate() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.sessionExpired(selectedDate: date, generation: generation))))
        await store.receive { action in
            guard case let .delegate(.sessionExpired(selectedDate)) = action else { return false }
            return selectedDate == self.date
        }
        await store.send(.openSettingsTapped)
        await store.receive { action in
            if case .delegate(.openSettings) = action {
                return true
            }
            return false
        }
        await store.finish()
    }
}

private actor DiaryTabHeldFetch {
    private struct Entry {
        let date: LocalDiaryDate
        let generation: UInt64
        var continuation: CheckedContinuation<DiaryDaySnapshot, Error>?
    }

    private var entries: [Entry] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fetch(_ date: LocalDiaryDate, _ generation: UInt64) async throws -> DiaryDaySnapshot {
        let index = entries.count
        entries.append(Entry(date: date, generation: generation, continuation: nil))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                entries[index].continuation = continuation
                let pendingWaiters = waiters
                waiters.removeAll()
                pendingWaiters.forEach { $0.resume() }
            }
        } onCancel: {
            Task { await self.cancelEntry(at: index) }
        }
    }

    func waitForEntry() async {
        while entries.isEmpty {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    func release(_ day: DiaryDaySnapshot) {
        guard let index = entries.indices.last(where: { entries[$0].continuation != nil }),
              let continuation = entries[index].continuation
        else {
            XCTFail("No held authoritative fetch to release")
            return
        }
        entries[index].continuation = nil
        continuation.resume(returning: day)
    }

    func recordedCalls() -> [(LocalDiaryDate, UInt64)] {
        entries.map { ($0.date, $0.generation) }
    }

    private func cancelEntry(at index: Int) {
        guard entries.indices.contains(index), let continuation = entries[index].continuation else { return }
        entries[index].continuation = nil
        continuation.resume(throwing: CancellationError())
    }
}
