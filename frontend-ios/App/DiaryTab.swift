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
        var pendingFoodLogFeedback: FoodLog?
        var pendingFoodLogFeedbackOwnerID: UUID?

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
            )
        }
    }

    public enum Action: Sendable {
        case diary(DiaryDay.Action)
        case path(StackActionOf<Path>)
        case sheet(PresentationAction<WindowSheet.Action>)
        case sheetDidDismiss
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
        case openSettingsTapped
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(selectedDate: LocalDiaryDate)
        case openSettings
        case foodLogged(FoodLog, presentation: FoodLogPresentation)
    }

    @Dependency(\.uuid) var uuid

    public var body: some ReducerOf<Self> {
        Scope(state: \.diary, action: \.diary) {
            DiaryDay()
        }
        Reduce(core)
            .forEach(\.path, action: \.path)
            .ifLet(\.$sheet, action: \.sheet)
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        let selected = state.diary.selectedDate
        let expired = state.diary.diary.isSessionExpired
        switch action {
        case let .diary(.delegate(.addFood(slot, date, _))):
            guard !expired else { return .none }
            state.path.append(.addFood(FoodSearch.State(
                date: date,
                mealSlot: slot,
                generation: state.sessionGeneration,
            )))
            return .none

        case let .diary(.delegate(.openLogEditor(id, date, _))):
            guard !expired else { return .none }
            if let last = state.path.last,
               case let .logEditor(editor) = last,
               editor.logID == id
            {
                return .none
            }
            guard let log = state.diary.diary.visibleDay?.logs.first(where: { $0.id == id }) else {
                return .none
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
            return .none

        case let .diary(.delegate(.mutationNoticeReady(_, date, notice))):
            guard selected == date, !expired else { return .none }
            return .send(.diary(.diary(.showMutationNotice(
                generation: state.sessionGeneration,
                date: date,
                notice: notice,
            ))))

        case let .diary(.delegate(.sessionExpired(selectedDate, _))):
            return .send(.delegate(.sessionExpired(selectedDate: selectedDate)))

        case .openNutrition:
            state.path.append(.nutrition(NutritionDetails.State(
                date: selected,
                today: state.today,
                sessionGeneration: state.sessionGeneration,
            )))
            return .none

        case let .path(.element(id, action)):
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
            case let .logEditor(.delegate(.saved(_, logID, date, log, notice, _))):
                state.path.pop(from: id)
                return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    editor: .saved(originalID: logID, date: date, log: log, notice: notice),
                )))
            case let .logEditor(.delegate(.deleted(_, logID, date, notice, _))):
                state.path.pop(from: id)
                return .send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    editor: .deleted(id: logID, date: date, notice: notice),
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
                      case let .foodLog(foodLogState)? = state.sheet
                else {
                    return .none
                }
                let log = submission.log
                state.pendingFoodLogFeedback = log
                state.pendingFoodLogFeedbackOwnerID = foodLogState.presentationID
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
                state.pendingFoodLogFeedbackOwnerID = nil
                state.sheet = nil
                return .send(.delegate(.sessionExpired(selectedDate: selected)))
            default:
                break
            }
            return .none

        case .sheetDidDismiss:
            guard state.sheet == nil,
                  let log = state.pendingFoodLogFeedback,
                  state.pendingFoodLogFeedbackOwnerID != nil
            else {
                return .none
            }
            state.pendingFoodLogFeedback = nil
            var effects: [Effect<Action>] = []
            if log.logDate == selected {
                effects.append(.send(.diary(.highlightLog(id: log.id, date: log.logDate))))
            }
            effects.append(.send(.delegate(.foodLogged(log, presentation: .diaryAddFood))))
            return .concatenate(effects)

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

        case .openSettingsTapped:
            return .send(.delegate(.openSettings))

        case .diary, .path, .sheet, .delegate:
            return .none
        }
    }
}

extension DiaryTab.Path.State: Equatable {}
extension DiaryTab.Path.State: Sendable {}
extension DiaryTab.Path.Action: Sendable {}

public extension DiaryTab {
    struct Content: View {
        @Bindable private var store: StoreOf<DiaryTab>

        public init(store: StoreOf<DiaryTab>) {
            self.store = store
        }

        public var body: some View {
            NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                DiaryDay.Content(
                    store: store.scope(state: \.diary, action: \.diary),
                    onOpenSettings: { store.send(.openSettingsTapped) },
                    onOpenNutrition: { store.send(.openNutrition) },
                )
            } destination: { pathStore in
                switch pathStore.case {
                case let .addFood(searchStore):
                    FoodSearch.Content(
                        store: searchStore,
                        onOpenMeals: {
                            store.send(.openMeals(
                                date: searchStore.originDate,
                                mealSlot: searchStore.originMealSlot,
                            ))
                        },
                    )
                case let .logEditor(editorStore):
                    FoodLogEntry.Content(store: editorStore)
                case let .nutrition(nutritionStore):
                    NutritionDetails.Content(store: nutritionStore)
                }
            }
            .sheet(
                item: $store.scope(state: \.sheet, action: \.sheet),
                onDismiss: { store.send(.sheetDidDismiss) },
                content: { WindowSheet.Content(store: $0) },
            )
        }
    }
}
