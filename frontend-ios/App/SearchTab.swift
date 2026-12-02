import ComposableArchitecture
import SwiftUI

@Reducer
public struct SearchTab {
    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public let accountID: String
        public var today: LocalDiaryDate
        public var search: FoodSearch.State
        @Presents public var sheet: WindowSheet.State?
        var pendingFoodLogFeedback: FoodLog?
        var pendingFoodLogFeedbackOwnerID: UUID?

        public init(
            sessionGeneration: UInt64,
            accountID: String,
            today: LocalDiaryDate,
            search: FoodSearch.State? = nil,
        ) {
            self.sessionGeneration = sessionGeneration
            self.accountID = accountID
            self.today = today
            self.search = search ?? FoodSearch.State(date: today, mealSlot: nil, generation: sessionGeneration)
        }
    }

    public enum Action: Sendable {
        case search(FoodSearch.Action)
        case sheet(PresentationAction<WindowSheet.Action>)
        case sheetDidDismiss
        case openMeals
        case todayChanged(LocalDiaryDate)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case diaryMutated(DiaryMutationDelivery)
        case foodLogged(FoodLog, presentation: FoodLogPresentation)
        case sessionExpired
    }

    @Dependency(\.uuid) var uuid

    public var body: some ReducerOf<Self> {
        Scope(state: \.search, action: \.search) {
            FoodSearch()
        }
        Reduce(core)
            .ifLet(\.$sheet, action: \.sheet)
    }

    private func core(state: inout State, action incoming: Action) -> Effect<Action> {
        // Scope reduces Search before this parent handles the same action.
        let action: Action = if case let .search(searchAction) = incoming,
                                let route = FoodSearch.takeBarcodeRoute(&state.search, action: searchAction)
        {
            .search(.delegate(route))
        } else {
            incoming
        }
        switch action {
        case let .search(.delegate(.selectedFood(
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
            return Self.stopBarcodeWork(&state)

        case let .search(.delegate(.selectedMeal(mealID, date, slot, quantity, _))):
            guard state.sheet == nil, state.pendingFoodLogFeedback == nil else { return .none }
            state.sheet = .meals(makeMealsState(
                state: state,
                date: date,
                slot: slot,
                mealID: mealID,
                portion: quantity,
            ))
            return Self.stopBarcodeWork(&state)

        case let .search(.delegate(.createAdHocWithAI(date, slot, generation))):
            return openAdHoc(
                .assistant(purpose: .adHocLog),
                date: date,
                slot: slot,
                generation: generation,
                state: &state,
            )

        case let .search(.delegate(.enterAdHocManually(date, slot, generation))):
            return openAdHoc(.adHocLog, date: date, slot: slot, generation: generation, state: &state)

        case .search(.delegate(.sessionExpired)):
            return .send(.delegate(.sessionExpired))

        case .openMeals:
            guard state.sheet == nil, state.pendingFoodLogFeedback == nil else { return .none }
            state.sheet = .meals(makeMealsState(
                state: state,
                date: state.search.originDate,
                slot: state.search.originMealSlot,
            ))
            return Self.stopBarcodeWork(&state)

        case let .todayChanged(today):
            state.today = today
            return .none

        case let .sheet(.presented(action)):
            switch action {
            case let .foodLog(.delegate(.logged(_, _, generation, submission))):
                guard generation == state.sessionGeneration,
                      submission.accountID == state.accountID,
                      case let .foodLog(foodLogState)? = state.sheet
                else {
                    return .none
                }
                state.sheet = nil
                let log = submission.log
                state.pendingFoodLogFeedback = log
                state.pendingFoodLogFeedbackOwnerID = foodLogState.presentationID
                let delivery = DiaryMutationDelivery(generation: generation, logs: [log])
                var effects: [Effect<Action>] = [.send(.delegate(.diaryMutated(delivery)))]
                if state.search.catalog.scope == .all || state.search.catalog.scope == .history {
                    effects.append(.send(.search(.history(.refreshRecents))))
                }
                return .concatenate(effects)
            case let .foodLog(.delegate(.sessionExpired(generation))):
                guard generation == state.sessionGeneration,
                      case .foodLog? = state.sheet
                else {
                    return .none
                }
                state.pendingFoodLogFeedback = nil
                state.pendingFoodLogFeedbackOwnerID = nil
                state.sheet = nil
                return .send(.delegate(.sessionExpired))
            case let .meals(.delegate(.logged(payload))):
                return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    drafts: payload.drafts,
                    logs: payload.logs,
                ))))
            case .meals(.delegate(.close)):
                state.sheet = nil
            case .meals(.delegate(.sessionExpired)):
                state.sheet = nil
                return .send(.delegate(.sessionExpired))
            case .foodCreation(.delegate(.foodSaved)):
                // The child follows this publish-only handoff with `.finished`.
                return .none
            case let .foodCreation(.delegate(.finished(generation, presentationID))):
                guard generation == state.sessionGeneration,
                      case let .foodCreation(creation)? = state.sheet,
                      creation.presentationID == presentationID else { return .none }
                state.sheet = nil
            case let .foodCreation(.delegate(.logged(event))):
                guard event.generation == state.sessionGeneration, event.accountID == state.accountID,
                      case let .foodCreation(creation)? = state.sheet,
                      creation.presentationID == event.presentationID else { return .none }
                return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    drafts: event.drafts,
                    logs: event.logs,
                ))))
            case let .foodCreation(.delegate(.sessionExpired(generation))):
                guard generation == state.sessionGeneration, case .foodCreation? = state.sheet else { return .none }
                state.sheet = nil
                return .send(.delegate(.sessionExpired))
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
            return .send(.delegate(.foodLogged(log, presentation: .search)))

        case .search, .sheet, .delegate:
            return .none
        }
    }

    static func stopBarcodeWork(_ state: inout State) -> Effect<Action> {
        FoodSearch.stopBarcodeWork(&state.search).map { .search($0) }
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

    private func makeMealsState(
        state: State,
        date: LocalDiaryDate,
        slot: MealSlot?,
        mealID: String? = nil,
        portion: NutritionQuantity? = nil,
    ) -> MealFlow.State {
        MealFlow.State(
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
        )
    }
}

public extension SearchTab {
    struct Content: View {
        @Bindable private var store: StoreOf<SearchTab>

        public init(store: StoreOf<SearchTab>) {
            self.store = store
        }

        public var body: some View {
            NavigationStack {
                FoodSearch.Content(
                    store: store.scope(state: \.search, action: \.search),
                    onOpenMeals: { store.send(.openMeals) },
                )
            }
            .sheet(
                item: $store.scope(state: \.sheet, action: \.sheet),
                onDismiss: { store.send(.sheetDidDismiss) },
                content: { WindowSheet.Content(store: $0) },
            )
        }
    }
}
