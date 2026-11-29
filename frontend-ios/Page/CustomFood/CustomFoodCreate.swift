import ComposableArchitecture
import Foundation
import SwiftUI

// Composes the assistant, custom-food editor, and ad-hoc review flow.


public enum FoodCreationEntry: Equatable, Sendable {
    case assistant(purpose: AssistantDraftPurpose, barcode: String?)
    case barcode(String)
}

@Reducer
public struct CustomFoodCreate {
    @ObservableState
    public struct State: Equatable {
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

        public init(
            entry: FoodCreationEntry,
            accountID: String,
            generation: UInt64,
            today: LocalDiaryDate,
            logContext: LibraryLogContext,
            presentationID: UUID = UUID()
        ) {
            self.entry = entry
            self.accountID = accountID
            self.sessionGeneration = generation
            self.today = today
            self.logContext = logContext
            self.presentationID = presentationID

            switch entry {
            case let .assistant(purpose, barcode):
                assistant = FoodAssistantCreation.State(
                    assistant: FoodAssistant.State(
                        purpose: purpose,
                        initialBarcode: barcode,
                        sessionGeneration: generation
                    )
                )
            case let .barcode(barcode):
                editor = FoodEditor.State(
                    mode: .create,
                    accountID: accountID,
                    generation: generation,
                    presentationID: presentationID,
                    initialBarcode: barcode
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
        /// Authoritative server-confirmed custom-food ID; typed propagation to
        /// Library publication. Distinct from presentation cleanup.
        case foodSaved(id: String, generation: UInt64, presentationID: UUID)
        /// The entire presentation is removed by the parent. Back retains the
        /// retained draft; only a completed save/log clears the whole task.
        case finished(generation: UInt64, presentationID: UUID)
        case logged(event: LibraryLoggedEvent)
        case sessionExpired(generation: UInt64)
    }

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case let .assistant(childAction):
                guard var child = state.assistant else { return .none }
                let childEffect = FoodAssistantCreation().reduce(into: &child, action: childAction)
                state.assistant = child
                switch childAction {
                case let .delegate(.acceptedReviewedDraft(purpose, generation, draft)):
                    guard generation == state.sessionGeneration,
                          purpose == draft.purpose,
                          child.assistant.isDraftAccepted,
                          child.assistant.reviewedDraft == draft,
                          state.acceptedDraft != draft else {
                        return childEffect.map(Action.assistant)
                    }
                    state.acceptedDraft = draft
                    switch purpose {
                    case .customFood:
                        state.editor = FoodEditor.State(
                            mode: .create,
                            accountID: state.accountID,
                            generation: state.sessionGeneration,
                            presentationID: state.presentationID,
                            assistantDraft: draft
                        )
                    case .adHocLog:
                        state.adHoc = FoodLogCreateAdHoc.State(
                            accountID: state.accountID,
                            generation: state.sessionGeneration,
                            today: state.today,
                            logContext: state.logContext,
                            presentationID: state.presentationID,
                            assistantDraft: draft
                        )
                    }
                    state.isReviewPresented = true
                    return childEffect.map(Action.assistant)

                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else {
                        return childEffect.map(Action.assistant)
                    }
                    return .merge(
                        childEffect.map(Action.assistant),
                        .send(.delegate(.sessionExpired(generation: generation)))
                    )
                case .delegate:
                    break
                default:
                    break
                }
                return childEffect.map(Action.assistant)

            case let .editor(childAction):
                guard var child = state.editor else { return .none }
                let childEffect = FoodEditor().reduce(into: &child, action: childAction)
                state.editor = child
                switch childAction {
                case let .delegate(.saved(id, generation, presentationID)):
                    guard generation == state.sessionGeneration,
                          presentationID == state.presentationID else {
                        return childEffect.map(Action.editor)
                    }
                    return .concatenate(
                        childEffect.map(Action.editor),
                        .send(.delegate(.foodSaved(
                            id: id, generation: generation,
                            presentationID: presentationID
                        ))),
                        .send(.delegate(.finished(
                            generation: generation, presentationID: presentationID
                        )))
                    )
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else {
                        return childEffect.map(Action.editor)
                    }
                    return .merge(
                        childEffect.map(Action.editor),
                        .send(.delegate(.sessionExpired(generation: generation)))
                    )
                case .delegate:
                    break
                default:
                    break
                }
                return childEffect.map(Action.editor)

            case let .adHoc(childAction):
                guard var child = state.adHoc else { return .none }
                let childEffect = FoodLogCreateAdHoc().reduce(into: &child, action: childAction)
                state.adHoc = child
                switch childAction {
                case let .delegate(.logged(event)):
                    guard event.generation == state.sessionGeneration,
                          event.accountID == state.accountID else {
                        return childEffect.map(Action.adHoc)
                    }
                    return .merge(
                        childEffect.map(Action.adHoc),
                        .send(.delegate(.logged(event: event))),
                        .send(.delegate(.finished(
                            generation: event.generation, presentationID: state.presentationID
                        )))
                    )
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else {
                        return childEffect.map(Action.adHoc)
                    }
                    return .merge(
                        childEffect.map(Action.adHoc),
                        .send(.delegate(.sessionExpired(generation: generation)))
                    )
                case .delegate:
                    break
                default:
                    break
                }
                return childEffect.map(Action.adHoc)

            case let .reviewPresentedChanged(presented):
                state.isReviewPresented = presented
                return .none

            case .delegate:
                return .none
            }
        }
    }
}


extension CustomFoodCreate {
    public struct Content: View {
        @Bindable public var store: StoreOf<CustomFoodCreate>
        public var body: some View {
            Group {
                switch store.entry {
                case .assistant:
                    IfLetStore(store.scope(state: \.assistant, action: \.assistant)) { hostStore in
                        AssistantCreationPage(
                            store: hostStore.scope(state: \.assistant, action: \.assistant),
                            onDiscard: { store.send(.delegate(.finished(
                                generation: store.sessionGeneration,
                                presentationID: store.presentationID
                            ))) }
                        )
                    }
                case .barcode:
                    IfLetStore(store.scope(state: \.editor, action: \.editor)) { editorStore in
                        FoodEditor.Content(store: editorStore)
                    }
                }
            }
            .navigationDestination(
                isPresented: Binding(
                    get: { store.isReviewPresented },
                    set: { store.send(.reviewPresentedChanged($0)) }
                )
            ) {
                reviewPage
            }
        }

        @ViewBuilder
        private var reviewPage: some View {
            IfLetStore(store.scope(state: \.editor, action: \.editor)) { editorStore in
                FoodEditor.Content(store: editorStore)
            } else: {
                IfLetStore(store.scope(state: \.adHoc, action: \.adHoc)) { adHocStore in
                    FoodLogCreateAdHoc.Content(store: adHocStore)
                }
            }
        }
    }
}

private struct AssistantCreationPage: View {
    let store: StoreOf<FoodAssistant>
    let onDiscard: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingBack = false

    var body: some View {
        FoodAssistant.Content(store: store)
            .onAppear { store.send(.resumeDraftReview) }
            .navigationBarBackButtonHidden(store.canStartOver || store.isSending)
            .toolbar {
                if store.canStartOver || store.isSending {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            confirmingBack = true
                        } label: {
                            Label(
                                String(localized: "library.common.back"),
                                systemImage: "chevron.left"
                            )
                        }
                        .accessibilityIdentifier("assistant.back")
                    }
                }
            }
            .alert(String(localized: "diary.editor.discard.title"), isPresented: $confirmingBack) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    onDiscard()
                    dismiss()
                }
                Button(String(localized: "diary.common.cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "diary.editor.discard.message"))
            }
    }
}
