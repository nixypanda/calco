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
            guard generation == state.sessionGeneration else { return .none }
            guard Self.canReplaceSheet(state.sheet) else { return .none }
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
            guard Self.canReplaceSheet(state.sheet) else { return .none }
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
            guard Self.canReplaceSheet(state.sheet) else { return .none }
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
                      case .foodLog? = state.sheet
                else {
                    return .none
                }
                state.sheet = nil
                let log = submission.log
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

        case .search, .sheet, .delegate:
            return .none
        }
    }

    /// Beside the results, another entry replaces an idle log form (dropping its
    /// typed amount/note like Cancel). While a write is running or being
    /// delivered the form must stay, so a busy form blocks every replacement.
    private static func canReplaceSheet(_ sheet: WindowSheet.State?) -> Bool {
        switch sheet {
        case nil: true
        case let .foodLog(current)? where !current.isBusy: true
        default: false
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
              Self.canReplaceSheet(state.sheet) else { return .none }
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

/// The current layout for closures that outlive the view value that made them.
private final class PaneLayoutBox {
    var isTwoPane = false
}

public extension SearchTab {
    struct Content: View {
        @Bindable private var store: StoreOf<SearchTab>
        @Environment(\.paneLayout) private var paneLayout
        @SwiftUI.State private var layoutBox = PaneLayoutBox()

        public init(store: StoreOf<SearchTab>) {
            self.store = store
        }

        public var body: some View {
            Group {
                if paneLayout == .twoPane {
                    split
                } else {
                    NavigationStack { searchRoot }
                }
            }
            .sheet(
                item: sheetItem,
                content: { WindowSheet.Content(store: $0) },
            )
        }

        private var searchRoot: some View {
            FoodSearch.Content(
                store: store.scope(state: \.search, action: \.search),
                keepsScopesVisible: true,
                onOpenMeals: { store.send(.openMeals) },
            )
            .adaptiveContentWidth(720, background: Color(uiColor: .systemBackground))
        }

        /// Landscape: results beside the log form, mirroring Diary's split.
        private var split: some View {
            TwoPane(leadingWidth: 480) {
                NavigationStack { searchRoot }
            } trailing: {
                if let logStore = logFormStore {
                    FoodLogCreate.Content(store: logStore, onCancel: { store.send(.sheet(.dismiss)) })
                        // The form loads on appear, so each food needs its own identity.
                        .id(logStore.presentationID)
                } else {
                    emptyPane
                }
            }
        }

        private var presentedSheet: Binding<StoreOf<WindowSheet>?> {
            $store.scope(state: \.sheet, action: \.sheet)
        }

        private var logFormStore: StoreOf<FoodLogCreate>? {
            guard let sheet = presentedSheet.wrappedValue,
                  case let .foodLog(child) = sheet.case else { return nil }
            return child
        }

        /// Everything except the log form, which the trailing pane shows. A
        /// presentation keeps the binding it was created with, so this one is
        /// used in every layout and reads the layout at call time: otherwise
        /// the dismissal caused by moving the form into the pane would clear it.
        private var sheetItem: Binding<StoreOf<WindowSheet>?> {
            let layout = layoutBox
            layout.isTwoPane = paneLayout == .twoPane
            return Binding(
                get: { layout.isTwoPane && logFormStore != nil ? nil : presentedSheet.wrappedValue },
                set: { newValue in
                    // Moving the form into the pane hides the sheet; that is not a cancel.
                    if newValue == nil, layout.isTwoPane, logFormStore != nil {
                        return
                    }
                    presentedSheet.wrappedValue = newValue
                },
            )
        }

        private var emptyPane: some View {
            ContentState(kind: .empty(
                title: String(localized: "search.detail.empty.title"),
                message: String(localized: "search.detail.empty.message"),
                systemImage: "magnifyingglass",
                action: nil,
            ))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("search.detail.empty")
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }
}
