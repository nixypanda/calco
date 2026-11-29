import ComposableArchitecture
import Foundation
import os
import SwiftUI

private let libraryNavigationLogger = Logger(
    subsystem: "dev.calco.CalCo",
    category: "LibraryNavigation",
)

public struct SearchFoodCreationPresentation: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let barcode: String
    public let date: LocalDiaryDate
    public let mealSlot: MealSlot?
    public let generation: UInt64
    public let origin: FoodSearch.NavigationOrigin

    public init(
        id: UUID,
        barcode: String,
        date: LocalDiaryDate,
        mealSlot: MealSlot?,
        generation: UInt64,
        origin: FoodSearch.NavigationOrigin,
    ) {
        self.id = id
        self.barcode = barcode
        self.date = date
        self.mealSlot = mealSlot
        self.generation = generation
        self.origin = origin
    }
}

@Reducer
public struct WindowRoot {
    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public var sessionAccountID: String
        public var serverURL: URL?
        public var today: LocalDiaryDate
        public var nutrition: NutritionDetails.State?
        public var search: FoodSearch.State
        public var diary: DiaryDay.State
        public var searchFoodCreation: SearchFoodCreationPresentation?

        public var selectedTab: WindowTab
        public var destinationStack: [WindowDestination]
        public var libraryHubPath: [LibraryHubDestination] = []
        public var presentation: WindowPresentation?

        public var foodDetail: FoodShow.State?
        public var logEditor: FoodLogEntry.State?
        public var library: Library.State?
        public var meals: MealFlow.State?
        public var settings: DiarySettings.State?
        public var accountSettings: SettingsApiKeys.State?
        public var foodCreation: CustomFoodCreate.State?
        public var barcode: BarcodeScan.State?
        public var assistant: FoodAssistant.State?

        public var pendingSubmissions: [PendingLogSubmission] = []
        public var dismissedSubmissionUpdatedAt: [String: Date] = [:]
        public var pendingBannerDiscard: PendingLogSubmission?
        public var pendingSubmission: PendingLogSubmission? {
            pendingSubmissions.first
        }

        public var pendingEditorDiscard: WindowNavigationIntent?

        /// A dirty Settings form defers a tab switch until the user confirms
        /// discard. Captures the exact target tab and the Settings instance that
        /// prompted it so a stale dismissal cannot switch or clear a newer one.
        public struct PendingSettingsTab: Equatable, Sendable {
            public let targetTab: WindowTab
            public let settingsID: UUID

            public init(targetTab: WindowTab, settingsID: UUID) {
                self.targetTab = targetTab
                self.settingsID = settingsID
            }
        }

        public var pendingSettingsTab: PendingSettingsTab?

        public var pendingSettingsDiscard: PendingSettingsTab? {
            get { pendingSettingsTab }
            set { pendingSettingsTab = newValue }
        }

        public var pendingSettingsTabDiscard: PendingSettingsTab? {
            get { pendingSettingsTab }
            set { pendingSettingsTab = newValue }
        }

        public var pendingSettingsTabIntent: PendingSettingsTab? {
            get { pendingSettingsTab }
            set { pendingSettingsTab = newValue }
        }

        public enum WindowNavigationIntent: Equatable, Sendable {
            case tab(WindowTab)
            case popDestination
            case path(WindowPathChange)
            case dismissPresentation(UUID)
            case openLogEditor(id: String, context: WindowCaptureContext)
        }

        public init(
            sessionGeneration: UInt64,
            today: LocalDiaryDate,
            sessionAccountID: String = "",
            serverURL: URL? = nil,
            nutrition: NutritionDetails.State? = nil,
            search: FoodSearch.State? = nil,
            diary: DiaryDay.State? = nil,
            searchFoodCreation: SearchFoodCreationPresentation? = nil,
            selectedTab: WindowTab = .diary,
            destinationStack: [WindowDestination] = [],
            presentation: WindowPresentation? = nil,
            foodDetail: FoodShow.State? = nil,
            logEditor: FoodLogEntry.State? = nil,
            library: Library.State? = nil,
            meals: MealFlow.State? = nil,
            settings: DiarySettings.State? = nil,
            accountSettings: SettingsApiKeys.State? = nil,
            foodCreation: CustomFoodCreate.State? = nil,
            barcode: BarcodeScan.State? = nil,
            assistant: FoodAssistant.State? = nil,
        ) {
            self.sessionGeneration = sessionGeneration
            self.sessionAccountID = sessionAccountID
            self.serverURL = serverURL
            self.today = today
            self.nutrition = nutrition
            self.search = search ?? FoodSearch.State(
                date: today,
                mealSlot: nil,
                generation: sessionGeneration,
            )
            self.diary = diary ?? DiaryDay.State(
                date: today,
                today: today,
                sessionGeneration: sessionGeneration,
            )
            self.searchFoodCreation = searchFoodCreation
            self.selectedTab = selectedTab
            self.destinationStack = destinationStack
            self.presentation = presentation
            self.foodDetail = foodDetail
            self.logEditor = logEditor
            self.library = library
            self.meals = meals
            self.settings = settings
            self.accountSettings = accountSettings
            self.foodCreation = foodCreation
            self.barcode = barcode
            self.assistant = assistant
        }
    }

    /// Not Equatable: FoodSearch.Action is not Equatable, and a hand-written
    /// `==` cannot represent it without breaking reflexivity. Tests assert receives
    /// through case paths with Equatable delegate payloads, or through predicates.
    public enum Action: Sendable {
        case nutrition(NutritionDetails.Action)
        case search(FoodSearch.Action)
        case diary(DiaryDay.Action)
        case openNutrition(selectedDate: LocalDiaryDate, today: LocalDiaryDate)
        case openMeals(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case closeNutrition
        case todayChanged(LocalDiaryDate)
        case syncSearchContext(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case applySavedGoalWriteback(
            generation: UInt64,
            targets: DiaryGoalTargets,
            effectiveDate: LocalDiaryDate,
        )
        case applySavedPreferencesWriteback(generation: UInt64, prefs: DiaryPrefs)

        case selectTab(WindowTab)
        case signOut
        case pushDestination(WindowDestination)
        case popDestination
        case popDestinationToRoot
        case present(WindowPresentation)
        case dismissPresentation(expectedPresentationID: UUID)

        case foodDetail(FoodShow.Action)
        case logEditor(FoodLogEntry.Action)
        case library(Library.Action)
        case meals(MealFlow.Action)
        case settings(DiarySettings.Action)
        case accountSettings(SettingsApiKeys.Action)
        case foodCreation(CustomFoodCreate.Action)
        case barcode(BarcodeScan.Action)
        case assistant(FoodAssistant.Action)

        case applyAuthoritativeMutation(DiaryMutationDelivery)

        case ensureLibraryChildren

        case refreshPendingSubmissions(accountID: String)
        case dismissPendingBanner
        case requestDiscardPending(PendingLogSubmission)
        case confirmDiscardPending
        case cancelDiscardPending
        case reviewPendingSubmission(PendingLogSubmission)
        case requestSelectTab(WindowTab)
        case requestPopDestination
        case requestPathChange(WindowPathChange)
        case applyPathChange(WindowPathChange)
        case openLibraryHub(LibraryHubDestination)
        case requestDismissPresentation(UUID)
        case confirmEditorDiscard
        case cancelEditorDiscard

        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(selectedDate: LocalDiaryDate, generation: UInt64, reason: SessionUnavailableReason)
        case addFood(slot: MealSlot, date: LocalDiaryDate, generation: UInt64)
        case selectedFood(
            id: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            generation: UInt64,
            origin: FoodSearch.NavigationOrigin,
        )
        case selectedMeal(
            id: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            quantity: NutritionQuantity,
            generation: UInt64,
            origin: FoodSearch.NavigationOrigin,
        )
        case openMeals(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case openLogEditor(id: String, date: LocalDiaryDate, generation: UInt64)
    }

    @Dependency(\.uuid) var uuid
    @Dependency(\.logSubmissionStore) var logSubmissionStore
    @Dependency(\.sessionClient) var sessionClient

    private static func clearAccountSettingsClipboard(_ state: inout State) -> Effect<Action> {
        guard var child = state.accountSettings else { return .none }
        SettingsApiKeys().clearOnDismiss(&child)
        state.accountSettings = child
        return .none
    }

    /// The single owner of the Search *entry* context. Every production route
    /// into the shared Search screen (the `.logFood` presentation from a Diary
    /// Add Food, a `.selectTab(.search)` entry, and the typed
    /// `syncSearchContext` replacement for the retired coordinator handler)
    /// funnels through here, so the logging date/slot always come from one
    /// immutable captured context rather than a stale global root-date copy.
    ///
    /// The capture is bound only once per Search entry: a stale generation or
    /// a still-submitting quick-add child is never silently rebound to a newer
    /// Diary date mid-write. Presented food/meal/log-editor children keep their
    /// own immutable `WindowCaptureContext` and are untouched by this binding.
    private static func bindSearchEntryContext(
        _ state: inout State,
        date: LocalDiaryDate,
        slot: MealSlot?,
        generation: UInt64,
    ) {
        guard generation == state.sessionGeneration,
              !state.search.quickAdd.isBusy else { return }
        state.search.catalog.originDate = date
        state.search.catalog.originMealSlot = slot
        state.search.history.contextDate = date
        state.search.history.contextMealSlot = slot
        state.search.quickAdd.originDate = date
        state.search.quickAdd.originMealSlot = slot
    }

    /// Hard navigation guard for the Meals sheet. Only an in-flight *write*
    /// blocks removal: list quick-add, detail log/delete, and editor save all
    /// still owe a Diary fanout.
    private static func isMealsBusy(_ meals: MealFlow.State?) -> Bool {
        meals?.isWriteInFlight == true
    }

    /// A dirty Meals editor owns its own discard confirmation. The parent must
    /// not dismantle it behind that dialog: reject the navigation and let the
    /// user confirm discard in the editor, then retry. The `path` check keeps a
    /// stale dirty latch from blocking unrelated navigation after the editor
    /// has already left the stack.
    private static func isDirtyMealsEditorMounted(_ meals: MealFlow.State?) -> Bool {
        guard let meals, meals.hasDirtyEditor else { return false }
        for entry in meals.path {
            if case .editor = entry {
                return true
            }
        }
        return false
    }

    private static func isMealsPresentation(_ presentation: WindowPresentation?) -> Bool {
        if case .meals = presentation {
            return true
        }
        return false
    }

    private static func stackContainsMeals(_ destinations: [WindowDestination]) -> Bool {
        destinations.contains { destination in
            switch destination {
            case .meals, .mealDetail, .mealEditor: true
            default: false
            }
        }
    }

    /// True only when the proposed navigation would remove the Meals host:
    /// the Library hub leaves management mode, or a pushed Meals destination
    /// is in the removed suffix. Unrelated pops and tab changes stay allowed.
    private static func navigationDismantlesMeals(
        tabChangeTo tab: WindowTab,
        from state: State,
    ) -> Bool {
        guard tab != state.selectedTab else { return false }
        return isMealsPresentation(state.presentation) || stackContainsMeals(state.destinationStack)
    }

    private static func pathChangeDismantlesMeals(
        _ change: WindowPathChange,
        in _: State,
    ) -> Bool {
        if change.tab == .library,
           change.expectedHub.contains(.meals),
           !change.desiredHub.contains(.meals)
        {
            return true
        }
        let removed = change.expected.dropFirst(change.desired.count)
        return stackContainsMeals(Array(removed))
    }

    private func reduceCore(_ state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .openNutrition(selectedDate, today):
            state.today = today
            let requestedDate = min(selectedDate, today)
            let nutritionIndex = state.destinationStack.firstIndex {
                if case .nutrition = $0 {
                    true
                } else {
                    false
                }
            }

            if let existing = state.nutrition,
               existing.selectedDate == requestedDate,
               existing.today == today
            {
                if nutritionIndex == nil {
                    state.destinationStack.append(.nutrition(
                        selectedDate: requestedDate,
                        today: today,
                        generation: state.sessionGeneration,
                        presentationID: uuid(),
                    ))
                }
                return .none
            }

            // A different day (or today) rebuilds the report. Replace the
            // existing nutrition destination IN PLACE with a payload that
            // describes the new report and carries a fresh request identity;
            // leaving the old payload would replay a stale selected date.
            state.nutrition = NutritionDetails.State(
                date: selectedDate,
                today: today,
                sessionGeneration: state.sessionGeneration,
            )
            let replacement = WindowDestination.nutrition(
                selectedDate: requestedDate,
                today: today,
                generation: state.sessionGeneration,
                presentationID: uuid(),
            )
            if let index = nutritionIndex {
                state.destinationStack[index] = replacement
            } else {
                state.destinationStack.append(replacement)
            }
            return .none

        case .closeNutrition:
            state.nutrition = nil
            return .none

        case .signOut:
            return .run { _ in
                _ = await sessionClient.signOut()
            }

        case let .todayChanged(today):
            state.today = today
            let nutritionEffect: Effect<Action> = state.nutrition != nil
                ? .send(.nutrition(.todayChanged(today)))
                : .none
            let settingsEffect: Effect<Action> = state.settings != nil
                ? .send(.settings(.todayChanged(today)))
                : .none
            // All three are immediate `.send` effects; concatenating gives a
            // deterministic order (Nutrition, Settings, Diary) so a stale
            // child completion cannot overtake the rollover projection.
            return .concatenate(
                nutritionEffect,
                settingsEffect,
                .send(.diary(.diary(.foregroundRefresh(newToday: today)))),
            )

        case let .nutrition(.delegate(.sessionExpired(selectedDate, generation))):
            guard generation == state.sessionGeneration else { return .none }
            state.nutrition = nil
            return .send(.delegate(.sessionExpired(
                selectedDate: selectedDate,
                generation: generation,
                reason: .expired,
            )))

        case let .search(.delegate(.selectedFood(id, date, mealSlot, generation, origin))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.selectedFood(
                id: id,
                date: date,
                mealSlot: mealSlot,
                generation: generation,
                origin: origin,
            )))

        case let .search(.delegate(.selectedMeal(id, date, mealSlot, quantity, generation, origin))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.selectedMeal(
                id: id,
                date: date,
                mealSlot: mealSlot,
                quantity: quantity,
                generation: generation,
                origin: origin,
            )))

        case let .search(.delegate(.createCustomFoodDraft(barcode, date, mealSlot, generation, origin))):
            guard generation == state.sessionGeneration else { return .none }
            guard state.searchFoodCreation == nil, state.presentation == nil else { return .none }
            let presentationID = uuid()
            state.searchFoodCreation = SearchFoodCreationPresentation(
                id: presentationID,
                barcode: barcode,
                date: date,
                mealSlot: mealSlot,
                generation: generation,
                origin: origin,
            )
            state.foodCreation = CustomFoodCreate.State(
                entry: .assistant(purpose: .customFood, barcode: barcode),
                accountID: state.sessionAccountID,
                generation: generation,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: mealSlot),
                presentationID: presentationID,
            )
            state.presentation = .foodCreation(context: WindowCaptureContext(
                date: date,
                slot: mealSlot,
                accountID: state.sessionAccountID,
                generation: generation,
                origin: .search,
                presentationID: presentationID,
            ))
            return .none

        case let .search(.delegate(.sessionExpired(generation))):
            guard generation == state.sessionGeneration else { return .none }
            let selectedDate = state.search.originDate
            state.searchFoodCreation = nil
            return .send(.delegate(.sessionExpired(
                selectedDate: selectedDate,
                generation: generation,
                reason: .expired,
            )))

        case let .diary(.delegate(.sessionExpired(selectedDate, generation))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired(
                selectedDate: selectedDate,
                generation: generation,
                reason: .expired,
            )))

        case let .diary(.delegate(.addFood(slot, date, generation))):
            guard generation == state.sessionGeneration else { return .none }
            guard !state.diary.diary.isSessionExpired else { return .none }
            return .send(.delegate(.addFood(
                slot: slot,
                date: date,
                generation: generation,
            )))

        case let .diary(.delegate(.mutationNoticeReady(generation, date, notice))):
            guard generation == state.sessionGeneration,
                  state.diary.diary.selectedDate == date,
                  !state.diary.diary.isSessionExpired else { return .none }
            return .send(.diary(.diary(.showMutationNotice(
                generation: generation,
                date: date,
                notice: notice,
            ))))

        case let .diary(.delegate(.openLogEditor(id, date, generation))):
            guard generation == state.sessionGeneration else { return .none }
            guard !state.diary.diary.isSessionExpired else { return .none }
            return .send(.delegate(.openLogEditor(
                id: id,
                date: date,
                generation: generation,
            )))

        case let .diary(.delegate(.openMeals(date, mealSlot, generation))):
            guard generation == state.sessionGeneration else { return .none }
            guard !state.diary.diary.isSessionExpired else { return .none }
            return .send(.delegate(.openMeals(
                date: date,
                mealSlot: mealSlot,
                generation: generation,
            )))

        case .diary(.delegate(.copied)):
            return .none

        case let .search(.delegate(.diaryChanged(_, generation))):
            // Diary refresh is owned by the handler that already performed the
            // mutation; forwarding or refreshing here would double work.
            guard generation == state.sessionGeneration else { return .none }
            return .none

        case let .search(.delegate(.diaryMutated(drafts, logs, generation))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.applyAuthoritativeMutation(
                DiaryMutationDelivery(
                    generation: generation,
                    drafts: drafts,
                    logs: logs,
                ),
            ))

        case let .syncSearchContext(date, mealSlot, generation):
            Self.bindSearchEntryContext(
                &state,
                date: date,
                slot: mealSlot,
                generation: generation,
            )
            return .none

        case let .applySavedGoalWriteback(generation, targets, effectiveDate):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.diary(.diary(.applySavedGoal(
                generation: generation,
                targets: targets,
                effectiveDate: effectiveDate,
            ))))

        case let .applySavedPreferencesWriteback(generation, prefs):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.diary(.diary(.applySavedPreferences(
                generation: generation,
                prefs: prefs,
            ))))

        case let .selectTab(tab):
            guard tab != state.selectedTab else { return .none }
            if state.foodDetail?.isBusy == true || Self.isMealsBusy(state.meals) {
                return .none
            }
            if Self.isDirtyMealsEditorMounted(state.meals),
               Self.navigationDismantlesMeals(tabChangeTo: tab, from: state)
            {
                return .none
            }
            if tab == .search, state.search.quickAdd.isBusy {
                return .none
            }
            state.pendingSettingsTab = nil
            let clear = Self.clearAccountSettingsClipboard(&state)
            state.selectedTab = tab
            state.destinationStack = []
            state.presentation = nil
            state.barcode = nil
            state.assistant = nil
            state.foodCreation = nil
            state.logEditor = nil
            if tab == .account, state.settings == nil {
                state.settings = DiarySettings.State(
                    accountID: state.sessionAccountID,
                    today: state.today,
                    timeZone: .current,
                    sessionGeneration: state.sessionGeneration,
                    id: uuid(),
                    locale: .current,
                )
            }
            if tab == .search {
                let selectedDate = state.diary.diary.selectedDate
                let generation = state.sessionGeneration
                Self.bindSearchEntryContext(
                    &state,
                    date: selectedDate,
                    slot: nil,
                    generation: generation,
                )
            }
            return clear

        case let .openMeals(date, mealSlot, generation):
            guard generation == state.sessionGeneration else { return .none }
            guard !state.diary.diary.isSessionExpired else { return .none }
            let context = WindowCaptureContext(
                date: date,
                slot: mealSlot,
                accountID: state.sessionAccountID,
                generation: generation,
                origin: .diary,
                presentationID: uuid(),
            )
            return .send(.present(.meals(context: context)))

        case let .pushDestination(destination):
            guard destination.generation == state.sessionGeneration else { return .none }
            if !state.sessionAccountID.isEmpty, let accountID = destination.accountID {
                guard accountID == state.sessionAccountID else { return .none }
            }
            guard !state.destinationStack.contains(where: { $0.id == destination.id }) else {
                return .none
            }
            if case .search = destination, state.search.quickAdd.isBusy {
                return .none
            }
            if case .foodDetail = destination, state.foodDetail?.isBusy == true {
                return .none
            }
            if case .meals = destination, Self.isMealsBusy(state.meals) {
                return .none
            }
            if case .mealDetail = destination, Self.isMealsBusy(state.meals) {
                return .none
            }
            if case let .logEditor(id, context) = destination,
               let active = state.logEditor
            {
                if active.logID == id || active.presentationID == context.presentationID {
                    return .none
                }
                if active.isBusy {
                    return .none
                }
                if active.hasUnsavedChanges {
                    state.pendingEditorDiscard = .openLogEditor(id: id, context: context)
                    return .none
                }
            }
            // A fresh contextual Search entry (Diary Add Food) must start
            // with a clean catalog query so the recents/history quick-add
            // chips render. The clear goes through the existing child
            // reducer on the NEW route only — never through
            // bindSearchEntryContext (which .selectTab(.search) also uses,
            // so a full tab must keep its last query/scope) and never on
            // a returning FoodDetail or an in-flight quick-add write.
            var clearFreshSearchQuery = false
            switch destination {
            case let .foodDetail(id, context):
                state.foodDetail = FoodShow.State(
                    foodID: id,
                    date: context.date,
                    slot: context.slot,
                    generation: context.generation,
                    accountID: context.accountID,
                    presentationID: context.presentationID,
                )
            case let .meals(context):
                state.meals = MealFlow.State(
                    context: MealsCaptureContext(
                        id: context.presentationID,
                        date: context.date,
                        mealSlot: context.slot,
                        accountID: context.accountID,
                        generation: context.generation,
                        origin: .sheet,
                    ),
                )
            case let .search(context):
                Self.bindSearchEntryContext(
                    &state,
                    date: context.date,
                    slot: context.slot,
                    generation: context.generation,
                )
                if !state.search.quickAdd.isBusy {
                    clearFreshSearchQuery = true
                }
            case .library:
                break
            case let .settings(context):
                state.settings = DiarySettings.State(
                    accountID: context.accountID,
                    today: state.today,
                    timeZone: .current,
                    sessionGeneration: context.generation,
                    id: context.presentationID,
                    locale: .current,
                )
            case let .accountSettings(accountID, generation, _, _):
                state.accountSettings = SettingsApiKeys.State(
                    accountID: accountID,
                    generation: generation,
                )
            case let .mealDetail(id, context):
                state.meals = MealFlow.State(
                    context: MealsCaptureContext(
                        id: context.presentationID,
                        date: context.date,
                        mealSlot: context.slot,
                        accountID: context.accountID,
                        generation: context.generation,
                        origin: .sheet,
                    ),
                    initialMealID: id,
                    initialPortion: context.initialPortion,
                )
            case let .logEditor(id, context):
                if let day = state.diary.diary.visibleDay,
                   let log = day.logs.first(where: { $0.id == id })
                {
                    state.logEditor = FoodLogEntry.State(
                        log: log,
                        date: context.date,
                        accountID: context.accountID,
                        sessionGeneration: context.generation,
                        presentationID: context.presentationID,
                    )
                }
            case .mealEditor, .nutrition:
                break
            }
            state.destinationStack.append(destination)
            return clearFreshSearchQuery ? .send(.search(.clearQuery)) : .none

        case .popDestination:
            guard !state.destinationStack.isEmpty else { return .none }
            if let last = state.destinationStack.last {
                switch last {
                case .foodDetail:
                    if state.foodDetail?.isBusy == true {
                        return .none
                    }
                case .meals, .mealDetail, .mealEditor:
                    if Self.isMealsBusy(state.meals) || Self.isDirtyMealsEditorMounted(state.meals) {
                        return .none
                    }
                default:
                    break
                }
            }
            state.destinationStack.removeLast()
            return .none

        case .popDestinationToRoot:
            if state.foodDetail?.isBusy == true || Self.isMealsBusy(state.meals) {
                return .none
            }
            if Self.isDirtyMealsEditorMounted(state.meals),
               Self.stackContainsMeals(state.destinationStack)
            {
                return .none
            }
            state.destinationStack = []
            return .none

        case let .openLibraryHub(destination):
            switch destination {
            case .foods:
                libraryNavigationLogger.notice("openLibraryHub action entered foods")
            case .meals:
                libraryNavigationLogger.notice("openLibraryHub action entered meals")
            }
            guard state.selectedTab == .library else {
                libraryNavigationLogger.notice("openLibraryHub rejected wrongTab")
                return .none
            }
            guard state.destinationStack.isEmpty else {
                libraryNavigationLogger.notice("openLibraryHub rejected nonEmptyStack")
                return .none
            }
            guard state.libraryHubPath.isEmpty else {
                libraryNavigationLogger.notice("openLibraryHub rejected nonEmptyHub")
                return .none
            }
            state.libraryHubPath = [destination]
            libraryNavigationLogger.notice("openLibraryHub applied")
            return .none

        case let .requestPathChange(change):
            guard Self.isValidPathChange(change, in: state) else { return .none }
            if state.foodDetail?.isBusy == true || Self.isMealsBusy(state.meals) {
                return .none
            }
            if Self.isDirtyMealsEditorMounted(state.meals),
               Self.pathChangeDismantlesMeals(change, in: state)
            {
                return .none
            }
            if let editor = state.logEditor {
                if editor.isBusy {
                    return .none
                }
                if editor.hasUnsavedChanges {
                    if state.pendingEditorDiscard == nil {
                        state.pendingEditorDiscard = .path(change)
                    }
                    return .none
                }
            }
            return .send(.applyPathChange(change))

        case let .applyPathChange(change):
            guard Self.isValidPathChange(change, in: state) else { return .none }
            if Self.isDirtyMealsEditorMounted(state.meals),
               Self.pathChangeDismantlesMeals(change, in: state)
            {
                return .none
            }
            let removed = state.destinationStack.dropFirst(change.desired.count)
            for destination in removed {
                switch destination {
                case .foodDetail:
                    if state.foodDetail?.isBusy == true {
                        return .none
                    }
                case .meals, .mealDetail, .mealEditor:
                    if Self.isMealsBusy(state.meals) {
                        return .none
                    }
                default:
                    break
                }
            }
            var clear: Effect<Action> = .none
            for destination in removed.reversed() {
                switch destination {
                case .accountSettings:
                    clear = Self.clearAccountSettingsClipboard(&state)
                    state.accountSettings = nil
                case .logEditor: state.logEditor = nil
                case .foodDetail: state.foodDetail = nil
                case .nutrition: state.nutrition = nil
                case .meals, .mealDetail, .mealEditor:
                    if !change.desiredHub.contains(.meals) {
                        state.meals = nil
                    }
                default: break
                }
            }
            state.destinationStack = change.desired
            if change.tab == .library {
                if change.expectedHub.contains(.meals), change.desiredHub.isEmpty {
                    libraryNavigationLogger.notice("applyPathChange cleared meals hub")
                }
                state.libraryHubPath = change.desiredHub
            }
            return clear

        case let .present(presentation):
            guard presentation.context.generation == state.sessionGeneration else { return .none }
            if !state.sessionAccountID.isEmpty {
                guard presentation.context.accountID == state.sessionAccountID else { return .none }
            }
            // Replacing the current presentation would unmount a dirty Meals
            // sheet without its editor confirmation.
            if Self.isMealsPresentation(state.presentation),
               Self.isDirtyMealsEditorMounted(state.meals)
            {
                return .none
            }
            let context = presentation.context
            switch presentation {
            case .foodCreation:
                state.foodCreation = CustomFoodCreate.State(
                    entry: .assistant(purpose: .customFood, barcode: nil),
                    accountID: context.accountID,
                    generation: context.generation,
                    today: state.today,
                    logContext: LibraryLogContext(
                        date: context.date,
                        mealSlot: context.slot,
                    ),
                    presentationID: context.presentationID,
                )
            case .barcode:
                state.barcode = BarcodeScan.State(
                    sessionGeneration: context.generation,
                )
            case .assistant:
                state.assistant = FoodAssistant.State(
                    purpose: .customFood,
                    sessionGeneration: context.generation,
                )
            case let .settings(context):
                guard state.settings == nil else { return .none }
                state.settings = DiarySettings.State(
                    accountID: state.sessionAccountID,
                    today: state.today,
                    timeZone: .current,
                    sessionGeneration: state.sessionGeneration,
                    id: context.presentationID,
                    locale: .current,
                )
            case .logFood:
                Self.bindSearchEntryContext(
                    &state,
                    date: context.date,
                    slot: context.slot,
                    generation: context.generation,
                )
            case .quickAdd:
                break
            case let .meals(context):
                state.meals = MealFlow.State(
                    context: MealsCaptureContext(
                        id: context.presentationID,
                        date: context.date,
                        mealSlot: context.slot,
                        accountID: context.accountID,
                        generation: context.generation,
                        origin: .sheet,
                    ),
                    initialMealID: context.initialMealID,
                    initialPortion: context.initialPortion,
                )
            }
            state.presentation = presentation
            return .none

        case let .dismissPresentation(expectedPresentationID):
            guard state.presentation?.id == expectedPresentationID else { return .none }
            if Self.isMealsPresentation(state.presentation),
               Self.isMealsBusy(state.meals) || Self.isDirtyMealsEditorMounted(state.meals)
            {
                return .none
            }
            switch state.presentation {
            case .foodCreation: state.foodCreation = nil
            case .barcode: state.barcode = nil
            case .assistant: state.assistant = nil
            case .settings: state.settings = nil
            case .meals: state.meals = nil
            default: break
            }
            state.presentation = nil
            return .none

        case let .foodDetail(.delegate(.logged(date, _, generation, _))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.applyAuthoritativeMutation(
                DiaryMutationDelivery(generation: generation, invalidating: date),
            ))

        case let .foodDetail(.delegate(.checkDiary(date, generation))):
            guard generation == state.sessionGeneration,
                  state.diary.diary.selectedDate == date else { return .none }
            return .send(.diary(.diary(.refresh)))

        case let .foodDetail(.delegate(.sessionExpired(generation))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired(
                selectedDate: state.search.originDate,
                generation: generation,
                reason: .expired,
            )))

        case let .foodDetail(.delegate(.dismiss(generation))):
            guard generation == state.sessionGeneration else { return .none }
            state.foodDetail = nil
            state.destinationStack.removeAll {
                if case .foodDetail = $0 {
                    return true
                }
                return false
            }
            return .none

        case let .logEditor(.delegate(.saved(presentationID, logID, date, log, notice, generation))):
            guard generation == state.sessionGeneration else { return .none }
            state.logEditor = nil
            state.destinationStack.removeAll { $0.id == presentationID }
            return .send(.applyAuthoritativeMutation(
                DiaryMutationDelivery(
                    generation: generation,
                    editor: .saved(
                        originalID: logID,
                        date: date,
                        log: log,
                        notice: notice,
                    ),
                ),
            ))

        case let .logEditor(.delegate(.deleted(presentationID, logID, date, notice, generation))):
            guard generation == state.sessionGeneration else { return .none }
            state.logEditor = nil
            state.destinationStack.removeAll { $0.id == presentationID }
            return .send(.applyAuthoritativeMutation(
                DiaryMutationDelivery(
                    generation: generation,
                    editor: .deleted(id: logID, date: date, notice: notice),
                ),
            ))

        case let .logEditor(.delegate(.sessionExpired(generation))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired(
                selectedDate: state.diary.diary.selectedDate,
                generation: generation,
                reason: .expired,
            )))

        case let .settings(.delegate(.goalSaved(_, generation, targets, effectiveDate))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.applySavedGoalWriteback(
                generation: generation,
                targets: targets,
                effectiveDate: effectiveDate,
            ))

        case let .settings(.delegate(.preferencesSaved(_, generation, prefs))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.applySavedPreferencesWriteback(generation: generation, prefs: prefs))

        case let .settings(.delegate(.sessionExpired(_, generation))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired(
                selectedDate: state.diary.diary.selectedDate,
                generation: generation,
                reason: .expired,
            )))

        case let .settings(.delegate(.openAccountSettings(settingsID))):
            let generation = state.sessionGeneration
            let presentationID = uuid()
            state.accountSettings = SettingsApiKeys.State(
                accountID: state.sessionAccountID,
                generation: generation,
            )
            state.destinationStack.append(.accountSettings(
                accountID: state.sessionAccountID,
                generation: generation,
                settingsID: settingsID,
                presentationID: presentationID,
            ))
            return .none

        case let .settings(.delegate(.dismiss(settingsID))):
            guard state.settings?.id == settingsID else { return .none }
            state.settings = nil
            let clear = Self.clearAccountSettingsClipboard(&state)
            state.accountSettings = nil
            state.presentation = nil
            state.destinationStack.removeAll {
                if case let .accountSettings(_, _, id, _) = $0, id == settingsID {
                    return true
                }
                return false
            }
            var effects: [Effect<Action>] = [clear]
            if let pending = state.pendingSettingsTab, pending.settingsID == settingsID {
                let target = pending.targetTab
                state.pendingSettingsTab = nil
                effects.append(.send(.selectTab(target)))
            }
            return .merge(effects)

        case let .settings(.delegate(.accountSettingsDismissed(settingsID))):
            guard state.settings?.id == settingsID else { return .none }
            let clear = Self.clearAccountSettingsClipboard(&state)
            state.accountSettings = nil
            state.destinationStack.removeAll {
                if case let .accountSettings(_, _, id, _) = $0, id == settingsID {
                    return true
                }
                return false
            }
            return clear

        case let .meals(.delegate(.logged(payload))):
            guard payload.generation == state.sessionGeneration,
                  payload.accountID == state.sessionAccountID else { return .none }
            return .send(.applyAuthoritativeMutation(
                DiaryMutationDelivery(
                    generation: payload.generation,
                    drafts: payload.drafts,
                    logs: payload.logs,
                ),
            ))

        case let .meals(.delegate(.sessionExpired(generation, _))),
             let .meals(.delegate(.close(generation, _))),
             let .meals(.delegate(.back(generation, _))):
            guard generation == state.sessionGeneration else { return .none }
            state.meals = nil
            state.destinationStack.removeAll {
                if case .meals = $0 {
                    return true
                }
                return false
            }
            state.presentation = nil
            return .none

        case let .library(.delegate(.sessionExpired(generation))),
             let .library(.delegate(.dismiss(generation))):
            guard generation == state.sessionGeneration else { return .none }
            state.library = nil
            state.presentation = nil
            return .none

        case let .accountSettings(.delegate(.sessionExpired(generation))),
             let .accountSettings(.delegate(.dismiss(generation))):
            guard generation == state.sessionGeneration else { return .none }
            let clear = Self.clearAccountSettingsClipboard(&state)
            state.accountSettings = nil
            state.destinationStack.removeAll {
                if case .accountSettings = $0 {
                    return true
                }
                return false
            }
            return clear

        case let .applyAuthoritativeMutation(delivery):
            guard let plan = DiaryMutationFanoutPlan.make(
                delivery: delivery,
                visibleDate: state.diary.diary.selectedDate,
                sessionGeneration: state.sessionGeneration,
            ) else { return .none }
            var effects: [Effect<Action>] = plan.actions.map { .send($0) }
            if plan.invalidatesLatestSuggestions {
                effects.insert(
                    .send(.diary(.latest(.invalidateCachedSuggestions(
                        generation: delivery.generation,
                    )))),
                    at: 0,
                )
            }
            return .concatenate(effects)

        case let .foodCreation(.delegate(.foodSaved(id, generation, presentationID))):
            guard generation == state.sessionGeneration,
                  state.foodCreation?.presentationID == presentationID else { return .none }
            // Publish-only handoff. CustomFoodCreate emits `.foodSaved`
            // immediately followed by a single `.finished` for the same
            // presentation. TCA's `.ifLet` runs the child before this parent,
            // so clearing `foodCreation` here would make that legitimate
            // follow-up child action arrive with nil state and trigger the
            // "ifLet received a child action when child state was nil"
            // diagnostic. Keeping the child latched also preserves the
            // editor's terminal write guard until `.finished` completes.
            guard state.library != nil else { return .none }
            return .send(.library(.foodSaved(id: id)))

        case let .foodCreation(.delegate(.finished(generation, presentationID))):
            guard generation == state.sessionGeneration,
                  state.foodCreation?.presentationID == presentationID else { return .none }
            state.foodCreation = nil
            state.presentation = nil
            state.destinationStack.removeAll { $0.id == presentationID }
            state.searchFoodCreation = nil
            return .none

        case let .foodCreation(.delegate(.logged(event))):
            guard event.generation == state.sessionGeneration,
                  event.accountID == state.sessionAccountID else { return .none }
            return .send(.applyAuthoritativeMutation(
                DiaryMutationDelivery(
                    generation: event.generation,
                    drafts: event.drafts,
                    logs: event.logs,
                ),
            ))

        case let .foodCreation(.delegate(.sessionExpired(generation))),
             let .barcode(.delegate(.sessionExpired(_, generation))),
             let .assistant(.delegate(.sessionExpired(generation))):
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired(
                selectedDate: state.search.originDate,
                generation: generation,
                reason: .expired,
            )))

        case .barcode(.delegate(.selectedProduct)),
             .barcode(.delegate(.createCustomFoodDraft)),
             .assistant(.delegate(.acceptedReviewedDraft)):
            return .none

        case let .refreshPendingSubmissions(accountID):
            let journal = logSubmissionStore
            let attention = MainActor.assumeIsolated {
                journal.attentionEntries(accountID: accountID)
            }
            state.pendingSubmissions = attention
                .filter { dismissed in
                    guard let stamped = state.dismissedSubmissionUpdatedAt[dismissed.id] else {
                        return true
                    }
                    return stamped != dismissed.updatedAt
                }
            return .none

        case .dismissPendingBanner:
            for pending in state.pendingSubmissions {
                state.dismissedSubmissionUpdatedAt[pending.id] = pending.updatedAt
            }
            state.pendingSubmissions = []
            return .none

        case let .requestDiscardPending(pending):
            guard pending.state == .conflicted,
                  pending.accountID == state.sessionAccountID else { return .none }
            state.pendingBannerDiscard = pending
            return .none

        case .cancelDiscardPending:
            state.pendingBannerDiscard = nil
            return .none

        case .confirmDiscardPending:
            guard let pending = state.pendingBannerDiscard,
                  pending.state == .conflicted,
                  pending.accountID == state.sessionAccountID
            else {
                state.pendingBannerDiscard = nil
                return .none
            }
            state.pendingBannerDiscard = nil
            let journal = logSubmissionStore
            MainActor.assumeIsolated {
                try? journal.remove(id: pending.id, accountID: pending.accountID)
            }
            state.dismissedSubmissionUpdatedAt.removeValue(forKey: pending.id)
            return .send(.refreshPendingSubmissions(accountID: pending.accountID))

        case let .reviewPendingSubmission(pending):
            guard pending.accountID == state.sessionAccountID else { return .none }
            let context = WindowCaptureContext(
                date: pending.draft.date,
                slot: pending.draft.mealSlot,
                accountID: pending.accountID,
                generation: state.sessionGeneration,
                origin: .diary,
                presentationID: uuid(),
            )
            return .send(.pushDestination(.foodDetail(id: pending.draft.foodID, context: context)))

        case let .requestSelectTab(tab):
            guard tab != state.selectedTab else { return .none }
            // Ignore busy navigation requests at the request layer: emitting
            // a `.selectTab` only to reject it later leaves a queued action
            // and invites deferred navigation after the write settles.
            if state.foodDetail?.isBusy == true || Self.isMealsBusy(state.meals) {
                return .none
            }
            if Self.isDirtyMealsEditorMounted(state.meals),
               Self.navigationDismantlesMeals(tabChangeTo: tab, from: state)
            {
                return .none
            }
            if let editor = state.logEditor {
                if editor.isBusy {
                    return .none
                }
                if editor.hasUnsavedChanges {
                    state.pendingEditorDiscard = .tab(tab)
                    return .none
                }
            }
            if state.selectedTab == .account, let settings = state.settings {
                if settings.isSaving {
                    return .none
                }
                if settings.hasUnsavedChanges {
                    state.pendingSettingsTab = WindowRoot.State.PendingSettingsTab(
                        targetTab: tab,
                        settingsID: settings.id,
                    )
                    return .send(.settings(.requestDismiss))
                }
            }
            return .send(.selectTab(tab))

        case .requestPopDestination:
            if state.foodDetail?.isBusy == true || Self.isMealsBusy(state.meals) {
                return .none
            }
            if Self.isDirtyMealsEditorMounted(state.meals),
               Self.stackContainsMeals(state.destinationStack)
            {
                return .none
            }
            if let editor = state.logEditor {
                if editor.isBusy {
                    return .none
                }
                if editor.hasUnsavedChanges {
                    state.pendingEditorDiscard = .popDestination
                    return .none
                }
            }
            return .send(.popDestination)

        case let .requestDismissPresentation(id):
            if let editor = state.logEditor {
                if editor.isBusy {
                    return .none
                }
                if editor.hasUnsavedChanges {
                    state.pendingEditorDiscard = .dismissPresentation(id)
                    return .none
                }
            }
            if Self.isMealsPresentation(state.presentation) {
                if Self.isMealsBusy(state.meals) || Self.isDirtyMealsEditorMounted(state.meals) {
                    return .none
                }
            }
            return .send(.dismissPresentation(expectedPresentationID: id))

        case .confirmEditorDiscard:
            guard let intent = state.pendingEditorDiscard else { return .none }
            guard state.logEditor?.isBusy != true else { return .none }
            if case let .path(change) = intent {
                state.pendingEditorDiscard = nil
                guard Self.isValidPathChange(change, in: state) else { return .none }
                return .send(.applyPathChange(change))
            }
            state.pendingEditorDiscard = nil
            state.logEditor = nil
            switch intent {
            case let .tab(tab): return .send(.selectTab(tab))
            case .popDestination:
                // Keep the exact one-level Back intent: an editor on top of
                // a two-level path must not collapse the whole stack (that
                // would orphan the parent Search route/context). With a
                // single destination, pop-to-root IS that one-level pop.
                if state.destinationStack.count <= 1 {
                    return .send(.popDestinationToRoot)
                }
                return .send(.popDestination)
            case .path: return .none
            case let .dismissPresentation(id):
                return .send(.dismissPresentation(expectedPresentationID: id))
            case let .openLogEditor(id, context):
                return .send(.pushDestination(.logEditor(id: id, context: context)))
            }

        case .cancelEditorDiscard:
            state.pendingEditorDiscard = nil
            return .none

        case .settings(.cancelDiscard):
            state.pendingSettingsTab = nil
            return .none

        case .ensureLibraryChildren:
            let generation = state.sessionGeneration
            let accountID = state.sessionAccountID
            if state.library == nil {
                state.library = Library.State(
                    accountID: accountID,
                    generation: generation,
                    logContext: LibraryLogContext(
                        date: state.today,
                        mealSlot: nil,
                    ),
                    today: state.today,
                )
            }
            if state.meals == nil {
                state.meals = MealFlow.State(
                    context: MealsCaptureContext(
                        id: UUID(),
                        date: state.today,
                        mealSlot: nil,
                        accountID: accountID,
                        generation: generation,
                        origin: .library,
                    ),
                )
            }
            return .none

        case let .library(.delegate(.openEditor(mode, date, slot, generation, presentationID))):
            guard generation == state.sessionGeneration else { return .none }
            var foodCreation = CustomFoodCreate.State(
                entry: .barcode(""),
                accountID: state.sessionAccountID,
                generation: generation,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: slot),
                presentationID: presentationID,
            )
            foodCreation.editor = FoodEditor.State(
                mode: mode,
                accountID: state.sessionAccountID,
                generation: generation,
                presentationID: presentationID,
            )
            state.foodCreation = foodCreation
            state.presentation = .foodCreation(context: WindowCaptureContext(
                date: date,
                slot: slot,
                accountID: state.sessionAccountID,
                generation: generation,
                origin: .library,
                presentationID: presentationID,
            ))
            return .none

        case let .library(.delegate(.openCreation(entry, date, slot, generation, presentationID))):
            guard generation == state.sessionGeneration else { return .none }
            state.foodCreation = CustomFoodCreate.State(
                entry: entry,
                accountID: state.sessionAccountID,
                generation: generation,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: slot),
                presentationID: presentationID,
            )
            state.presentation = .foodCreation(context: WindowCaptureContext(
                date: date,
                slot: slot,
                accountID: state.sessionAccountID,
                generation: generation,
                origin: .library,
                presentationID: presentationID,
            ))
            return .none

        case .nutrition, .search, .diary, .foodDetail, .logEditor, .library,
             .meals, .settings, .accountSettings, .foodCreation, .barcode,
             .assistant, .delegate:
            return .none
        }
    }

    public init() {}

    private static func isValidPathChange(_ change: WindowPathChange, in state: State) -> Bool {
        guard change.tab == state.selectedTab, change.expected == state.destinationStack,
              change.desired.count <= change.expected.count,
              Array(change.expected.prefix(change.desired.count)) == change.desired else { return false }
        if change.tab == .library {
            guard change.expectedHub == state.libraryHubPath,
                  change.desiredHub.count <= change.expectedHub.count,
                  Array(change.expectedHub.prefix(change.desiredHub.count)) == change.desiredHub,
                  change.desiredHub == change.expectedHub || change.desired.isEmpty else { return false }
        }
        return change.desired != change.expected || change.desiredHub != change.expectedHub
    }

    public var body: some Reducer<State, Action> {
        Scope(state: \.search, action: \.search) {
            FoodSearch()
        }
        Scope(state: \.diary, action: \.diary) {
            DiaryDay()
        }
        Reduce<State, Action> { state, action in
            reduceCore(&state, action: action)
        }
        .ifLet(\.nutrition, action: \.nutrition) {
            NutritionDetails()
        }
        .ifLet(\.foodDetail, action: \.foodDetail) {
            FoodShow()
        }
        .ifLet(\.logEditor, action: \.logEditor) {
            FoodLogEntry()
        }
        .ifLet(\.library, action: \.library) {
            Library()
        }
        .ifLet(\.meals, action: \.meals) {
            MealFlow()
        }
        .ifLet(\.settings, action: \.settings) {
            DiarySettings()
        }
        .ifLet(\.accountSettings, action: \.accountSettings) {
            SettingsApiKeys()
        }
        .ifLet(\.foodCreation, action: \.foodCreation) {
            CustomFoodCreate()
        }
        .ifLet(\.barcode, action: \.barcode) {
            BarcodeScan()
        }
        .ifLet(\.assistant, action: \.assistant) {
            FoodAssistant()
        }
    }
}

extension WindowRoot {
    struct Content: View {
        @Bindable private var store: StoreOf<WindowRoot>

        init(store: StoreOf<WindowRoot>) {
            self.store = store
        }

        private var tabSelection: Binding<WindowTab> {
            Binding(
                get: { store.selectedTab },
                set: { store.send(.requestSelectTab($0)) },
            )
        }

        private func destinationPath(for tab: WindowTab) -> Binding<[WindowDestination]> {
            Binding(
                get: { store.selectedTab == tab ? store.destinationStack : [] },
                set: { desired in
                    guard store.selectedTab == tab else { return }
                    store.send(.requestPathChange(WindowPathChange(
                        tab: tab, expected: store.destinationStack, desired: desired,
                    )))
                },
            )
        }

        private var activePresentation: Binding<WindowPresentation?> {
            Binding(
                get: { store.presentation },
                set: { newValue in
                    guard newValue == nil, let id = store.presentation?.id else { return }
                    store.send(.requestDismissPresentation(id))
                },
            )
        }

        var body: some View {
            VStack(spacing: 0) {
                if let pending = store.pendingSubmission {
                    pendingSubmissionBanner(pending)
                }
                TabView(selection: tabSelection) {
                    NavigationStack(path: destinationPath(for: .diary)) {
                        DiaryDay.Content(
                            store: store.scope(state: \.diary, action: \.diary),
                            onOpenSettings: openSettings,
                            onOpenNutrition: openNutrition,
                        )
                        .navigationDestination(for: WindowDestination.self) { destination in
                            destinationView(destination)
                        }
                    }
                    .tabItem {
                        Label(WindowTab.diary.title, systemImage: WindowTab.diary.systemImage)
                            .accessibilityIdentifier("app.tab.diary")
                    }
                    .tag(WindowTab.diary)

                    NavigationStack(path: destinationPath(for: .search)) {
                        FoodSearch.Content(
                            store: store.scope(state: \.search, action: \.search),
                            onOpenMeals: openMeals,
                        )
                        .navigationDestination(for: WindowDestination.self) { destination in
                            destinationView(destination)
                        }
                    }
                    .tabItem {
                        Label(WindowTab.search.title, systemImage: WindowTab.search.systemImage)
                            .accessibilityIdentifier("app.tab.search")
                    }
                    .tag(WindowTab.search)

                    LibraryHub(store: store, destinationView: { destination in
                        AnyView(destinationView(destination))
                    })
                    .tabItem {
                        Label(WindowTab.library.title, systemImage: WindowTab.library.systemImage)
                            .accessibilityIdentifier("app.tab.library")
                    }
                    .tag(WindowTab.library)

                    NavigationStack(path: destinationPath(for: .account)) {
                        Group {
                            if let settingsStore = store.scope(state: \.settings, action: \.settings) {
                                DiarySettings.Content(
                                    store: settingsStore,
                                    onSignOut: { store.send(.signOut) },
                                    connectedServer: store.serverURL,
                                )
                            } else {
                                Text("")
                            }
                        }
                        .navigationDestination(for: WindowDestination.self) { destination in
                            destinationView(destination)
                        }
                    }
                    .tabItem {
                        Label(WindowTab.account.title, systemImage: WindowTab.account.systemImage)
                            .accessibilityIdentifier("app.tab.settings")
                    }
                    .tag(WindowTab.account)
                }
            }
            .sheet(item: activePresentation) { presentation in
                presentationView(presentation)
            }
            .alert(
                String(localized: "foodDetail.pending.discard.confirmTitle"),
                isPresented: Binding(
                    get: { store.pendingBannerDiscard != nil },
                    set: {
                        if !$0 {
                            store.send(.cancelDiscardPending)
                        }
                    },
                ),
            ) {
                Button(String(localized: "foodDetail.pending.discard.confirmAction"), role: .destructive) {
                    store.send(.confirmDiscardPending)
                }
                Button(String(localized: "foodDetail.pending.cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "foodDetail.pending.discard.confirmMessage"))
            }
            .confirmationDialog(
                String(localized: "diary.editor.discard.title"),
                isPresented: Binding(
                    get: { store.pendingEditorDiscard != nil },
                    set: {
                        if !$0 {
                            store.send(.cancelEditorDiscard)
                        }
                    },
                ),
                titleVisibility: .visible,
            ) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    store.send(.confirmEditorDiscard)
                }
                Button(String(localized: "foodDetail.pending.cancel"), role: .cancel) {}
            }
            .task {
                store.send(.refreshPendingSubmissions(accountID: store.sessionAccountID))
            }
        }

        private func pendingSubmissionBanner(_ pending: PendingLogSubmission) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(store.pendingSubmissions.count) pending")
                            .font(.footnote.weight(.semibold))
                        Text("\(pending.foodName) · \(pending.draft.date.formatted)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button(String(localized: "foodDetail.pending.review")) {
                        store.send(.reviewPendingSubmission(pending))
                    }
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("foodDetail.pending.review")
                    if store.pendingSubmissions.count > 1 {
                        Menu {
                            ForEach(store.pendingSubmissions) { entry in
                                Button {
                                    store.send(.reviewPendingSubmission(entry))
                                } label: {
                                    Text("\(entry.foodName) · \(entry.draft.date.formatted)")
                                }
                            }
                        } label: {
                            Text(String(localized: "foodDetail.pending.reviewAll"))
                                .font(.footnote.weight(.semibold))
                        }
                        .accessibilityIdentifier("foodDetail.pending.reviewAll")
                    }
                    Button {
                        store.send(.dismissPendingBanner)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "foodDetail.pending.dismissBanner"))
                    .accessibilityIdentifier("foodDetail.pending.dismiss")
                }
                if pending.state == .conflicted {
                    HStack(spacing: 8) {
                        Text(String(localized: "foodDetail.pending.conflicted"))
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(String(localized: "foodDetail.pending.discard"), role: .destructive) {
                            store.send(.requestDiscardPending(pending))
                        }
                        .font(.footnote.weight(.semibold))
                        .accessibilityIdentifier("foodDetail.pending.banner.discard")
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .accessibilityIdentifier("app.pendingSubmission.banner")
        }

        private func openSettings() {
            store.send(.requestSelectTab(.account))
        }

        private func openNutrition() {
            store.send(.openNutrition(
                selectedDate: store.diary.diary.selectedDate,
                today: store.today,
            ))
        }

        private func openMeals() {
            store.send(.openMeals(
                date: store.search.originDate,
                mealSlot: store.search.originMealSlot,
                generation: store.sessionGeneration,
            ))
        }

        @ViewBuilder
        private func destinationView(_ destination: WindowDestination) -> some View {
            switch destination {
            case .foodDetail:
                if let child = store.scope(state: \.foodDetail, action: \.foodDetail) {
                    FoodShow.Content(store: child)
                }
            case .logEditor:
                if let child = store.scope(state: \.logEditor, action: \.logEditor) {
                    FoodLogEntry.Content(store: child)
                }
            case .meals:
                if let child = store.scope(state: \.meals, action: \.meals) {
                    MealFlow.Content(store: child, showsClose: true)
                }
            case .library:
                if let child = store.scope(state: \.library, action: \.library) {
                    Library.Content(store: child)
                }
            case .search:
                FoodSearch.Content(
                    store: store.scope(state: \.search, action: \.search),
                    onOpenMeals: openMeals,
                    scopeOptions: FoodSearch.Content.contextualScopes,
                    navigationOrigin: .diaryPush,
                )
            case .settings:
                if let child = store.scope(state: \.settings, action: \.settings) {
                    DiarySettings.Content(
                        store: child,
                        onSignOut: { store.send(.signOut) },
                        connectedServer: store.serverURL,
                    )
                }
            case .accountSettings:
                if let child = store.scope(state: \.accountSettings, action: \.accountSettings) {
                    SettingsApiKeys.Content(store: child)
                }
            case .nutrition:
                if let child = store.scope(state: \.nutrition, action: \.nutrition) {
                    NutritionDetails.Content(store: child)
                }
            case .mealDetail, .mealEditor:
                if let child = store.scope(state: \.meals, action: \.meals) {
                    MealFlow.Content(store: child)
                }
            }
        }

        @ViewBuilder
        private func presentationView(_ presentation: WindowPresentation) -> some View {
            switch presentation {
            case .logFood, .quickAdd:
                FoodSearch.Content(
                    store: store.scope(state: \.search, action: \.search),
                    onOpenMeals: nil,
                    scopeOptions: FoodSearch.Content.contextualScopes,
                    navigationOrigin: .diaryPush,
                )
            case .settings:
                if let child = store.scope(state: \.settings, action: \.settings) {
                    NavigationStack {
                        DiarySettings.Content(
                            store: child,
                            onSignOut: { store.send(.signOut) },
                            connectedServer: store.serverURL,
                        )
                    }
                }
            case .barcode:
                if let child = store.scope(state: \.barcode, action: \.barcode) {
                    BarcodeScan.Content(store: child)
                }
            case .assistant:
                if let child = store.scope(state: \.assistant, action: \.assistant) {
                    FoodAssistant.Content(store: child)
                }
            case .foodCreation:
                if let child = store.scope(state: \.foodCreation, action: \.foodCreation) {
                    NavigationStack {
                        CustomFoodCreate.Content(store: child)
                    }
                }
            case .meals:
                if let child = store.scope(state: \.meals, action: \.meals) {
                    MealFlow.Content(store: child, showsClose: true)
                }
            }
        }
    }
}
