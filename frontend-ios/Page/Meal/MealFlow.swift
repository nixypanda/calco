import ComposableArchitecture
import Foundation
import SwiftUI

// Root Meals flow. It owns the list and a typed navigation stack so the host
// can compose one `StoreOf<MealFlow>` inside the window store. All
// cross-feature coordination is delegated with the captured context/generation.

@Reducer
public enum MealsPath {
    case detail(MealShow)
    case editor(MealForm)

    /// Use CasePathable's Sendable closure-based paths instead of the reducer
    /// macro's enum-constructor function references.
    @CasePathable
    @dynamicMemberLookup
    public enum CaseScope: ComposableArchitecture._CaseScopeProtocol {
        case detail(StoreOf<MealShow>)
        case editor(StoreOf<MealForm>)
    }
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
        ) {
            self.context = context
            list = MealList.State(context: context)
            if let initialMealID {
                path.append(.detail(MealShow.State(
                    context: context,
                    mealID: initialMealID,
                    initialPortion: initialPortion,
                )))
            }
        }

        public var isAtRoot: Bool {
            path.isEmpty
        }

        /// True while any write owned by this flow can still deliver a Diary
        /// fanout (list quick-add, meal detail log/delete, meal editor save).
        /// The view uses this to block user-driven dismissal; a dirty editor is
        /// handled by its own discard guard and is deliberately not a write.
        public var isWriteInFlight: Bool {
            if hasPendingMutationDelivery {
                return true
            }
            // Child latches stay set from the raw terminal response through
            // their delegate, so the handoff here has no idle window.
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
        case back
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case logged(MealsLoggedPayload)
        case deleted(mealID: String, generation: UInt64, presentationID: UUID)
        case sessionExpired(generation: UInt64, presentationID: UUID)
        case close(generation: UInt64, presentationID: UUID)
        case back(generation: UInt64, presentationID: UUID)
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

            case .back:
                return .send(.delegate(.back(
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .list(.delegate(.openDetail(mealID, _, generation, presentationID))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                state.path.append(.detail(MealShow.State(
                    context: state.context,
                    mealID: mealID,
                )))
                return .none

            case let .list(.delegate(.openEditor(id, _, _, generation, presentationID))):
                guard Self.isAuthorized(state, generation: generation, presentationID: presentationID) else {
                    return .none
                }
                let mode: MealEditorMode = id.isEmpty ? .create : .edit(id: id)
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

            case let .path(.element(id: _, action: .editor(.delegate(.dirtyChanged(dirty))))):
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
                // Release the dismissal latch only after the final flow-level
                // fanout action has been processed by this reducer.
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

    private static func isAuthorized(_ state: State, generation: UInt64, presentationID: UUID) -> Bool {
        generation == state.context.generation && presentationID == state.context.id
    }
}

public extension MealFlow {
    struct Content: View {
        @Bindable private var store: StoreOf<MealFlow>
        /// A modal sheet root owns Close; pushed Library pages keep only system Back.
        private let showsClose: Bool
        /// Management (Library hub) hosting uses one stack: this flow's stack is the
        /// only NavigationStack, so its root needs an explicit Back to the hub.
        /// Nil for the sheet/pushed variants, whose dismissal is owned by the host.
        private let onRootBack: (() -> Void)?

        private var libraryBackPlacement: ToolbarItemPlacement {
            #if os(iOS)
                .navigationBarLeading
            #else
                .navigation
            #endif
        }

        public init(
            store: StoreOf<MealFlow>,
            showsClose: Bool = false,
            onRootBack: (() -> Void)? = nil,
        ) {
            self.store = store
            self.showsClose = showsClose
            self.onRootBack = onRootBack
        }

        public var body: some View {
            NavigationStack(path: $store.scope(\.path, action: \.path)) {
                MealList.Content(
                    store: store.scope(state: \.list, action: \.list),
                    showsAddButton: store.isAtRoot,
                    dismissalLocked: store.isWriteInFlight,
                )
                .toolbar {
                    if showsClose, store.isAtRoot {
                        ToolbarItem(placement: .cancellationAction) {
                            Button {
                                store.send(.close)
                            } label: {
                                Label(String(localized: "meals.common.close"), systemImage: "xmark")
                            }
                            // Closing the sheet removes the flow child; a list
                            // quick-add (or any child write) must deliver its
                            // fanout before that can happen.
                            .disabled(store.isWriteInFlight)
                            .accessibilityIdentifier("meals.close")
                        }
                    }
                    if let onRootBack, store.isAtRoot {
                        ToolbarItem(placement: libraryBackPlacement) {
                            Button {
                                onRootBack()
                            } label: {
                                Label("Library", systemImage: "chevron.left")
                            }
                            // Same write lock as Close/sheet dismissal: a queued
                            // fanout must reach the parent before the child is removed.
                            .disabled(store.isWriteInFlight)
                            .accessibilityLabel("Library")
                            .accessibilityIdentifier("meals.library.back")
                        }
                    }
                }
            } destination: { store in
                switch store.case {
                case let .detail(detailStore):
                    MealShow.Content(store: detailStore)
                        // The detail is pushed inside this stack. A delete (or a
                        // held log) must not be interrupted by native Back before
                        // its delegate reaches the parent.
                        .navigationBarBackButtonHidden(detailStore.isWriteInFlight)
                case let .editor(editorStore):
                    // MealForm.Content already hides the system Back and shows
                    // its own custom Back for `hasUnsavedChanges || isSaving` (its
                    // full busy set). Applying an outer
                    // `.navigationBarBackButtonHidden(isWriteInFlight)` here
                    // OVERRODE that when dirty-but-not-saving, so BOTH the system
                    // chevron and the editor's custom chevron appeared. Leave the
                    // editor's own guard as the single authority.
                    MealForm.Content(store: editorStore)
                }
            }
            // Sheet-level dismissal covers every screen in the flow, including a
            // list quick-add at the root. Write-free and dirty-editor behavior is
            // untouched; the editor keeps its own discard guard.
            .interactiveDismissDisabled(store.isWriteInFlight)
        }
    }
}
