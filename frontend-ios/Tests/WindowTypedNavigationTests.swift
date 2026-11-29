@testable import CalCo
import ComposableArchitecture
import XCTest

/// Contract tests for the whole-port typed navigation authority owned by
/// `WindowRoot`. Every typed payload must be generation/account guarded and
/// request-identity deduplicated so a stale or wrong-account callback can never
/// navigate or clear a newer presentation.
@MainActor
final class WindowTypedNavigationTests: XCTestCase {
    private let generation = UInt64(7)
    private let accountID = "acct-1"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)

    private func context(
        generation: UInt64? = nil,
        accountID: String? = nil,
        presentationID: UUID,
    ) -> WindowCaptureContext {
        WindowCaptureContext(
            date: date,
            slot: .breakfast,
            accountID: accountID ?? self.accountID,
            generation: generation ?? self.generation,
            origin: .diary,
            presentationID: presentationID,
        )
    }

    private func makeStore() -> TestStore<WindowRoot.State, WindowRoot.Action> {
        TestStore(
            initialState: WindowRoot.State(
                sessionGeneration: generation,
                today: today,
                sessionAccountID: accountID,
            ),
        ) {
            WindowRoot()
        }
    }

    private enum MealsBusyKind: CaseIterable {
        case listQuickAdd
        case detailLogging
        case detailDeleting
        case editorSaving
    }

    private func busySearchState() -> FoodSearch.State {
        var search = FoodSearch.State(
            date: LocalDiaryDate(year: 2026, month: 11, day: 12),
            mealSlot: nil,
            generation: generation,
        )
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Yogurt", brand: nil),
            date: search.originDate,
            mealSlot: .breakfast,
            amount: "1",
            unit: "cup",
            notes: nil,
            timeZone: "UTC",
        )
        search.quickAdd.phase = .submitting(FoodSearchQuickAdd.Request(
            requestID: UUID(),
            itemID: "item-1",
            itemName: "Yogurt",
            originDate: search.originDate,
            mealSlot: .breakfast,
            quantity: NutritionQuantity(amount: "1", unit: "cup"),
            draft: draft,
        ))
        return search
    }

    private func mealsCaptureContext(presentationID: UUID) -> MealsCaptureContext {
        MealsCaptureContext(
            id: presentationID,
            date: date,
            mealSlot: .breakfast,
            accountID: accountID,
            generation: generation,
            origin: .sheet,
        )
    }

    /// Builds a Meals flow with exactly one write in flight. `isWriteInFlight`
    /// is the single authority both the view and the window reducer consult.
    private func mealsState(presentationID: UUID, busy: MealsBusyKind) -> MealFlow.State {
        let capture = mealsCaptureContext(presentationID: presentationID)
        var meals = MealFlow.State(context: capture)
        switch busy {
        case .listQuickAdd:
            meals.list.quickAddState = .submitting(mealID: "meal-1")
        case .detailLogging:
            var detail = MealShow.State(context: capture, mealID: "meal-1")
            detail.logState = .submitting
            meals.path.append(.detail(detail))
        case .detailDeleting:
            var detail = MealShow.State(context: capture, mealID: "meal-1")
            detail.deleteState = .deleting
            meals.path.append(.detail(detail))
        case .editorSaving:
            var editor = MealForm.State(context: capture, mode: .edit(id: "meal-1"))
            editor.saveState = .saving
            meals.path.append(.editor(editor))
        }
        return meals
    }

    /// Same flow after the write settles: the child keeps its screen but is no
    /// longer busy, so the same navigation intents must now be accepted.
    private func settledMealsState(presentationID: UUID, from busy: MealsBusyKind) -> MealFlow.State {
        let capture = mealsCaptureContext(presentationID: presentationID)
        switch busy {
        case .listQuickAdd:
            return MealFlow.State(context: capture)
        case .detailLogging, .detailDeleting:
            var meals = MealFlow.State(context: capture)
            meals.path.append(.detail(MealShow.State(context: capture, mealID: "meal-1")))
            return meals
        case .editorSaving:
            var meals = MealFlow.State(context: capture)
            meals.path.append(.editor(MealForm.State(context: capture, mode: .edit(id: "meal-1"))))
            return meals
        }
    }

    func testPushDestinationAppendsWithCapturedContext() async {
        let store = makeStore()
        let presentationID = UUID()
        let destination = WindowDestination.logEditor(
            id: "log-1",
            context: context(presentationID: presentationID),
        )

        await store.send(.pushDestination(destination)) {
            $0.destinationStack = [destination]
        }
        await store.finish()
    }

    func testPushDestinationRejectsStaleGeneration() async {
        let store = makeStore()
        let destination = WindowDestination.foodDetail(
            id: "food-1",
            context: context(generation: generation - 1, presentationID: UUID()),
        )
        await store.send(.pushDestination(destination))
        await store.finish()
    }

    func testPushDestinationRejectsWrongAccount() async {
        let store = makeStore()
        let destination = WindowDestination.meals(
            context: context(accountID: "acct-2", presentationID: UUID()),
        )
        await store.send(.pushDestination(destination))
        await store.finish()
    }

    func testPushDestinationDedupsPresentationIdentity() async {
        let store = makeStore()
        let presentationID = UUID()
        let destination = WindowDestination.library(
            context: context(presentationID: presentationID),
        )
        await store.send(.pushDestination(destination)) {
            $0.destinationStack = [destination]
        }
        await store.send(.pushDestination(destination))
        await store.finish()
    }

    func testPopAndPopToRoot() async {
        let store = makeStore()
        let first = WindowDestination.library(context: context(presentationID: UUID()))
        let secondID = UUID()
        let second = WindowDestination.meals(context: context(presentationID: secondID))
        await store.send(.pushDestination(first)) {
            $0.destinationStack = [first]
        }
        await store.send(.pushDestination(second)) {
            $0.destinationStack = [first, second]
            if case let .meals(ctx) = second {
                $0.meals = MealFlow.State(
                    context: MealsCaptureContext(
                        id: secondID,
                        date: ctx.date,
                        mealSlot: ctx.slot,
                        accountID: ctx.accountID,
                        generation: ctx.generation,
                        origin: .sheet,
                    ),
                )
            }
        }
        await store.send(.popDestination) {
            $0.destinationStack = [first]
        }
        await store.send(.popDestinationToRoot) {
            $0.destinationStack = []
        }
        await store.finish()
    }

    func testSelectTabResetsDestinationStackAndPresentation() async {
        let store = makeStore()
        let settingsID = UUID()
        store.dependencies.uuid = .constant(settingsID)
        let destination = WindowDestination.library(context: context(presentationID: UUID()))
        let presentation = WindowPresentation.barcode(context: context(presentationID: UUID()))
        await store.send(.pushDestination(destination)) {
            $0.destinationStack = [destination]
        }
        await store.send(.present(presentation)) {
            $0.presentation = presentation
            $0.barcode = BarcodeScan.State(sessionGeneration: self.generation)
        }
        // Settings is a real tab in the restored UX: switching to it creates
        // the one guarded Settings child while clearing the prior stack/sheet.
        await store.send(.selectTab(.account)) {
            $0.selectedTab = .account
            $0.destinationStack = []
            $0.presentation = nil
            $0.barcode = nil
            $0.settings = DiarySettings.State(
                accountID: self.accountID,
                today: self.today,
                timeZone: .current,
                sessionGeneration: self.generation,
                id: settingsID,
                locale: .current,
            )
        }
        await store.finish()
    }

    func testDismissPresentationRequiresMatchingIdentity() async {
        let store = makeStore()
        let presentationID = UUID()
        let presentation = WindowPresentation.quickAdd(
            context: context(presentationID: presentationID),
        )
        await store.send(.present(presentation)) {
            $0.presentation = presentation
        }
        await store.send(.dismissPresentation(expectedPresentationID: UUID()))
        await store.send(.dismissPresentation(expectedPresentationID: presentationID)) {
            $0.presentation = nil
        }
        await store.finish()
    }

    func testPresentRejectsStaleGeneration() async {
        let store = makeStore()
        let presentation = WindowPresentation.assistant(
            context: context(generation: generation + 1, presentationID: UUID()),
        )
        await store.send(.present(presentation))
        await store.finish()
    }

    func testDesiredPrefixDropsMultipleLevelsAndRejectsStaleOrForeignPaths() async {
        let first = WindowDestination.library(context: context(presentationID: UUID()))
        let second = WindowDestination.search(context: context(presentationID: UUID()))
        let third = WindowDestination.logEditor(id: "missing", context: context(presentationID: UUID()))
        let stack = [first, second, third]
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation, today: today, sessionAccountID: accountID,
            destinationStack: stack,
        )) { WindowRoot() }
        await store.send(.requestPathChange(WindowPathChange(tab: .search, expected: stack, desired: [])))
        await store.send(.requestPathChange(WindowPathChange(tab: .diary, expected: stack, desired: [second])))
        let change = WindowPathChange(tab: .diary, expected: stack, desired: [first])
        await store.send(.requestPathChange(change))
        await store.receive(\.applyPathChange, change) { $0.destinationStack = [first] }
        await store.send(.requestPathChange(change))
        let root = WindowPathChange(tab: .diary, expected: [first], desired: [])
        await store.send(.requestPathChange(root))
        await store.receive(\.applyPathChange, root) { $0.destinationStack = [] }
        await store.finish()
    }

    func testMixedLibraryPopDefersEntirePrefixUntilDiscardAndBusyBlocksIt() async {
        let editorContext = context(presentationID: UUID())
        let first = WindowDestination.search(context: context(presentationID: UUID()))
        let editorRoute = WindowDestination.logEditor(id: "log-1", context: editorContext)
        var editor = FoodLogEntry.State(
            log: DiaryLog(id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
                          quantity: NutritionQuantity(amount: "150", unit: "g")),
            date: date, accountID: accountID, sessionGeneration: generation,
            presentationID: editorContext.presentationID,
        )
        editor.amount = "275"
        var initial = WindowRoot.State(
            sessionGeneration: generation, today: today, sessionAccountID: accountID,
            selectedTab: .library, destinationStack: [first, editorRoute], logEditor: editor,
        )
        initial.libraryHubPath = [.foods]
        let change = WindowPathChange(tab: .library, expected: [first, editorRoute], desired: [],
                                      expectedHub: [.foods], desiredHub: [])
        let store = TestStore(initialState: initial) { WindowRoot() }
        await store.send(.requestPathChange(change)) { $0.pendingEditorDiscard = .path(change) }
        await store.send(.cancelEditorDiscard) { $0.pendingEditorDiscard = nil }
        await store.send(.requestPathChange(change)) { $0.pendingEditorDiscard = .path(change) }
        await store.send(.confirmEditorDiscard) { $0.pendingEditorDiscard = nil }
        await store.receive(\.applyPathChange, change) {
            $0.destinationStack = []
            $0.libraryHubPath = []
            $0.logEditor = nil
        }
        await store.finish()
        for phase in [FoodLogEntry.Phase.saving(requestID: UUID()), .deleting(requestID: UUID())] {
            var busy = initial
            busy.logEditor?.phase = phase
            let busyStore = TestStore(initialState: busy) { WindowRoot() }
            await busyStore.send(.requestPathChange(change))
            await busyStore.finish()
        }
    }

    func testLibraryGlobalPopPreservesHubAndSupportsNextRealPush() async {
        let first = WindowDestination.library(context: context(presentationID: UUID()))
        let second = WindowDestination.logEditor(id: "missing", context: context(presentationID: UUID()))
        var initial = WindowRoot.State(
            sessionGeneration: generation, today: today, sessionAccountID: accountID,
            selectedTab: .library, destinationStack: [first, second],
        )
        initial.libraryHubPath = [.foods]
        let store = TestStore(initialState: initial) { WindowRoot() }
        let change = WindowPathChange(tab: .library, expected: [first, second], desired: [],
                                      expectedHub: [.foods], desiredHub: [.foods])
        await store.send(.requestPathChange(change))
        await store.receive(\.applyPathChange, change) { $0.destinationStack = [] }
        await store.send(.pushDestination(first)) { $0.destinationStack = [first] }
        await store.send(.pushDestination(second)) { $0.destinationStack = [first, second] }
        await store.finish()
    }

    // MARK: - Regressions for the current beam's typed-navigation fixes

    func testOpenNutritionYieldsDestinationWithoutDuplicatingOrDroppingReport() async {
        let nutritionID = UUID()
        var nutrition = NutritionDetails.State(
            date: date, today: today, sessionGeneration: generation,
        )
        nutrition.expandedNutrientCodes = ["PROTEIN"]
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            nutrition: nutrition,
        )) {
            WindowRoot()
        } withDependencies: {
            $0.uuid = .constant(nutritionID)
        }

        let destination = WindowDestination.nutrition(
            selectedDate: date,
            today: today,
            generation: generation,
            presentationID: nutritionID,
        )
        await store.send(.openNutrition(selectedDate: date, today: today)) {
            $0.destinationStack = [destination]
        }
        XCTAssertEqual(store.state.destinationStack, [destination])
        XCTAssertEqual(store.state.nutrition?.expandedNutrientCodes, ["PROTEIN"])

        // Reopening the same day must not push a second destination or rebuild
        // the report (expanded guidance survives).
        await store.send(.openNutrition(selectedDate: date, today: today))
        XCTAssertEqual(store.state.destinationStack, [destination])
        XCTAssertEqual(store.state.nutrition?.expandedNutrientCodes, ["PROTEIN"])

        // A different day builds a fresh report AND replaces the existing
        // destination payload in place, including a new request identity. A
        // stale payload would still describe the previous selected day.
        let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 18)
        let replacementID = UUID()
        store.dependencies.uuid = .constant(replacementID)
        let replacement = WindowDestination.nutrition(
            selectedDate: otherDate,
            today: today,
            generation: generation,
            presentationID: replacementID,
        )
        await store.send(.openNutrition(selectedDate: otherDate, today: today)) {
            $0.nutrition = NutritionDetails.State(
                date: otherDate, today: self.today, sessionGeneration: self.generation,
            )
            $0.destinationStack = [replacement]
        }
        XCTAssertEqual(store.state.destinationStack, [replacement])
        XCTAssertEqual(store.state.nutrition?.selectedDate, otherDate)
        guard case let .nutrition(payloadDate, payloadToday, payloadGeneration, payloadID) =
            store.state.destinationStack[0]
        else {
            return XCTFail("Expected the nutrition destination to be replaced in place")
        }
        XCTAssertEqual(payloadDate, otherDate)
        XCTAssertEqual(payloadToday, today)
        XCTAssertEqual(payloadGeneration, generation)
        XCTAssertEqual(payloadID, replacementID)
        XCTAssertNotEqual(payloadID, nutritionID)
        await store.finish()
    }

    func testBusySearchEntryIsRejectedAndKeepsCapturedLoggingDate() async {
        let busySearch = busySearchState()
        let capturedDate = busySearch.originDate
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            search: busySearch,
        )) {
            WindowRoot()
        }

        // The shared Search screen is mid quick-add: neither entry route may
        // navigate or silently rebind the logging date mid-write.
        await store.send(.selectTab(.search))
        XCTAssertEqual(store.state.selectedTab, .diary)
        XCTAssertEqual(store.state.search.originDate, capturedDate)

        let searchContext = context(presentationID: UUID())
        await store.send(.pushDestination(.search(context: searchContext)))
        XCTAssertTrue(store.state.destinationStack.isEmpty)
        XCTAssertEqual(store.state.search.catalog.originDate, capturedDate)
        XCTAssertEqual(store.state.search.history.contextDate, capturedDate)
        XCTAssertEqual(store.state.search.quickAdd.originDate, capturedDate)
        await store.finish()

        // Once the write settles, the same entry binds the selected Diary date.
        var settledSearch = busySearch
        settledSearch.quickAdd.phase = .idle
        let settledStore = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            search: settledSearch,
        )) {
            WindowRoot()
        }
        await settledStore.send(.selectTab(.search)) {
            $0.selectedTab = .search
            $0.search.catalog.originDate = self.today
            $0.search.history.contextDate = self.today
            $0.search.quickAdd.originDate = self.today
        }
        XCTAssertEqual(settledStore.state.search.originDate, today)
        await settledStore.finish()
    }

    func testTodayChangedReachesSettingsAndBlocksSaveWhileKeepingDraft() async {
        let settingsID = UUID()
        let previousDay = LocalDiaryDate(year: 2026, month: 11, day: 18)
        let newDay = LocalDiaryDate(year: 2026, month: 11, day: 20)
        let locale = Locale(identifier: "en_US_POSIX")
        func goalSnapshot(_ day: LocalDiaryDate) -> GoalSnapshot {
            GoalSnapshot(
                requestedDate: day,
                effectiveFrom: nil,
                source: .saved,
                targets: GoalTargets(
                    calorieTarget: 2000, proteinTargetG: 150,
                    carbsTargetG: 200, fatTargetG: 70,
                ),
                exactTargets: GoalTargetsDecimal(
                    calorieTarget: Decimal(2000), proteinTargetG: Decimal(150),
                    carbsTargetG: Decimal(200), fatTargetG: Decimal(70),
                ),
            )
        }
        let baseline = goalSnapshot(previousDay)
        let fresh = goalSnapshot(newDay)
        var settings = DiarySettings.State(
            accountID: accountID,
            today: previousDay,
            timeZone: .current,
            sessionGeneration: generation,
            id: settingsID,
            locale: locale,
        )
        settings.goalPhase = .loaded(baseline)
        settings.goalLoadToken = 1
        settings.loadedGoalTexts = [
            .calories: "2000", .protein: "150", .carbs: "200", .fat: "70",
        ]
        settings.goalTexts[.calories] = "2030"
        settings.goalTexts[.protein] = "150"
        settings.goalTexts[.carbs] = "200"
        settings.goalTexts[.fat] = "70"
        // The Diary is viewing an older day, so the derived foreground refresh
        // is a pure today update with no extra network effect to assert.
        var diary = DiaryDay.State(
            date: LocalDiaryDate(year: 2026, month: 11, day: 17),
            today: previousDay,
            sessionGeneration: generation,
        )
        diary.diary.today = previousDay

        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            diary: diary,
            settings: settings,
        )) {
            WindowRoot()
        } withDependencies: {
            $0.diarySettingsClient = DiarySettings.Client(
                fetchGoal: { _, _ in fresh },
                saveGoal: { _, _ in
                    XCTFail("day change must block the POST")
                    throw DiarySettingsServiceError.unknown
                },
                fetchPreferences: { _ in
                    XCTFail("unexpected preferences fetch")
                    throw DiarySettingsServiceError.unknown
                },
                updatePreferences: { _, _ in
                    XCTFail("unexpected preferences write")
                    throw DiarySettingsServiceError.unknown
                },
            )
        }

        await store.send(.todayChanged(newDay)) {
            $0.today = newDay
        }
        await store.receive { action in
            guard case let .settings(child) = action,
                  case let .todayChanged(received) = child else { return false }
            return received == newDay
        } assert: {
            $0.settings?.today = newDay
        }
        await store.receive { action in
            guard case let .diary(child) = action,
                  case let .diary(inner) = child,
                  case let .foregroundRefresh(received) = inner else { return false }
            return received == newDay
        } assert: {
            $0.diary.diary.today = newDay
        }
        // DiaryDay derives a Latest context change from the same
        // rollover; drain it before driving the Settings save below.
        await store.receive { action in
            guard case let .diary(child) = action,
                  case let .latest(inner) = child,
                  case let .contextChanged(receivedDate, receivedToday) = inner,
                  receivedDate == self.date, receivedToday == newDay else { return false }
            return true
        } assert: {
            $0.diary.latest.today = newDay
        }

        XCTAssertEqual(store.state.settings?.today, newDay)
        XCTAssertEqual(store.state.settings?.goalTexts[.calories], "2030")

        // Saving after the rollover must be gated, not posted.
        await store.send(.settings(.saveGoals)) {
            $0.settings?.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
            $0.settings?.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
            $0.settings?.goalLoadToken = 2
        }
        await store.receive { action in
            guard case let .settings(child) = action,
                  case let .goalReloadedForNewDay(_, token, preserveDraft, result) = child,
                  token == 2, preserveDraft,
                  case .success = result else { return false }
            return true
        } assert: {
            $0.settings?.goalPhase = .loaded(fresh)
        }
        XCTAssertEqual(store.state.settings?.goalTexts[.calories], "2030")
        XCTAssertFalse(store.state.settings?.canSaveGoals ?? true)
        XCTAssertEqual(
            store.state.settings?.goalSave.errorMessage,
            String(localized: "settings.goals.error.dayChanged"),
        )
        await store.finish()
    }

    func testCleanEditorTabAwayClearsOrphanAndReopenUsesCurrentLog() async {
        let staleID = UUID()
        let reopenID = UUID()
        let staleLog = DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
            quantity: NutritionQuantity(amount: "150", unit: "g"),
        )
        let currentLog = DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 400,
            quantity: NutritionQuantity(amount: "200", unit: "g"),
        )
        var diary = DiaryDay.State(
            date: date, today: today, sessionGeneration: generation,
        )
        diary.diary.phase = .loaded(
            day: DiaryDaySnapshot(date: date, logs: [currentLog]), activity: .settled,
        )
        let staleEditor = FoodLogEntry.State(
            log: staleLog,
            date: date,
            accountID: accountID,
            sessionGeneration: generation,
            presentationID: staleID,
        )
        let staleContext = context(presentationID: staleID)
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            diary: diary,
            destinationStack: [.logEditor(id: "log-1", context: staleContext)],
            logEditor: staleEditor,
        )) {
            WindowRoot()
        }

        await store.send(.requestSelectTab(.library))
        await store.receive { action in
            guard case let .selectTab(tab) = action else { return false }
            return tab == .library
        } assert: {
            $0.selectedTab = .library
            $0.destinationStack = []
            $0.logEditor = nil
        }
        XCTAssertNil(store.state.logEditor)

        // The same log reopened after the tab switch is a NEW editor built from
        // the current diary row, not the orphaned 150 g editor.
        let reopenContext = context(presentationID: reopenID)
        await store.send(.pushDestination(.logEditor(id: "log-1", context: reopenContext))) {
            $0.destinationStack = [.logEditor(id: "log-1", context: reopenContext)]
            $0.logEditor = FoodLogEntry.State(
                log: currentLog,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: reopenID,
            )
        }
        XCTAssertEqual(store.state.logEditor?.amount, "200")
        XCTAssertEqual(store.state.logEditor?.presentationID, reopenID)
        await store.finish()
    }

    func testDirtyEditorBackDiscardPopsOnlyEditorAndKeepsParentSearchRoute() async {
        let parentID = UUID()
        let editorID = UUID()
        let parentContext = context(presentationID: parentID)
        let editorContext = context(presentationID: editorID)
        let parentRoute = WindowDestination.search(context: parentContext)
        let editorRoute = WindowDestination.logEditor(id: "log-1", context: editorContext)
        let log = DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats", calories: 300,
            quantity: NutritionQuantity(amount: "150", unit: "g"),
        )
        var editor = FoodLogEntry.State(
            log: log,
            date: date,
            accountID: accountID,
            sessionGeneration: generation,
            presentationID: editorID,
        )
        editor.amount = "275"
        var initial = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            destinationStack: [parentRoute, editorRoute],
            logEditor: editor,
        )
        // Unrelated state must survive an exact one-level Back.
        initial.libraryHubPath = [.foods]
        let store = TestStore(initialState: initial) { WindowRoot() }

        await store.send(.requestPopDestination) {
            $0.pendingEditorDiscard = .popDestination
        }
        XCTAssertEqual(store.state.logEditor?.amount, "275")

        await store.send(.confirmEditorDiscard) {
            $0.pendingEditorDiscard = nil
            $0.logEditor = nil
        }
        await store.receive { action in
            if case .popDestination = action {
                true
            } else {
                false
            }
        } assert: {
            $0.destinationStack = [parentRoute]
        }

        XCTAssertEqual(store.state.destinationStack, [parentRoute])
        guard case let .search(keptContext) = store.state.destinationStack[0] else {
            return XCTFail("Expected the parent Search route to survive the one-level pop")
        }
        XCTAssertEqual(keptContext, parentContext)
        XCTAssertNil(store.state.logEditor)
        XCTAssertEqual(store.state.libraryHubPath, [.foods])
        XCTAssertEqual(store.state.selectedTab, .diary)
        XCTAssertNil(store.state.presentation)
        await store.finish()
    }

    func testSelectedMealPortionSurvivesMealsSheetPresentation() async {
        let presentationID = UUID()
        let quantity = NutritionQuantity(amount: "2", unit: "serving")
        let base = context(presentationID: presentationID)
        let selected = WindowCaptureContext(
            date: base.date,
            slot: base.slot,
            accountID: base.accountID,
            generation: base.generation,
            origin: base.origin,
            presentationID: presentationID,
            initialMealID: "meal-9",
            initialPortion: quantity,
        )
        let presentation = WindowPresentation.meals(context: selected)
        let capture = mealsCaptureContext(presentationID: presentationID)
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
        )) {
            WindowRoot()
        }
        await store.send(.present(presentation)) {
            $0.presentation = presentation
            $0.meals = MealFlow.State(
                context: capture,
                initialMealID: "meal-9",
                initialPortion: quantity,
            )
        }
        guard let first = store.state.meals?.path.first,
              case let .detail(detail) = first
        else {
            return XCTFail("Expected the sheet stack to open on the selected meal detail")
        }
        XCTAssertEqual(detail.mealID, "meal-9")
        XCTAssertEqual(detail.preferredPortion, quantity)
        XCTAssertTrue(store.state.destinationStack.isEmpty)
        await store.finish()

        // A plain Meals entry has no initial detail, so the sheet still opens at
        // the list root and the selected-meal route is not the only entry.
        let plainID = UUID()
        let plain = WindowPresentation.meals(context: context(presentationID: plainID))
        let plainStore = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
        )) {
            WindowRoot()
        }
        await plainStore.send(.present(plain)) {
            $0.presentation = plain
            $0.meals = MealFlow.State(
                context: self.mealsCaptureContext(presentationID: plainID),
            )
        }
        XCTAssertTrue(plainStore.state.meals?.path.isEmpty ?? false)
        await plainStore.finish()
    }

    func testFoodDetailBusyBlocksPopPathAndTabUntilSettled() async {
        let ctx = context(presentationID: UUID())
        let destination = WindowDestination.foodDetail(id: "food-1", context: ctx)
        var detail = FoodShow.State(
            foodID: "food-1",
            date: date,
            slot: .breakfast,
            generation: generation,
            accountID: accountID,
            presentationID: ctx.presentationID,
        )
        detail.submit = .submitting
        let initial = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            destinationStack: [destination],
            foodDetail: detail,
        )
        let store = TestStore(initialState: initial) { WindowRoot() }
        let change = WindowPathChange(tab: .diary, expected: [destination], desired: [])
        await store.send(.requestPopDestination)
        await store.send(.popDestinationToRoot)
        await store.send(.requestPathChange(change))
        await store.send(.requestSelectTab(.library))
        XCTAssertEqual(store.state.destinationStack, [destination])
        XCTAssertEqual(store.state.selectedTab, .diary)
        XCTAssertEqual(store.state.foodDetail?.submit, FoodDetailSubmitState.submitting)
        await store.finish()

        var settledDetail = detail
        settledDetail.submit = .idle
        let settled = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            destinationStack: [destination],
            foodDetail: settledDetail,
        )
        let popStore = TestStore(initialState: settled) { WindowRoot() }
        await popStore.send(.requestPopDestination)
        await popStore.receive { action in
            if case .popDestination = action {
                true
            } else {
                false
            }
        } assert: {
            $0.destinationStack = []
        }
        await popStore.finish()

        let pathStore = TestStore(initialState: settled) { WindowRoot() }
        await pathStore.send(.requestPathChange(change))
        await pathStore.receive { action in
            if case .applyPathChange = action {
                true
            } else {
                false
            }
        } assert: {
            $0.destinationStack = []
            $0.foodDetail = nil
        }
        await pathStore.finish()
    }

    func testMealsWriteInFlightBlocksDismissPopPathTabAndPushForEveryWritePath() async {
        for busy in MealsBusyKind.allCases {
            let presentationID = UUID()
            let ctx = context(presentationID: presentationID)
            let presentation = WindowPresentation.meals(context: ctx)
            let destination = WindowDestination.meals(context: ctx)
            let initial = WindowRoot.State(
                sessionGeneration: generation,
                today: today,
                sessionAccountID: accountID,
                destinationStack: [destination],
                presentation: presentation,
                meals: mealsState(presentationID: presentationID, busy: busy),
            )
            let store = TestStore(initialState: initial) { WindowRoot() }
            let otherContext = context(presentationID: UUID())
            let change = WindowPathChange(tab: .diary, expected: [destination], desired: [])

            await store.send(.requestDismissPresentation(presentationID))
            await store.send(.dismissPresentation(expectedPresentationID: presentationID))
            await store.send(.requestPopDestination)
            await store.send(.popDestinationToRoot)
            await store.send(.requestPathChange(change))
            await store.send(.requestSelectTab(.library))
            await store.send(.pushDestination(.meals(context: otherContext)))
            await store.send(.pushDestination(.mealDetail(id: "meal-2", context: otherContext)))

            XCTAssertEqual(store.state.destinationStack, [destination])
            XCTAssertEqual(store.state.selectedTab, .diary)
            XCTAssertEqual(store.state.presentation, presentation)
            XCTAssertTrue(store.state.meals?.isWriteInFlight ?? false)
            await store.finish()

            let settled = WindowRoot.State(
                sessionGeneration: generation,
                today: today,
                sessionAccountID: accountID,
                destinationStack: [destination],
                presentation: presentation,
                meals: settledMealsState(presentationID: presentationID, from: busy),
            )
            let settledStore = TestStore(initialState: settled) { WindowRoot() }
            await settledStore.send(.requestDismissPresentation(presentationID))
            await settledStore.receive { action in
                guard case let .dismissPresentation(id) = action else { return false }
                return id == presentationID
            } assert: {
                $0.presentation = nil
                $0.meals = nil
            }
            await settledStore.send(.requestPopDestination)
            await settledStore.receive { action in
                if case .popDestination = action {
                    true
                } else {
                    false
                }
            } assert: {
                $0.destinationStack = []
            }
            await settledStore.send(.requestSelectTab(.library))
            await settledStore.receive { action in
                guard case let .selectTab(tab) = action else { return false }
                return tab == .library
            } assert: {
                $0.selectedTab = .library
            }
            await settledStore.finish()

            let pathStore = TestStore(initialState: settled) { WindowRoot() }
            await pathStore.send(.requestPathChange(change))
            await pathStore.receive { action in
                if case .applyPathChange = action {
                    true
                } else {
                    false
                }
            } assert: {
                $0.destinationStack = []
                $0.meals = nil
            }
            await pathStore.finish()
        }
    }

    func testDirtyMealsEditorDoesNotHardBlockSheetDismissal() async {
        let presentationID = UUID()
        let ctx = context(presentationID: presentationID)
        let presentation = WindowPresentation.meals(context: ctx)
        var meals = MealFlow.State(context: mealsCaptureContext(presentationID: presentationID))
        // A dirty editor keeps its own discard confirmation in the view. The
        // window must not turn that into a permanent navigation rejection.
        meals.hasDirtyEditor = true
        XCTAssertFalse(meals.isWriteInFlight)
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            presentation: presentation,
            meals: meals,
        )) {
            WindowRoot()
        }
        await store.send(.requestDismissPresentation(presentationID))
        await store.receive { action in
            guard case let .dismissPresentation(id) = action else { return false }
            return id == presentationID
        } assert: {
            $0.presentation = nil
            $0.meals = nil
        }
        await store.finish()
    }

    // MARK: - Library management Meals hub (single active NavigationStack)

    func testLibraryMealsHubOpenAndBackThroughTypedParentPath() async {
        let store = TestStore(initialState: WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            selectedTab: .library,
        )) {
            WindowRoot()
        }
        let back = WindowPathChange(
            tab: .library,
            expected: [],
            desired: [],
            expectedHub: [.meals],
            desiredHub: [],
        )
        await store.send(.openLibraryHub(.meals)) {
            $0.libraryHubPath = [.meals]
        }
        XCTAssertEqual(store.state.libraryHubPath, [.meals])
        XCTAssertTrue(store.state.destinationStack.isEmpty)

        // The root Back button sends this exact parent path request: it clears
        // only the hub entry and keeps the Meals child stack untouched.
        await store.send(.requestPathChange(back))
        await store.receive(\.applyPathChange, back) {
            $0.libraryHubPath = []
        }
        XCTAssertTrue(store.state.libraryHubPath.isEmpty)
        await store.finish()
    }

    func testLibraryMealsHubBackIsBlockedWhileMealsWriteInFlight() async {
        let presentationID = UUID()
        let busyMeals = mealsState(presentationID: presentationID, busy: .detailLogging)
        XCTAssertTrue(busyMeals.isWriteInFlight)
        var initial = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: accountID,
            selectedTab: .library,
            meals: busyMeals,
        )
        initial.libraryHubPath = [.meals]
        let store = TestStore(initialState: initial) {
            WindowRoot()
        }
        let back = WindowPathChange(
            tab: .library,
            expected: [],
            desired: [],
            expectedHub: [.meals],
            desiredHub: [],
        )
        await store.send(.requestPathChange(back))
        XCTAssertEqual(store.state.libraryHubPath, [.meals])
        XCTAssertTrue(store.state.meals?.isWriteInFlight ?? false)
        await store.finish()
    }
}
