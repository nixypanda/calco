import ComposableArchitecture
import Foundation
import SwiftUI

public enum FoodCreationEntry: Equatable, Sendable {
    case adHocLog
    case editor
}

@Reducer
public struct CustomFoodCreate {
    @ObservableState
    public struct State: Equatable, Sendable {
        public let entry: FoodCreationEntry
        public let accountID: String
        public let sessionGeneration: UInt64
        public let today: LocalDiaryDate
        public let logContext: LibraryLogContext
        public let presentationID: UUID

        public var editor: FoodEditor.State?
        public var adHoc: FoodLogCreateAdHoc.State?

        var isSheetDismissalLocked: Bool {
            if editor?.isLeaveGuarded == true {
                return true
            }
            guard let adHoc else { return false }
            return adHoc.isWriteDeliveryLocked || adHoc.hasUnsavedChanges
        }

        /// A write is running or its result is being delivered: never leave.
        var isLeaveLocked: Bool {
            editor?.isSaving == true || editor?.savedFoodID != nil
                || adHoc?.isWriteDeliveryLocked == true
        }

        /// Leaving would lose typed work.
        var hasUnsavedWork: Bool {
            editor?.hasUnsavedChanges == true || adHoc?.hasUnsavedChanges == true
        }

        public init(
            entry: FoodCreationEntry,
            accountID: String,
            generation: UInt64,
            today: LocalDiaryDate,
            logContext: LibraryLogContext,
            presentationID: UUID = UUID(),
            editorMode: CustomFoodEditorMode = .create,
            barcode: String? = nil,
        ) {
            self.entry = entry
            self.accountID = accountID
            sessionGeneration = generation
            self.today = today
            self.logContext = logContext
            self.presentationID = presentationID

            switch entry {
            case .adHocLog:
                adHoc = FoodLogCreateAdHoc.State(
                    accountID: accountID,
                    generation: generation,
                    today: today,
                    logContext: logContext,
                    presentationID: presentationID,
                    allowsSavingFood: true,
                    barcode: barcode,
                )
            case .editor:
                editor = FoodEditor.State(
                    mode: editorMode,
                    accountID: accountID,
                    generation: generation,
                    presentationID: presentationID,
                )
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case editor(FoodEditor.Action)
        case adHoc(FoodLogCreateAdHoc.Action)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case foodSaved(id: String, generation: UInt64, presentationID: UUID)
        case finished(generation: UInt64, presentationID: UUID)
        case logged(event: LibraryLoggedEvent)
        case sessionExpired(generation: UInt64)
    }

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case let .editor(childAction):
                guard state.editor != nil else { return .none }
                switch childAction {
                case .delegate(.discarded):
                    guard let editor = state.editor,
                          !editor.isSaving, editor.savedFoodID == nil else { return .none }
                    return .send(.delegate(.finished(
                        generation: state.sessionGeneration, presentationID: state.presentationID,
                    )))
                case let .delegate(.saved(id, generation, presentationID)):
                    guard generation == state.sessionGeneration,
                          presentationID == state.presentationID
                    else {
                        return .none
                    }
                    return .concatenate(
                        .send(.delegate(.foodSaved(
                            id: id, generation: generation,
                            presentationID: presentationID,
                        ))),
                        .send(.delegate(.finished(
                            generation: generation, presentationID: presentationID,
                        ))),
                    )
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else {
                        return .none
                    }
                    return .send(.delegate(.sessionExpired(generation: generation)))
                default:
                    break
                }
                return .none

            case let .adHoc(childAction):
                guard state.adHoc != nil else { return .none }
                switch childAction {
                case let .delegate(.logged(event)):
                    guard event.generation == state.sessionGeneration,
                          event.accountID == state.accountID,
                          event.presentationID == state.presentationID
                    else {
                        return .none
                    }
                    return .concatenate(
                        .send(.delegate(.logged(event: event))),
                        .send(.delegate(.finished(
                            generation: event.generation, presentationID: state.presentationID,
                        ))),
                    )
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else {
                        return .none
                    }
                    return .send(.delegate(.sessionExpired(generation: generation)))
                default:
                    break
                }
                return .none

            case .delegate:
                return .none
            }
        }
        .ifLet(\.editor, action: \.editor) { FoodEditor() }
        .ifLet(\.adHoc, action: \.adHoc) { FoodLogCreateAdHoc() }
    }
}

public extension CustomFoodCreate {
    struct Content: View {
        @Bindable public var store: StoreOf<CustomFoodCreate>
        public var presentation: EditorPresentation = .sheet
        public var body: some View {
            switch store.entry {
            case .adHocLog:
                if let adHocStore = store.scope(state: \.adHoc, action: \.adHoc) {
                    FoodLogCreateAdHoc.Content(store: adHocStore, presentation: presentation)
                }
            case .editor:
                if let editorStore = store.scope(state: \.editor, action: \.editor) {
                    FoodEditor.Content(store: editorStore, presentation: presentation)
                        .adaptiveContentWidth(560)
                }
            }
        }
    }
}
