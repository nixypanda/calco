import ComposableArchitecture
import SwiftUI

@Reducer
public struct SearchTab {
    @Reducer
    public enum Path {
        case foodDetail(FoodShow)
    }

    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public let accountID: String
        public var today: LocalDiaryDate
        public var search: FoodSearch.State
        public var path = StackState<Path.State>()
        @Presents public var sheet: WindowSheet.State?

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
        case path(StackActionOf<Path>)
        case sheet(PresentationAction<WindowSheet.Action>)
        case openMeals
        case todayChanged(LocalDiaryDate)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case diaryMutated(DiaryMutationDelivery)
        case sessionExpired
    }

    @Dependency(\.uuid) var uuid

    public var body: some ReducerOf<Self> {
        Scope(state: \.search, action: \.search) {
            FoodSearch()
        }
        Reduce(core)
            .forEach(\.path, action: \.path)
            .ifLet(\.$sheet, action: \.sheet)
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .search(.delegate(.selectedFood(foodID, date, slot, _))):
            state.path.append(.foodDetail(FoodShow.State(
                foodID: foodID,
                date: date,
                slot: slot,
                generation: state.sessionGeneration,
                accountID: state.accountID,
                presentationID: uuid(),
            )))
            return .none

        case let .search(.delegate(.selectedMeal(mealID, date, slot, quantity, _))):
            state.sheet = .meals(makeMealsState(
                state: state,
                date: date,
                slot: slot,
                mealID: mealID,
                portion: quantity,
            ))
            return .none

        case let .search(.delegate(.createCustomFoodDraft(barcode, date, slot, _))):
            guard state.sheet == nil else { return .none }
            state.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .assistant(purpose: .customFood, barcode: barcode),
                accountID: state.accountID,
                generation: state.sessionGeneration,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: slot),
                presentationID: uuid(),
            ))
            return .none

        case let .search(.delegate(.diaryMutated(drafts, logs, _))):
            return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                generation: state.sessionGeneration,
                drafts: drafts,
                logs: logs,
            ))))

        case .search(.delegate(.sessionExpired)):
            return .send(.delegate(.sessionExpired))

        case .search(.delegate(.diaryChanged)):
            return .none

        case .openMeals:
            state.sheet = .meals(makeMealsState(
                state: state,
                date: state.search.originDate,
                slot: state.search.originMealSlot,
            ))
            return .none

        case let .todayChanged(today):
            state.today = today
            return .none

        case let .path(.element(_, action)):
            switch action {
            case let .foodDetail(.delegate(.logged(date, _, _, _))):
                return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    invalidating: date,
                ))))
            case .foodDetail(.delegate(.sessionExpired)):
                return .send(.delegate(.sessionExpired))
            default:
                return .none
            }

        case let .sheet(.presented(action)):
            switch action {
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
            case .foodCreation(.delegate(.finished)):
                state.sheet = nil
            case let .foodCreation(.delegate(.logged(event))):
                return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    drafts: event.drafts,
                    logs: event.logs,
                ))))
            case .foodCreation(.delegate(.sessionExpired)):
                return .send(.delegate(.sessionExpired))
            default:
                break
            }
            return .none

        case .search, .path, .sheet, .delegate:
            return .none
        }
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

extension SearchTab.Path.State: Equatable {}
extension SearchTab.Path.State: Sendable {}
extension SearchTab.Path.Action: Sendable {}

public extension SearchTab {
    struct Content: View {
        @Bindable private var store: StoreOf<SearchTab>

        public init(store: StoreOf<SearchTab>) {
            self.store = store
        }

        public var body: some View {
            NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                FoodSearch.Content(
                    store: store.scope(state: \.search, action: \.search),
                    onOpenMeals: { store.send(.openMeals) },
                )
            } destination: { pathStore in
                switch pathStore.case {
                case let .foodDetail(foodStore):
                    FoodShow.Content(store: foodStore)
                }
            }
            .sheet(item: $store.scope(state: \.sheet, action: \.sheet)) {
                WindowSheet.Content(store: $0)
            }
        }
    }
}
