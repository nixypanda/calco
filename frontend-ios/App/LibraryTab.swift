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
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        switch action {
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
            state.library.today = today
            return .none

        case .library, .meals, .delegate:
            return .none
        }
    }
}

public extension LibraryTab {
    struct Content: View {
        @Bindable private var store: StoreOf<LibraryTab>
        @Environment(\.paneLayout) private var paneLayout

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
            if paneLayout != .stack {
                split
            } else {
                compact
            }
        }

        @ViewBuilder
        private var compact: some View {
            switch store.segment {
            case .foods:
                NavigationStack(path: $store.scope(state: \.library.path, action: \.library.path)) {
                    Library.Content(store: store.scope(state: \.library, action: \.library))
                        .toolbar {
                            ToolbarItem(placement: .principal) {
                                LibrarySegmentPicker(selection: segmentBinding)
                            }
                        }
                } destination: { pathStore in
                    foodDestination(pathStore, isPane: false)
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
                        isSidebar: true,
                        selectedID: store.library.selectedFoodID,
                    )
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            LibrarySegmentPicker(selection: segmentBinding)
                        }
                    }
                }
            } detail: {
                NavigationStack(path: $store.scope(state: \.library.path, action: \.library.path)) {
                    ContentState(kind: .empty(
                        title: String(localized: "library.detail.empty.title"),
                        message: String(localized: "library.detail.empty.message"),
                        systemImage: "books.vertical",
                        action: nil,
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("library.detail.empty")
                    .background(Color(uiColor: .systemGroupedBackground))
                } destination: { pathStore in
                    foodDestination(pathStore, isPane: true)
                }
            }
        }

        @ViewBuilder
        private func foodDestination(
            _ pathStore: StoreOf<LibraryPath>,
            isPane: Bool,
        ) -> some View {
            switch pathStore.case {
            case let .detail(child):
                CustomFoodShow.Content(store: child)
                    // The detail loads on appear; a replaced detail must be a new view.
                    .id(child.presentationID)
                    .adaptiveContentWidth(560)
                    // In a pane the only thing behind a lone detail is the empty state.
                    .navigationBarBackButtonHidden(child.isDeleting || isPane)
            case let .editor(child):
                FoodEditor.Content(store: child, presentation: isPane ? .pane : .page)
                    .adaptiveContentWidth(560)
            case let .creation(child):
                CustomFoodCreate.Content(store: child, presentation: isPane ? .pane : .page)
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
