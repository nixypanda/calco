import ComposableArchitecture
import Foundation
import SwiftUI

public enum FoodCreationEntry: Equatable, Sendable {
    case assistant(purpose: AssistantDraftPurpose)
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

        public var assistant: FoodAssistantCreation.State?
        public var editor: FoodEditor.State?
        public var adHoc: FoodLogCreateAdHoc.State?
        public var acceptedDraft: AssistantReviewedDraft?
        public var isReviewPresented = false

        var isSheetDismissalLocked: Bool {
            if editor?.isLeaveGuarded == true {
                return true
            }
            guard let adHoc else { return false }
            return adHoc.isWriteDeliveryLocked || (entry == .adHocLog && adHoc.hasUnsavedChanges)
        }

        /// A write is running or its result is being delivered: never leave.
        var isLeaveLocked: Bool {
            editor?.isSaving == true || editor?.savedFoodID != nil
                || adHoc?.isWriteDeliveryLocked == true
        }

        /// Leaving would lose typed or generated work.
        var hasUnsavedWork: Bool {
            if editor?.hasUnsavedChanges == true || adHoc?.hasUnsavedChanges == true {
                return true
            }
            guard let assistant = assistant?.assistant else { return false }
            return assistant.canStartOver || assistant.isSending
        }

        public init(
            entry: FoodCreationEntry,
            accountID: String,
            generation: UInt64,
            today: LocalDiaryDate,
            logContext: LibraryLogContext,
            presentationID: UUID = UUID(),
            editorMode: CustomFoodEditorMode = .create,
        ) {
            self.entry = entry
            self.accountID = accountID
            sessionGeneration = generation
            self.today = today
            self.logContext = logContext
            self.presentationID = presentationID

            switch entry {
            case let .assistant(purpose):
                assistant = FoodAssistantCreation.State(
                    assistant: FoodAssistant.State(
                        purpose: purpose,
                        sessionGeneration: generation,
                    ),
                )
            case .adHocLog:
                adHoc = FoodLogCreateAdHoc.State(
                    accountID: accountID,
                    generation: generation,
                    today: today,
                    logContext: logContext,
                    presentationID: presentationID,
                    allowsSavingFood: false,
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
        case assistant(FoodAssistantCreation.Action)
        case editor(FoodEditor.Action)
        case adHoc(FoodLogCreateAdHoc.Action)
        case reviewPresentedChanged(Bool)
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
            case let .assistant(childAction):
                guard let child = state.assistant else { return .none }
                switch childAction {
                case let .delegate(.acceptedReviewedDraft(purpose, generation, draft)):
                    guard generation == state.sessionGeneration,
                          purpose == draft.purpose,
                          purpose == child.assistant.purpose,
                          child.assistant.isDraftAccepted,
                          child.assistant.reviewedDraft == draft,
                          state.acceptedDraft != draft
                    else {
                        return .none
                    }
                    state.acceptedDraft = draft
                    switch purpose {
                    case .customFood:
                        state.editor = FoodEditor.State(
                            mode: .create,
                            accountID: state.accountID,
                            generation: state.sessionGeneration,
                            presentationID: state.presentationID,
                            assistantDraft: draft,
                            isAssistantReview: true,
                        )
                    case .adHocLog:
                        state.adHoc = FoodLogCreateAdHoc.State(
                            accountID: state.accountID,
                            generation: state.sessionGeneration,
                            today: state.today,
                            logContext: state.logContext,
                            presentationID: state.presentationID,
                            assistantDraft: draft,
                            allowsSavingFood: false,
                        )
                    }
                    state.isReviewPresented = true
                    return .none
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else {
                        return .none
                    }
                    return .send(.delegate(.sessionExpired(generation: generation)))
                case .delegate:
                    break
                default:
                    break
                }
                return .none

            case let .editor(childAction):
                guard state.editor != nil else { return .none }
                switch childAction {
                case .delegate(.discarded):
                    guard let editor = state.editor,
                          !editor.isSaving, editor.savedFoodID == nil else { return .none }
                    if case .assistant = state.entry {
                        state.editor = nil
                        state.acceptedDraft = nil
                        state.isReviewPresented = false
                        return .none
                    }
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
                case .delegate(.discarded):
                    guard case .assistant = state.entry,
                          state.adHoc?.isWriteDeliveryLocked != true else { return .none }
                    state.adHoc = nil
                    state.acceptedDraft = nil
                    state.isReviewPresented = false
                    return .none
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

            case let .reviewPresentedChanged(presented):
                guard presented || (state.adHoc?.isWriteDeliveryLocked != true
                    && state.adHoc?.hasUnsavedChanges != true
                    && state.editor?.isLeaveGuarded != true) else { return .none }
                state.isReviewPresented = presented
                if !presented, case .assistant = state.entry {
                    state.editor = nil
                    state.adHoc = nil
                    state.acceptedDraft = nil
                }
                return .none

            case .delegate:
                return .none
            }
        }
        .ifLet(\.assistant, action: \.assistant) { FoodAssistantCreation() }
        .ifLet(\.editor, action: \.editor) { FoodEditor() }
        .ifLet(\.adHoc, action: \.adHoc) { FoodLogCreateAdHoc() }
    }
}

public extension CustomFoodCreate {
    struct Content: View {
        @Bindable public var store: StoreOf<CustomFoodCreate>
        public var presentation: EditorPresentation = .sheet
        public var body: some View {
            Group {
                // Outside a sheet the review replaces the assistant in place: a
                // pushed destination would be orphaned when `.finished`
                // replaces this path element with the saved food's detail.
                // Only sheets push it, because `.finished` dismisses the sheet.
                if presentation != .sheet, store.isReviewPresented {
                    reviewPage
                } else {
                    switch store.entry {
                    case .assistant:
                        if let hostStore = store.scope(state: \.assistant, action: \.assistant) {
                            AssistantCreationPage(
                                store: hostStore.scope(state: \.assistant, action: \.assistant),
                                presentation: presentation,
                                onDiscard: { store.send(.delegate(.finished(
                                    generation: store.sessionGeneration,
                                    presentationID: store.presentationID,
                                ))) },
                            )
                        }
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
            .navigationDestination(
                isPresented: Binding(
                    get: { presentation == .sheet && store.isReviewPresented },
                    set: { presented in
                        if presentation == .sheet {
                            store.send(.reviewPresentedChanged(presented))
                        }
                    },
                ),
            ) {
                reviewPage
            }
        }

        @ViewBuilder
        private var reviewPage: some View {
            if let editorStore = store.scope(state: \.editor, action: \.editor) {
                FoodEditor.Content(store: editorStore, presentation: .page)
                    .adaptiveContentWidth(560)
            } else if let adHocStore = store.scope(state: \.adHoc, action: \.adHoc) {
                FoodLogCreateAdHoc.Content(store: adHocStore, presentation: .page)
                    .adaptiveContentWidth(560)
            }
        }
    }
}

private struct AssistantCreationPage: View {
    let store: StoreOf<FoodAssistant>
    let presentation: EditorPresentation
    let onDiscard: () -> Void
    @State private var confirmingBack = false

    var body: some View {
        FoodAssistant.Content(store: store)
            .onAppear { store.send(.resumeDraftReview) }
            .navigationBarBackButtonHidden(
                presentation.usesCancel || store.canStartOver || store.isSending,
            )
            .toolbar {
                if presentation.usesCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) {
                            if store.canStartOver || store.isSending {
                                confirmingBack = true
                            } else {
                                onDiscard()
                            }
                        }
                        .accessibilityIdentifier("assistant.close")
                    }
                } else if store.canStartOver || store.isSending {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            confirmingBack = true
                        } label: {
                            Label(
                                String(localized: "library.common.back"),
                                systemImage: "chevron.left",
                            )
                        }
                        .accessibilityIdentifier("assistant.back")
                    }
                }
            }
            // The host removes this screen on .finished; dismissing here too would pop twice.
            .alert(String(localized: "diary.editor.discard.title"), isPresented: $confirmingBack) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    onDiscard()
                }
                Button(String(localized: "diary.common.cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "diary.editor.discard.message"))
            }
    }
}
