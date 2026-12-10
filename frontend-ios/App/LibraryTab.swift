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
            guard mode.isCreate, generation == state.sessionGeneration else { return .none }
            state.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .editor,
                accountID: state.accountID,
                generation: generation,
                today: state.today,
                logContext: LibraryLogContext(date: date, mealSlot: slot),
                presentationID: presentationID,
                editorMode: mode,
            ))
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
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
                if horizontalSizeClass == .regular, !dynamicTypeSize.isAccessibilitySize {
                    split
                } else {
                    compact
                        .onAppear { store.send(.library(.editorSaveReturnsToDetailChanged(false))) }
                }
            }
            .sheet(item: $store.scope(state: \.sheet, action: \.sheet)) {
                WindowSheet.Content(store: $0)
            }
        }

        @ViewBuilder
        private var compact: some View {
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

        @ViewBuilder
        private var split: some View {
            switch store.segment {
            case .foods:
                foodsSplit
            case .meals:
                mealsSplit
            }
        }

        private var foodsSplit: some View {
            SidebarSplit {
                NavigationStack {
                    Library.Content(
                        store: store.scope(state: \.library, action: \.library),
                        hidesNavigationDestinations: true,
                        isSidebar: true,
                        selectedID: store.library.detail?.foodID,
                    )
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            LibrarySegmentPicker(selection: segmentBinding)
                        }
                    }
                }
            } detail: {
                NavigationStack {
                    foodsDetail
                }
                .onAppear { store.send(.library(.editorSaveReturnsToDetailChanged(true))) }
            }
        }

        @ViewBuilder
        private var foodsDetail: some View {
            if let editorStore = store.scope(state: \.library, action: \.library)
                .scope(state: \.editor, action: \.editor)
            {
                FoodEditor.Content(store: editorStore, showsSplitCancel: true)
                    .adaptiveContentWidth(560)
            } else if let detailStore = store.scope(state: \.library, action: \.library)
                .scope(state: \.detail, action: \.detail)
            {
                CustomFoodShow.Content(store: detailStore)
                    .adaptiveContentWidth(560)
            } else {
                ContentState(kind: .empty(
                    title: String(localized: "library.detail.empty.title"),
                    message: String(localized: "library.detail.empty.message"),
                    systemImage: "books.vertical",
                    action: nil,
                ))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("library.detail.empty")
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }

        private var mealsSplit: some View {
            // The flow owns its path binding, so the split lives in
            // MealFlow.Content where the detail stack can share it.
            MealFlow.Content(
                store: store.scope(state: \.meals, action: \.meals),
                librarySegment: segmentBinding,
                isSplitPresentation: true,
            )
        }
    }
}
