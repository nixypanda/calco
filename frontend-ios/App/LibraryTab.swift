import ComposableArchitecture
import SwiftUI

@Reducer
public struct LibraryTab {
    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public let accountID: String
        public var today: LocalDiaryDate
        public var segment: LibrarySegment = .foods
        public var library: Library.State
        public var meals: MealFlow.State
        @Presents public var sheet: WindowSheet.State?

        public init(
            sessionGeneration: UInt64,
            accountID: String,
            today: LocalDiaryDate,
            libraryPresentationID: UUID,
            mealsContextID: UUID,
        ) {
            self.sessionGeneration = sessionGeneration
            self.accountID = accountID
            self.today = today
            library = Library.State(
                accountID: accountID,
                generation: sessionGeneration,
                logContext: LibraryLogContext(date: today),
                today: today,
                presentationID: libraryPresentationID,
            )
            meals = MealFlow.State(context: MealsCaptureContext(
                id: mealsContextID,
                date: today,
                mealSlot: nil,
                accountID: accountID,
                generation: sessionGeneration,
                origin: .library,
            ))
        }
    }

    public enum Action: Sendable {
        case library(Library.Action)
        case meals(MealFlow.Action)
        case sheet(PresentationAction<WindowSheet.Action>)
        case segmentChanged(LibrarySegment)
        case todayChanged(LocalDiaryDate)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case diaryMutated(DiaryMutationDelivery)
        case sessionExpired
    }

    public var body: some ReducerOf<Self> {
        Scope(state: \.library, action: \.library) {
            Library()
        }
        Scope(state: \.meals, action: \.meals) {
            MealFlow()
        }
        Reduce(core)
            .ifLet(\.$sheet, action: \.sheet)
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .library(.delegate(.openEditor(mode, date, slot, generation, presentationID))):
            var foodCreation = CustomFoodCreate.State(
                entry: .barcode(""),
                accountID: state.accountID,
                generation: generation,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: slot),
                presentationID: presentationID,
            )
            foodCreation.editor = FoodEditor.State(
                mode: mode,
                accountID: state.accountID,
                generation: generation,
                presentationID: presentationID,
            )
            state.sheet = .foodCreation(foodCreation)
            return .none

        case let .library(.delegate(.openCreation(entry, date, slot, generation, presentationID))):
            state.sheet = .foodCreation(CustomFoodCreate.State(
                entry: entry,
                accountID: state.accountID,
                generation: generation,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: slot),
                presentationID: presentationID,
            ))
            return .none

        case .library(.delegate(.sessionExpired)):
            return .send(.delegate(.sessionExpired))

        case let .meals(.delegate(.logged(payload))):
            return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                generation: payload.generation,
                drafts: payload.drafts,
                logs: payload.logs,
            ))))

        case .meals(.delegate(.sessionExpired)):
            return .send(.delegate(.sessionExpired))

        case let .segmentChanged(segment):
            state.segment = segment
            return .none

        case let .todayChanged(today):
            state.today = today
            return .none

        case let .sheet(.presented(.foodCreation(action))):
            switch action {
            case let .delegate(.foodSaved(id, _, _)):
                return .send(.library(.foodSaved(id: id)))
            case .delegate(.finished):
                state.sheet = nil
            case let .delegate(.logged(event)):
                return .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                    generation: state.sessionGeneration,
                    drafts: event.drafts,
                    logs: event.logs,
                ))))
            case .delegate(.sessionExpired):
                return .send(.delegate(.sessionExpired))
            default:
                break
            }
            return .none

        case .sheet, .library, .meals, .delegate:
            return .none
        }
    }
}

public extension LibraryTab {
    struct Content: View {
        @Bindable private var store: StoreOf<LibraryTab>

        private var segmentBinding: Binding<LibrarySegment> {
            Binding(
                get: { store.segment },
                set: { store.send(.segmentChanged($0)) },
            )
        }

        public init(store: StoreOf<LibraryTab>) {
            self.store = store
        }

        public var body: some View {
            Group {
                switch store.segment {
                case .foods:
                    NavigationStack {
                        Library.Content(store: store.scope(state: \.library, action: \.library))
                            .toolbar {
                                ToolbarItem(placement: .principal) {
                                    LibrarySegmentPicker(selection: segmentBinding)
                                }
                            }
                    }
                case .meals:
                    MealFlow.Content(
                        store: store.scope(state: \.meals, action: \.meals),
                        librarySegment: segmentBinding,
                    )
                }
            }
            .sheet(item: $store.scope(state: \.sheet, action: \.sheet)) {
                WindowSheet.Content(store: $0)
            }
        }
    }
}
