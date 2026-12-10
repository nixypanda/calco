import ComposableArchitecture
import OrderedCollections
import SwiftUI

@Reducer
public struct DiaryTab {
    @Reducer
    public enum Path {
        case addFood(FoodSearch)
        case logEditor(FoodLogEntry)
        case nutrition(NutritionDetails)
    }

    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public let accountID: String
        public var today: LocalDiaryDate
        public var diary: DiaryDay.State
        public var path = StackState<Path.State>()
        @Presents public var sheet: WindowSheet.State?
        /// The trailing pane is on screen. Set by the view; false in single-column layouts.
        public var isContextPaneVisible = false
        /// Nutrition for the selected day, shown when no other context is open.
        public var contextNutrition: NutritionDetails.State?
        /// The day the open context belongs to, to notice day changes.
        var contextPaneDate: LocalDiaryDate?
        /// The Diary read that `contextNutrition` reflects.
        var contextFetchCount: Int?
        var pendingFoodLogFeedback: FoodLog?

        public init(
            sessionGeneration: UInt64,
            accountID: String,
            today: LocalDiaryDate,
            diary: DiaryDay.State? = nil,
        ) {
            self.sessionGeneration = sessionGeneration
            self.accountID = accountID
            self.today = today
            self.diary = diary ?? DiaryDay.State(
                date: today,
                today: today,
                sessionGeneration: sessionGeneration,
                accountID: accountID,
            )
        }
    }

    public enum Action: Sendable {
        case diary(DiaryDay.Action)
        case path(StackActionOf<Path>)
        case sheet(PresentationAction<WindowSheet.Action>)
        case sheetDidDismiss
        case stopAddFoodBarcode(workID: UUID)
        case openNutrition
        case openMeals(
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            initialMealID: String? = nil,
            initialPortion: NutritionQuantity? = nil,
        )
        case todayChanged(LocalDiaryDate)
        case applyAuthoritativeMutation(DiaryMutationDelivery)
        case applySavedGoal(targets: DiaryGoalTargets, effectiveDate: LocalDiaryDate)
        case applySavedPreferences(DiaryPrefs)
        case openSettingsTapped(SettingsDestination)
        case contextPaneVisibilityChanged(Bool)
        case contextNutrition(NutritionDetails.Action)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(selectedDate: LocalDiaryDate)
        case openSettings(SettingsDestination)
    }

    @Dependency(\.uuid) var uuid

    public var body: some ReducerOf<Self> {
        Scope(state: \.diary, action: \.diary) {
            DiaryDay()
        }
        Reduce { state, action in
            let effect = core(state: &state, action: action)
            // Keep DiaryDay row mutations blocked exactly while a
            // leave-guarded log editor exists anywhere in the path, so the
            // editor can never save over a log deleted/moved/copied beneath it.
            let blocked = Self.hasLeaveGuardedLogEditor(state)
            if blocked != state.diary.rowMutationsBlocked {
                state.diary.rowMutationsBlocked = blocked
            }
            return .merge(effect, Self.syncContextPane(&state))
        }
        .forEach(\.path, action: \.path)
        .ifLet(\.$sheet, action: \.sheet)
        .ifLet(\.contextNutrition, action: \.contextNutrition) { NutritionDetails() }
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        let selected = state.diary.selectedDate
        let expired = state.diary.diary.isSessionExpired
        switch action {
        case let .diary(.delegate(.deletionCommitted(_, intent))):
            guard !expired, !state.diary.rowWorkStopped else { return .none }
            return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                generation: state.sessionGeneration,
                editor: .deleted(id: intent.logID, date: intent.date),
            )))

        case let .diary(.delegate(.logMoved(log, _))):
            guard !expired, !state.diary.rowWorkStopped else { return .none }
            var effects: [Effect<Action>] = [
                .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    logs: [log],
                ))),
            ]
            if log.logDate == selected {
                effects.append(.send(.diary(.highlightLog(id: log.id, date: log.logDate))))
            }
            return .concatenate(effects)

        case let .diary(.delegate(.logCopied(log))):
            guard !expired, !state.diary.rowWorkStopped else { return .none }
            return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                generation: state.sessionGeneration,
                logs: [log],
            )))

        case let .diary(.delegate(.addFood(slot, date, _))):
            guard !expired, !Self.hasLeaveGuardedLogEditor(state) else { return .none }
            // Beside the day there is one context slot, so a new context
            // replaces the open one instead of stacking behind it.
            if state.isContextPaneVisible {
                state.path.removeAll()
            }
            state.path.append(.addFood(FoodSearch.State(
                date: date,
                mealSlot: slot,
                generation: state.sessionGeneration,
            )))
            return .none

        case let .diary(.delegate(.openLogEditor(id, date, _))):
            guard !expired, !state.diary.rowWorkStopped, !state.diary.busyLogIDs.contains(id),
                  !Self.hasLeaveGuardedLogEditor(state)
            else { return .none }
            if let last = state.path.last,
               case let .logEditor(editor) = last,
               editor.logID == id
            {
                return .none
            }
            guard let log = state.diary.diary.visibleDay?.logs.first(where: { $0.id == id }) else {
                return .none
            }
            // Beside the day there is one context slot, so a new context
            // replaces the open one instead of stacking behind it.
            if state.isContextPaneVisible {
                state.path.removeAll()
            }
            state.path.append(.logEditor(FoodLogEntry.State(
                log: log,
                date: date,
                accountID: state.accountID,
                sessionGeneration: state.sessionGeneration,
                presentationID: uuid(),
            )))
            return .none

        case let .diary(.delegate(.openMeals(date, slot, _))):
            guard !expired else { return .none }
            return .send(.openMeals(date: date, mealSlot: slot))

        case let .openMeals(date, slot, mealID, portion):
            guard state.sheet == nil, state.pendingFoodLogFeedback == nil else { return .none }
            state.sheet = .meals(MealFlow.State(
                context: MealsCaptureContext(
                    id: uuid(),
                    date: date,
                    mealSlot: slot,
                    accountID: state.accountID,
                    generation: state.sessionGeneration,
                    origin: .sheet,
                ),
                initialMealID: mealID,
                initialPortion: portion,
            ))
            return Self.stopBarcodeWork(&state)

        case let .stopAddFoodBarcode(workID):
            return Self.stopBarcodeWork(&state, matching: workID)

        case let .diary(.delegate(.sessionExpired(selectedDate, _))):
            return .send(.delegate(.sessionExpired(selectedDate: selectedDate)))

        case .openNutrition:
            guard !Self.hasLeaveGuardedLogEditor(state) else { return .none }
            // Beside the day there is one context slot, so a new context
            // replaces the open one instead of stacking behind it.
            if state.isContextPaneVisible {
                state.path.removeAll()
            }
            state.path.append(.nutrition(NutritionDetails.State(
                date: selected,
                today: state.today,
                sessionGeneration: state.sessionGeneration,
            )))
            return .none

        case let .path(.element(id, childAction)):
            var action = childAction
            // The stack reduces its element before this parent handles the action.
            if case let .addFood(searchAction) = childAction,
               var search = state.path[id: id, case: \.addFood],
               let route = FoodSearch.takeBarcodeRoute(&search, action: searchAction)
            {
                state.path[id: id, case: \.addFood] = search
                action = .addFood(.delegate(route))
            }
            switch action {
            case let .addFood(.delegate(.selectedFood(
                foodID,
                date,
                slot,
                generation,
                initialQuantity,
                shortcuts,
                lookupNote,
            ))):
                guard generation == state.sessionGeneration,
                      id == state.path.ids.last, !expired,
                      state.sheet == nil,
                      state.pendingFoodLogFeedback == nil
                else {
                    return .none
                }
                state.sheet = .foodLog(FoodLogCreate.State(
                    foodID: foodID,
                    date: date,
                    slot: slot,
                    generation: generation,
                    accountID: state.accountID,
                    presentationID: uuid(),
                    initialQuantity: initialQuantity,
                    shortcuts: shortcuts,
                    lookupNote: lookupNote,
                ))
                return Self.stopBarcodeWork(&state)
            case let .addFood(.delegate(.createAdHocWithAI(date, slot, generation))):
                guard id == state.path.ids.last, !expired else { return .none }
                return openAdHoc(
                    .assistant(purpose: .adHocLog),
                    date: date,
                    slot: slot,
                    generation: generation,
                    state: &state,
                )
            case let .addFood(.delegate(.enterAdHocManually(date, slot, generation))):
                guard id == state.path.ids.last, !expired else { return .none }
                return openAdHoc(.adHocLog, date: date, slot: slot, generation: generation, state: &state)
            case let .addFood(.delegate(.selectedMeal(mealID, date, slot, quantity, _))):
                return .send(.openMeals(
                    date: date,
                    mealSlot: slot,
                    initialMealID: mealID,
                    initialPortion: quantity,
                ))
            case .addFood(.delegate(.sessionExpired)),
                 .logEditor(.delegate(.sessionExpired)),
                 .nutrition(.delegate(.sessionExpired)):
                return .send(.delegate(.sessionExpired(selectedDate: selected)))
            case let .logEditor(.delegate(.saved(_, logID, date, log, _))):
                state.path.pop(from: id)
                return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    editor: .saved(originalID: logID, date: date, log: log),
                )))
            case let .logEditor(.delegate(.deleted(_, logID, date, _))):
                state.path.pop(from: id)
                return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    editor: .deleted(id: logID, date: date),
                )))
            case .logEditor(.delegate(.dismiss)):
                state.path.pop(from: id)
            default:
                break
            }
            return .none

        case let .sheet(.presented(action)):
            switch action {
            case let .meals(.delegate(.logged(payload))):
                return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    drafts: payload.drafts,
                    logs: payload.logs,
                )))
            case .meals(.delegate(.close)):
                state.sheet = nil
            case .meals(.delegate(.sessionExpired)):
                state.sheet = nil
                return .send(.delegate(.sessionExpired(selectedDate: selected)))
            case let .foodLog(.delegate(.logged(_, _, generation, submission))):
                guard generation == state.sessionGeneration,
                      submission.accountID == state.accountID,
                      case .foodLog? = state.sheet
                else {
                    return .none
                }
                state.pendingFoodLogFeedback = submission.log
                state.sheet = nil
                state.path = StackState()
                let delivery = DiaryMutationDelivery(generation: generation, logs: [submission.log])
                return .send(.applyAuthoritativeMutation(delivery))
            case let .foodLog(.delegate(.sessionExpired(generation))):
                guard generation == state.sessionGeneration,
                      case .foodLog? = state.sheet
                else {
                    return .none
                }
                state.pendingFoodLogFeedback = nil
                state.sheet = nil
                return .send(.delegate(.sessionExpired(selectedDate: selected)))
            case let .foodCreation(.delegate(.logged(event))):
                guard !expired, event.generation == state.sessionGeneration, event.accountID == state.accountID,
                      case let .foodCreation(creation)? = state.sheet,
                      creation.presentationID == event.presentationID else { return .none }
                if let id = state.path.ids.last, case .addFood? = state.path[id: id] {
                    state.path.pop(from: id)
                }
                return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: event.generation,
                    drafts: event.drafts,
                    logs: event.logs,
                )))
            case let .foodCreation(.delegate(.finished(generation, presentationID))):
                guard generation == state.sessionGeneration,
                      case let .foodCreation(creation)? = state.sheet,
                      creation.presentationID == presentationID else { return .none }
                state.sheet = nil
            case let .foodCreation(.delegate(.sessionExpired(generation))):
                guard generation == state.sessionGeneration, case .foodCreation? = state.sheet else { return .none }
                state.sheet = nil
                return .send(.delegate(.sessionExpired(selectedDate: selected)))
            default:
                break
            }
            return .none

        case .sheetDidDismiss:
            guard state.sheet == nil,
                  let log = state.pendingFoodLogFeedback
            else {
                return .none
            }
            state.pendingFoodLogFeedback = nil
            if log.logDate == selected {
                return .send(.diary(.highlightLog(id: log.id, date: log.logDate)))
            }
            return .none

        case let .todayChanged(today):
            state.today = today
            let nutritionEffects = state.path.ids.compactMap { id -> Effect<Action>? in
                guard let element = state.path[id: id], case .nutrition = element else { return nil }
                return .send(.path(.element(id: id, action: .nutrition(.todayChanged(today)))))
            }
            return .concatenate(
                nutritionEffects + [.send(.diary(.diary(.foregroundRefresh(newToday: today))))],
            )

        case let .applyAuthoritativeMutation(delivery):
            guard let plan = DiaryMutationFanoutPlan.make(
                delivery: delivery,
                visibleDate: selected,
                sessionGeneration: state.sessionGeneration,
            ) else { return .none }
            var effects = plan.actions.map { Effect<Action>.send(.diary($0)) }
            if plan.invalidatesLatestSuggestions {
                effects.insert(
                    .send(.diary(.latest(.invalidateCachedSuggestions(generation: delivery.generation)))),
                    at: 0,
                )
            }
            return .concatenate(effects)

        case let .applySavedGoal(targets, effectiveDate):
            return .send(.diary(.diary(.applySavedGoal(
                generation: state.sessionGeneration,
                targets: targets,
                effectiveDate: effectiveDate,
            ))))

        case let .applySavedPreferences(prefs):
            return .send(.diary(.diary(.applySavedPreferences(
                generation: state.sessionGeneration,
                prefs: prefs,
            ))))

        case let .openSettingsTapped(destination):
            return .send(.delegate(.openSettings(destination)))

        case let .contextPaneVisibilityChanged(visible):
            state.isContextPaneVisible = visible
            if !visible {
                // Rotation keeps `path`; only the idle nutrition is dropped,
                // so showing the pane again starts from the current day.
                state.contextNutrition = nil
                state.contextPaneDate = nil
                state.contextFetchCount = nil
            }
            return .none

        case .contextNutrition(.delegate(.sessionExpired)):
            return .send(.delegate(.sessionExpired(selectedDate: selected)))

        case .contextNutrition:
            return .none

        case let .diary(.deleteRow(id: rowID)):
            Self.clearCleanLogEditor(forRowID: rowID, in: &state)
            return .none

        case let .diary(.moveRow(id: rowID, toSlot: _)):
            Self.clearCleanLogEditor(forRowID: rowID, in: &state)
            return .none

        case .diary, .path, .sheet, .delegate:
            return .none
        }
    }

    /// Keeps the context pane's nutrition in step with the visible Diary day.
    /// Runs after every action; while the pane is hidden it never creates or
    /// refreshes nutrition state, so single-column behaviour is unchanged.
    private static func syncContextPane(_ state: inout State) -> Effect<Action> {
        guard state.isContextPaneVisible, !state.diary.diary.isSessionExpired else { return .none }
        let selected = state.diary.selectedDate

        if state.contextPaneDate != selected {
            let isDayChange = state.contextPaneDate != nil
            state.contextPaneDate = selected
            // Add Food and a clean editor captured the previous day. Beside another
            // day they would log to a date the user is no longer looking at.
            if isDayChange, state.sheet == nil, !hasLeaveGuardedLogEditor(state) {
                state.path.removeAll()
            }
        }

        guard state.diary.canOpenNutrition else { return .none }
        let date = min(selected, state.today)
        let fetchCount = state.diary.diary.completedFetchCount

        guard var nutrition = state.contextNutrition else {
            state.contextNutrition = NutritionDetails.State(
                date: date, today: state.today, sessionGeneration: state.sessionGeneration,
            )
            state.contextFetchCount = fetchCount
            return .send(.contextNutrition(.load))
        }
        let isNewDate = nutrition.selectedDate != date
        guard isNewDate || state.contextFetchCount != fetchCount else { return .none }
        nutrition.today = state.today
        state.contextNutrition = nutrition
        state.contextFetchCount = fetchCount
        return .send(.contextNutrition(isNewDate ? .selectDate(date) : .refresh))
    }

    /// Deleting or moving the row under a clean editor would leave the pane
    /// editing a row that is gone or in another slot; a guarded editor stays.
    private static func clearCleanLogEditor(forRowID rowID: String, in state: inout State) {
        guard state.isContextPaneVisible else { return }
        let editingRow = state.path.contains { element in
            guard case let .logEditor(editor) = element else { return false }
            return editor.logID == rowID && !editor.hasUnsavedChanges && !editor.isBusy
        }
        if editingRow {
            state.path.removeAll()
        }
    }

    /// A dirty or busy log editor anywhere in the path must not be buried by
    /// a new context in the landscape split (unreachable while pushed compact).
    static func hasLeaveGuardedLogEditor(_ state: State) -> Bool {
        state.path.contains { element in
            guard case let .logEditor(editor) = element else { return false }
            return editor.hasUnsavedChanges || editor.isBusy
        }
    }

    static func stopBarcodeWork(_ state: inout State, matching workID: UUID? = nil) -> Effect<Action> {
        var effects: [Effect<Action>] = []
        for id in state.path.ids {
            guard var search = state.path[id: id, case: \.addFood],
                  let activeID = search.barcode.activeWorkID,
                  workID == nil || workID == activeID else { continue }
            let effect = FoodSearch.stopBarcodeWork(&search)
            state.path[id: id, case: \.addFood] = search
            effects.append(effect.map { .path(.element(id: id, action: .addFood($0))) })
        }
        return .merge(effects)
    }

    private func openAdHoc(
        _ entry: FoodCreationEntry,
        date: LocalDiaryDate,
        slot: MealSlot?,
        generation: UInt64,
        state: inout State,
    ) -> Effect<Action> {
        guard generation == state.sessionGeneration,
              state.sheet == nil, state.pendingFoodLogFeedback == nil else { return .none }
        state.sheet = .foodCreation(CustomFoodCreate.State(
            entry: entry,
            accountID: state.accountID,
            generation: generation,
            today: state.today,
            logContext: LibraryLogContext(date: date, mealSlot: slot),
            presentationID: uuid(),
        ))
        return Self.stopBarcodeWork(&state)
    }
}

extension DiaryTab.Path.State: Equatable {}
extension DiaryTab.Path.State: Sendable {}
extension DiaryTab.Path.Action: Sendable {}

public extension DiaryTab {
    struct Content: View {
        @Bindable private var store: StoreOf<DiaryTab>
        @Environment(\.paneLayout) private var paneLayout

        public init(store: StoreOf<DiaryTab>) {
            self.store = store
        }

        public var body: some View {
            Group {
                if paneLayout == .twoPane {
                    split
                } else {
                    NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                        diaryRoot(opensNutrition: true, selectedLogID: nil)
                            .adaptiveContentWidth(720)
                    } destination: { pathStore in
                        destinationView(pathStore, contentWidth: 720, presentation: .page)
                    }
                }
            }
            .sheet(
                item: $store.scope(state: \.sheet, action: \.sheet),
                onDismiss: { store.send(.sheetDidDismiss) },
                content: { WindowSheet.Content(store: $0) },
            )
        }

        private func diaryRoot(opensNutrition: Bool, selectedLogID: String?) -> some View {
            DiaryDay.Content(
                store: store.scope(state: \.diary, action: \.diary),
                onOpenSettings: { store.send(.openSettingsTapped($0)) },
                // In the two-pane layout the trailing pane already shows
                // nutrition, so the leading column needs no toolbar button.
                onOpenNutrition: opensNutrition ? { store.send(.openNutrition) } : nil,
                selectedLogID: selectedLogID,
            )
        }

        /// The row open in the log editor on top of the context stack.
        private var editedLogID: String? {
            guard let last = store.path.last,
                  case let .logEditor(editor) = last
            else { return nil }
            return editor.logID
        }

        /// Landscape: Diary column beside a context column. Only the
        /// trailing stack is path-bound, so rotation into portrait restores
        /// the identical pushed context. TwoPane keeps opaque grouped
        /// colours that a sidebar split would grey out.
        private var split: some View {
            TwoPane(leadingWidth: 480) {
                NavigationStack {
                    diaryRoot(opensNutrition: false, selectedLogID: editedLogID)
                        .adaptiveContentWidth(720)
                }
            } trailing: {
                NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                    contextRoot
                } destination: { pathStore in
                    destinationView(pathStore, contentWidth: 560, presentation: .pane)
                }
            }
            .onAppear { store.send(.contextPaneVisibilityChanged(true)) }
            .onDisappear { store.send(.contextPaneVisibilityChanged(false)) }
        }

        @ViewBuilder
        private var contextRoot: some View {
            if let nutritionStore = store.scope(state: \.contextNutrition, action: \.contextNutrition) {
                NutritionDetails.Content(store: nutritionStore)
                    .adaptiveContentWidth(560)
            } else {
                // No context is open yet and the idle nutrition has not been
                // created, so show a loading placeholder filling the pane.
                ContentState(kind: .loading(message: nil))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("diary.detail.empty")
                    .background(Color(uiColor: .systemGroupedBackground))
            }
        }

        @ViewBuilder
        private func destinationView(
            _ pathStore: StoreOf<Path>,
            contentWidth: CGFloat,
            presentation: EditorPresentation,
        ) -> some View {
            switch pathStore.case {
            case let .addFood(searchStore):
                FoodSearch.Content(
                    store: searchStore,
                    isAddFoodPage: true,
                    onOpenMeals: {
                        store.send(.openMeals(
                            date: searchStore.originDate,
                            mealSlot: searchStore.originMealSlot,
                        ))
                    },
                    onStopBarcode: { store.send(.stopAddFoodBarcode(workID: $0)) },
                )
                .adaptiveContentWidth(contentWidth, background: Color(uiColor: .systemBackground))
            case let .logEditor(editorStore):
                FoodLogEntry.Content(
                    store: editorStore,
                    presentation: presentation,
                )
                .adaptiveContentWidth(contentWidth)
            case let .nutrition(nutritionStore):
                // Grouped page + white GroupBox cards, matching Diary's
                // grouped page with white section cards.
                NutritionDetails.Content(store: nutritionStore)
                    .adaptiveContentWidth(contentWidth)
            }
        }
    }
}
