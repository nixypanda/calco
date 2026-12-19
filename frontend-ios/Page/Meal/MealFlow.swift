import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public enum MealsPath {
    case detail(MealShow)
    case editor(MealForm)
}

extension MealsPath.State: Equatable {}
extension MealsPath.State: Sendable {}
extension MealsPath.Action: Sendable {}

@Reducer
public struct MealFlow {
    @ObservableState
    public struct State: Equatable {
        public let context: MealsCaptureContext
        public var list: MealList.State
        public var path: StackState<MealsPath.State> = StackState()
        public var hasDirtyEditor = false
        /// Ephemeral, non-durable: latched when a child emits a successful
        /// `.logged` delegate and cleared when this flow's own `.logged`
        /// delegate is processed. Keeps the sheet dismissal guard latched until
        /// the parent has the fanout action in hand.
        public var hasPendingMutationDelivery = false

        public init(
            context: MealsCaptureContext,
            initialMealID: String? = nil,
            initialPortion: NutritionQuantity? = nil,
            initialMealName: String? = nil,
        ) {
            self.context = context
            list = MealList.State(context: context)
            if let initialMealID {
                path.append(.detail(MealShow.State(
                    context: context,
                    mealID: initialMealID,
                    mealName: initialMealName,
                    initialPortion: initialPortion,
                )))
            }
        }

        public var isAtRoot: Bool {
            path.isEmpty
        }

        /// The single dismissal authority for a Meals host. A dirty editor is
        /// not a write, but it must still survive a gesture dismissal: the
        /// editor owns the discard confirmation, so the host only blocks the
        /// gesture while the editor can still lose work.
        public var isDismissalLocked: Bool {
            isWriteInFlight || hasDirtyEditor
        }

        /// True while any write owned by this flow can still deliver a Diary
        /// fanout (list quick-add, meal detail log/delete, meal editor save).
        /// The view uses this to block user-driven dismissal; a dirty editor is
        /// handled by its own discard guard and is deliberately not a write.
        public var isWriteInFlight: Bool {
            if hasPendingMutationDelivery {
                return true
            }
            if list.isWriteInFlight {
                return true
            }
            for entry in path {
                switch entry {
                case let .detail(detail) where detail.isWriteInFlight:
                    return true
                case let .editor(editor) where editor.isWriteInFlight:
                    return true
                default:
                    break
                }
            }
            return false
        }
    }

    public enum Action: Sendable {
        case list(MealList.Action)
        case path(StackActionOf<MealsPath>)
        case close
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case logged(MealsLoggedPayload)
        case deleted(mealID: String, generation: UInt64, presentationID: UUID)
        case sessionExpired(generation: UInt64, presentationID: UUID)
        case close(generation: UInt64, presentationID: UUID)
        case dirtyChanged(Bool, generation: UInt64, presentationID: UUID)
    }

    public init() {}

    public var body: some Reducer<State, Action> {
        Scope(state: \.list, action: \.list) {
            MealList()
        }
        Reduce { state, action in
            switch action {
            case .close:
                return .send(.delegate(.close(
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .list(.delegate(.openDetail(mealID, _, generation, presentationID))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID),
                      !Self.hasLeaveGuardedEditor(state),
                      !Self.hasWriteInFlightInPath(state),
                      !Self.isExactlyDetail(state, mealID: mealID)
                else {
                    return .none
                }
                // Clearing first keeps one element in the split instead of
                // building a hidden stack behind each tap (F14).
                state.path.removeAll()
                state.path.append(.detail(MealShow.State(
                    context: state.context,
                    mealID: mealID,
                )))
                return .none

            case let .list(.delegate(.openEditor(id, _, _, generation, presentationID))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID),
                      !Self.hasLeaveGuardedEditor(state),
                      !Self.hasWriteInFlightInPath(state)
                else {
                    return .none
                }
                let mode: MealEditorMode = id.isEmpty ? .create : .edit(id: id)
                state.path.removeAll()
                state.path.append(.editor(MealForm.State(
                    context: state.context,
                    mode: mode,
                )))
                return .none

            case let .list(.delegate(.logged(payload))):
                guard Self.isAuthorized(
                    state,
                    generation: payload.generation,
                    presentationID: payload.presentationID,
                ) else { return .none }
                state.hasPendingMutationDelivery = true
                return .send(.delegate(.logged(payload)))

            case let .list(.delegate(.deleted(mealID, generation, presentationID))):
                guard Self.isAuthorized(
                    state,
                    generation: generation,
                    presentationID: presentationID,
                ) else { return .none }
                // A list delete is already at the root; only fan out the
                // Diary-owner mutation and refresh. Never pop a pushed detail
                // or editor that may have been opened while the DELETE was in
                // flight.
                return .concatenate(
                    .send(.delegate(.deleted(
                        mealID: mealID,
                        generation: generation,
                        presentationID: presentationID,
                    ))),
                    .send(.list(.refresh)),
                )

            case let .list(.delegate(.sessionExpired(generation, presentationID))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                return .send(.delegate(.sessionExpired(
                    generation: generation, presentationID: presentationID,
                )))

            case let .path(.element(id: _, action: .detail(.delegate(.edit(meal, _, generation, presentationID))))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                state.path.append(.editor(MealForm.State(
                    context: state.context,
                    mode: .edit(id: meal.id),
                )))
                return .none

            case let .path(.element(id: _, action: .detail(.delegate(.deleted(mealID, generation, presentationID))))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                if !state.path.isEmpty {
                    state.path.removeLast()
                }
                return .merge(
                    .send(.list(.refresh)),
                    .send(.delegate(.deleted(
                        mealID: mealID, generation: generation, presentationID: presentationID,
                    ))),
                )

            case let .path(.element(id: _, action: .detail(.delegate(.logged(payload))))):
                guard Self.isAuthorized(
                    state,
                    generation: payload.generation,
                    presentationID: payload.presentationID,
                ) else { return .none }
                state.hasPendingMutationDelivery = true
                return .send(.delegate(.logged(payload)))

            case let .path(.element(id: _, action: .detail(.delegate(.sessionExpired(generation, presentationID))))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                return .send(.delegate(.sessionExpired(
                    generation: generation, presentationID: presentationID,
                )))

            case let .path(.element(id: _, action: .editor(.delegate(.saved(meal, generation, presentationID))))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                let wasEditing: Bool = if let last = state.path.last {
                    switch last {
                    case let .editor(editor): editor.mode.mealID != nil
                    default: true
                    }
                } else {
                    true
                }
                if !state.path.isEmpty {
                    state.path.removeLast()
                }
                state.hasDirtyEditor = false
                if wasEditing {
                    // A new element, not an assignment into the old detail,
                    // is what makes it reload with the saved values (F13).
                    if let last = state.path.last {
                        switch last {
                        case .detail:
                            state.path.removeLast()
                            state.path.append(.detail(MealShow.State(
                                context: state.context,
                                mealID: meal.id,
                            )))
                        case .editor:
                            break
                        }
                    }
                    return .send(.list(.refresh))
                }
                state.path.append(.detail(MealShow.State(
                    context: state.context,
                    mealID: meal.id,
                )))
                return .send(.list(.refresh))

            case let .path(.element(id: _, action: .editor(.delegate(.cancelled(generation, presentationID))))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                if !state.path.isEmpty {
                    state.path.removeLast()
                }
                state.hasDirtyEditor = false
                return .none

            case let .path(.element(id: elementID, action: .editor(.delegate(.dirtyChanged(dirty))))):
                // Ignore stale updates for editors already popped (e.g. the
                // onDisappear recompute after a discard): resurrecting the
                // dirty flag would relock sheet dismissal forever.
                guard state.path[id: elementID, case: \.editor] != nil else { return .none }
                state.hasDirtyEditor = dirty
                return .send(.delegate(.dirtyChanged(
                    dirty,
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .path(.element(id: _, action: .editor(.delegate(.sessionExpired(generation, presentationID))))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                return .send(.delegate(.sessionExpired(
                    generation: generation, presentationID: presentationID,
                )))

            case let .delegate(delegate):
                if case .logged = delegate {
                    state.hasPendingMutationDelivery = false
                }
                return .none

            case .list, .path:
                return .none
            }
        }
        .forEach(\.path, action: \.path)
    }

    /// A dirty or saving editor anywhere in the path must not be buried by a
    /// new detail/editor from the split sidebar (mirrors Library/Diary).
    /// Derived from path elements, not the ephemeral dirty flag, so a merely
    /// covered editor still counts and a stale flag cannot block pushes.
    private static func hasLeaveGuardedEditor(_ state: State) -> Bool {
        state.path.contains { element in
            guard case let .editor(editor) = element else { return false }
            return editor.hasUnsavedChanges || editor.isSaving
        }
    }

    /// `hasLeaveGuardedEditor` does not cover a deleting/logging detail, so
    /// path writes must block replacement separately.
    private static func hasWriteInFlightInPath(_ state: State) -> Bool {
        state.path.contains { element in
            switch element {
            case let .detail(detail): detail.isWriteInFlight
            case let .editor(editor): editor.isWriteInFlight
            }
        }
    }

    private static func isExactlyDetail(_ state: State, mealID: String) -> Bool {
        guard state.path.count == 1, let first = state.path.first,
              case let .detail(detail) = first
        else { return false }
        return detail.mealID == mealID
    }

    private static func isAuthorized(_ state: State, generation: UInt64, presentationID: UUID) -> Bool {
        generation == state.context.generation && presentationID == state.context.id
    }
}

public extension MealFlow {
    struct Content: View {
        @Bindable private var store: StoreOf<MealFlow>
        private let showsClose: Bool
        private let librarySegment: Binding<LibrarySegment>?
        private let isSplitPresentation: Bool

        public init(
            store: StoreOf<MealFlow>,
            showsClose: Bool = false,
            librarySegment: Binding<LibrarySegment>? = nil,
            isSplitPresentation: Bool = false,
        ) {
            self.store = store
            self.showsClose = showsClose
            self.librarySegment = librarySegment
            self.isSplitPresentation = isSplitPresentation
        }

        public var body: some View {
            Group {
                if isSplitPresentation {
                    split
                } else {
                    NavigationStack(path: $store.scope(\.path, action: \.path)) {
                        mealList(showsSegmentPicker: store.isAtRoot)
                    } destination: { pathStore in
                        destinationView(pathStore)
                    }
                }
            }
            // One root-level dismissal lock for the whole host. The editor's
            // own `.interactiveDismissDisabled` is nested inside this stack and
            // cannot control the sheet, so the dirty editor is folded in here
            // while its discard confirmation stays the editor's single authority.
            .interactiveDismissDisabled(store.isDismissalLocked)
        }

        /// Library split: list column beside a detail stack bound to the same
        /// path, so the detail column shows path top (detail, then editor).
        private var split: some View {
            SidebarSplit {
                NavigationStack {
                    mealList(showsSegmentPicker: true)
                }
            } detail: {
                NavigationStack(path: $store.scope(\.path, action: \.path)) {
                    ContentState(kind: .empty(
                        title: String(localized: "meals.detail.empty.title"),
                        message: String(localized: "meals.detail.empty.message"),
                        systemImage: "fork.knife",
                        action: nil,
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("library.meals.detail.empty")
                    .background(Color(uiColor: .systemGroupedBackground))
                } destination: { pathStore in
                    destinationView(pathStore, contentWidth: 560, isPane: true)
                }
            }
        }

        /// The meal whose detail or editor is the first path element, for
        /// the sidebar highlight.
        private var selectedMealID: String? {
            guard let first = store.path.first else { return nil }
            switch first {
            case let .detail(detail): return detail.mealID
            case let .editor(editor): return editor.mode.mealID
            }
        }

        private func mealList(showsSegmentPicker: Bool) -> some View {
            MealList.Content(
                store: store.scope(state: \.list, action: \.list),
                showsAddButton: isSplitPresentation || store.isAtRoot,
                dismissalLocked: store.isDismissalLocked,
                isSidebar: isSplitPresentation,
                selectedID: selectedMealID,
            )
            .toolbar {
                if showsSegmentPicker {
                    if let librarySegment {
                        ToolbarItem(placement: .principal) {
                            LibrarySegmentPicker(selection: librarySegment)
                        }
                    }
                    if showsClose {
                        ToolbarItem(placement: .cancellationAction) {
                            Button {
                                store.send(.close)
                            } label: {
                                Label(String(localized: "meals.common.close"), systemImage: "xmark")
                            }
                            .disabled(store.isDismissalLocked)
                            .accessibilityIdentifier("meals.close")
                        }
                    }
                }
            }
        }

        @ViewBuilder
        private func destinationView(
            _ pathStore: StoreOf<MealsPath>,
            contentWidth: CGFloat = 560,
            isPane: Bool = false,
        ) -> some View {
            switch pathStore.case {
            case let .detail(detailStore):
                // In a pane there is nothing meaningful to go back to, so
                // Back is hidden for any detail there.
                MealShow.Content(store: detailStore)
                    // The detail loads on appear; a replaced detail must be a new view.
                    .id(ObjectIdentifier(detailStore))
                    .adaptiveContentWidth(contentWidth)
                    .navigationBarBackButtonHidden(
                        detailStore.isWriteInFlight || isPane,
                    )
            case let .editor(editorStore):
                // MealForm.Content already hides the system Back and shows
                // its own custom Back for `hasUnsavedChanges || isSaving` (its
                // full busy set). Applying an outer
                // `.navigationBarBackButtonHidden(isWriteInFlight)` here
                // OVERRODE that when dirty-but-not-saving, so BOTH the system
                // chevron and the editor's custom chevron appeared. Leave the
                // editor's own guard as the single authority.
                MealForm.Content(store: editorStore, presentation: isPane ? .pane : .page)
                    .adaptiveContentWidth(contentWidth)
            }
        }
    }
}
