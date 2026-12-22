import ComposableArchitecture
import Foundation
import PhotosUI
import SwiftUI
import UIKit

@Reducer
public struct FoodAssistant {
    public enum Status: Equatable, Sendable {
        case idle
        case loading(requestID: UUID)
        case enabled(AssistantStatus)
        case disabled
        case failed(AssistantServiceError)
    }

    public enum Request: Equatable, Sendable {
        case idle
        case sending(
            requestID: UUID,
            conversation: AssistantConversation,
            pendingUserMessageID: Int?,
            pendingComposerText: String?,
        )
        case failed(AssistantServiceError)
    }

    public enum Draft: Equatable, Sendable {
        case none
        case ready(AssistantReviewedDraft, accepted: Bool)
    }

    public enum StartOverConfirmation: Equatable, Sendable {
        case pending(
            messages: [AssistantTranscriptMessage],
            draft: AssistantReviewedDraft?,
        )
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let purpose: AssistantDraftPurpose
        public let sessionGeneration: UInt64

        public var status: Status
        public var request: Request
        public var draft: Draft
        public var messages: [AssistantTranscriptMessage]
        public var composerText: String
        public var composerError: String?
        public var startOverConfirmation: StartOverConfirmation?
        public var nextMessageID: Int
        public var photos: [AssistantPhoto] = []
        public var photoError: String?
        public var photoProcessingID: UUID?

        public init(
            purpose: AssistantDraftPurpose,
            sessionGeneration: UInt64,
            status: Status = .idle,
            request: Request = .idle,
            draft: Draft = .none,
            messages: [AssistantTranscriptMessage] = [],
            composerText: String = "",
            composerError: String? = nil,
            startOverConfirmation: StartOverConfirmation? = nil,
            nextMessageID: Int = 0,
            photos: [AssistantPhoto] = [],
            photoError: String? = nil,
            photoProcessingID: UUID? = nil,
        ) {
            self.purpose = purpose
            self.sessionGeneration = sessionGeneration
            self.status = status
            self.request = request
            self.draft = draft
            self.messages = messages
            self.composerText = composerText
            self.composerError = composerError
            self.startOverConfirmation = startOverConfirmation
            self.nextMessageID = nextMessageID
            self.photos = photos
            self.photoError = photoError
            self.photoProcessingID = photoProcessingID
        }

        public var isSending: Bool {
            if case .sending = request {
                true
            } else {
                false
            }
        }

        public var isEnabled: Bool {
            if case .enabled = status {
                true
            } else {
                false
            }
        }

        public var supportsImages: Bool {
            if case let .enabled(enabledStatus) = status {
                enabledStatus.supportsImages
            } else {
                false
            }
        }

        public var canAddPhotos: Bool {
            supportsImages
                && !isSending
                && photoProcessingID == nil
                && photos.count < AssistantPhotoLimits.maxCount
        }

        public var reviewedDraft: AssistantReviewedDraft? {
            if case let .ready(draft, _) = draft {
                draft
            } else {
                nil
            }
        }

        public var isDraftAccepted: Bool {
            if case let .ready(_, accepted) = draft {
                accepted
            } else {
                false
            }
        }

        public var isStartOverConfirmationPresented: Bool {
            startOverConfirmation != nil
        }

        public var canSend: Bool {
            isEnabled
                && !isSending
                && photoProcessingID == nil
                && !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        public var canStartOver: Bool {
            !messages.isEmpty || reviewedDraft != nil || !composerText.isEmpty || !photos.isEmpty
        }

        public var canRetryRequest: Bool {
            guard case let .failed(error) = request else { return false }
            switch error {
            case .rateLimited, .providerUnavailable, .networkUnavailable, .timedOut, .server:
                return true
            case .photosRejected, .disabled, .invalidInput, .sessionExpired, .invalidResponse, .cancelled:
                return false
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case loadStatus
        case retryStatus
        case composerChanged(String)
        case photoDataSelected([Data])
        case photoPickerItemsSelected([PhotosPickerItem])
        case photosProcessed(UUID, AssistantPhotoProcessingOutcome)
        case photoRemoved(UUID)
        case send
        case cancelRequest
        case retryRequest
        case requestCompleted(UUID, Result<AssistantDraftTurn, AssistantServiceError>)
        case statusCompleted(UUID, Result<AssistantStatus, AssistantServiceError>)
        case beginChanges
        case acceptDraft
        case resumeDraftReview
        case requestStartOver
        case cancelStartOver
        case confirmStartOver
        case resetForSessionChange
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case acceptedReviewedDraft(
            purpose: AssistantDraftPurpose,
            sessionGeneration: UInt64,
            draft: AssistantReviewedDraft,
        )
        case sessionExpired(generation: UInt64)
    }

    public struct Client: Sendable {
        public var status: @Sendable () async throws -> AssistantStatus
        public var requestDraft: @Sendable (
            _ purpose: AssistantDraftPurpose,
            _ conversation: AssistantConversation,
            _ photos: [AssistantPhoto],
        ) async throws -> AssistantDraftTurn

        public init(
            status: @escaping @Sendable () async throws -> AssistantStatus,
            requestDraft: @escaping @Sendable (
                _ purpose: AssistantDraftPurpose,
                _ conversation: AssistantConversation,
                _ photos: [AssistantPhoto],
            ) async throws -> AssistantDraftTurn,
        ) {
            self.status = status
            self.requestDraft = requestDraft
        }

        public static func live(service: any AssistantServicing) -> Self {
            Self(
                status: { try await service.assistantStatus() },
                requestDraft: { purpose, conversation, photos in
                    try await service.requestDraft(
                        purpose: purpose,
                        conversation: conversation,
                        photos: photos,
                    )
                },
            )
        }
    }

    @Dependency(\.assistantClient) private var assistantClient
    @Dependency(\.assistantPhotoProcessor) private var assistantPhotoProcessor
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            handle(&state, action: action)
        }
    }

    private func handle(_ state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case .loadStatus:
            if case .loading = state.status {
                return .none
            }
            let requestID = uuid()
            state.status = .loading(requestID: requestID)
            return .run { send in
                do {
                    let status = try await assistantClient.status()
                    await send(.statusCompleted(requestID, .success(status)))
                } catch {
                    await send(.statusCompleted(
                        requestID,
                        .failure(Self.map(error)),
                    ))
                }
            }
            .cancellable(id: CancelID.status, cancelInFlight: true)

        case .retryStatus:
            if case .loading = state.status {
                state.status = .idle
            }
            return .send(.loadStatus)

        case let .composerChanged(value):
            state.composerText = value
            state.composerError = nil
            return .none

        case let .photoDataSelected(input):
            guard state.canAddPhotos, !input.isEmpty else { return .none }
            if state.photos.count + input.count > AssistantPhotoLimits.maxCount {
                state.photoError = AssistantPhotoError.tooMany.message
                return .none
            }
            let processingID = uuid()
            state.photoProcessingID = processingID
            state.photoError = nil
            return .run { send in
                let outcome: AssistantPhotoProcessingOutcome
                do {
                    let photos = try await assistantPhotoProcessor.process(input)
                    outcome = .success(photos)
                } catch is CancellationError {
                    return
                } catch {
                    outcome = .failure(error as? AssistantPhotoError ?? .unreadable)
                }
                await send(.photosProcessed(processingID, outcome))
            }
            .cancellable(id: CancelID.photos, cancelInFlight: true)

        case let .photoPickerItemsSelected(items):
            guard state.canAddPhotos, !items.isEmpty else { return .none }
            if state.photos.count + items.count > AssistantPhotoLimits.maxCount {
                state.photoError = AssistantPhotoError.tooMany.message
                return .none
            }
            let processingID = uuid()
            state.photoProcessingID = processingID
            state.photoError = nil
            return .run { send in
                let outcome: AssistantPhotoProcessingOutcome
                do {
                    var loaded: [Data] = []
                    var hadLoadFailure = false
                    for item in items {
                        try Task.checkCancellation()
                        do {
                            try await loaded.append(
                                assistantPhotoProcessor.loadPickerItem(item),
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            hadLoadFailure = true
                        }
                    }
                    try Task.checkCancellation()
                    if loaded.isEmpty {
                        outcome = .failure(.unreadable)
                    } else {
                        let photos = try await assistantPhotoProcessor.process(loaded)
                        outcome = hadLoadFailure ? .partial(photos) : .success(photos)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    outcome = .failure(error as? AssistantPhotoError ?? .unreadable)
                }
                await send(.photosProcessed(processingID, outcome))
            }
            .cancellable(id: CancelID.photos, cancelInFlight: true)

        case let .photosProcessed(id, outcome):
            guard id == state.photoProcessingID else { return .none }
            state.photoProcessingID = nil
            switch outcome {
            case let .success(newPhotos):
                Self.applyProcessedPhotos(newPhotos, partial: false, state: &state)
            case let .partial(newPhotos):
                Self.applyProcessedPhotos(newPhotos, partial: true, state: &state)
            case let .failure(error):
                state.photoError = error.message
            }
            return .none

        case let .photoRemoved(id):
            guard !state.isSending else { return .none }
            state.photos.removeAll { $0.id == id }
            state.photoError = nil
            return .none

        case .send:
            guard state.canSend else { return .none }

            let text = state.composerText
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                state.composerError = AssistantConversationError.empty.message
                return .none
            }
            guard text.count <= AssistantConversationTurn.maximumMessageCharacters else {
                state.composerError = AssistantConversationError.messageTooLong.message
                return .none
            }

            let userTurn: AssistantConversationTurn
            do {
                userTurn = try AssistantConversationTurn(role: .user, text: text)
            } catch let error as AssistantConversationError {
                state.composerError = error.message
                return .none
            } catch {
                state.composerError = AssistantConversationError.emptyMessage.message
                return .none
            }

            var nextMessages = state.messages
            let message = AssistantTranscriptMessage(
                id: state.nextMessageID,
                role: userTurn.role,
                text: userTurn.text,
            )
            nextMessages.append(message)

            let conversation: AssistantConversation
            do {
                conversation = try AssistantConversation(
                    turns: nextMessages.map {
                        try AssistantConversationTurn(role: $0.role, text: $0.text)
                    },
                )
            } catch {
                state.composerError = AssistantConversationError.tooManyTurns.message
                return .none
            }

            state.messages = nextMessages
            state.composerText = ""
            state.composerError = nil
            state.draft = .none
            state.nextMessageID += 1

            let requestID = uuid()
            let purpose = state.purpose
            let photos = state.photos
            state.request = .sending(
                requestID: requestID,
                conversation: conversation,
                pendingUserMessageID: message.id,
                pendingComposerText: text,
            )

            return .run { send in
                do {
                    let turn = try await assistantClient.requestDraft(
                        purpose,
                        conversation,
                        photos,
                    )
                    await send(.requestCompleted(requestID, .success(turn)))
                } catch {
                    await send(.requestCompleted(
                        requestID,
                        .failure(Self.map(error)),
                    ))
                }
            }
            .cancellable(id: CancelID.request, cancelInFlight: true)

        case .cancelRequest:
            guard case let .sending(
                _,
                _,
                pendingUserMessageID,
                pendingComposerText,
            ) = state.request else {
                return .none
            }
            Self.restorePendingUserTurn(
                state: &state,
                pendingUserMessageID: pendingUserMessageID,
                pendingComposerText: pendingComposerText,
            )
            state.request = .idle
            return .cancel(id: CancelID.request)

        case .retryRequest:
            guard state.canRetryRequest, !state.isSending else { return .none }
            guard let conversation = Self.currentConversation(state.messages) else {
                state.request = .failed(.invalidInput(
                    AssistantConversationError.tooManyTurns.message,
                ))
                return .none
            }
            let requestID = uuid()
            let purpose = state.purpose
            let photos = state.photos
            state.request = .sending(
                requestID: requestID,
                conversation: conversation,
                pendingUserMessageID: nil,
                pendingComposerText: nil,
            )
            return .run { send in
                do {
                    let turn = try await assistantClient.requestDraft(
                        purpose,
                        conversation,
                        photos,
                    )
                    await send(.requestCompleted(requestID, .success(turn)))
                } catch {
                    await send(.requestCompleted(
                        requestID,
                        .failure(Self.map(error)),
                    ))
                }
            }
            .cancellable(id: CancelID.request, cancelInFlight: true)

        case let .requestCompleted(requestID, result):
            guard case let .sending(
                currentRequestID,
                conversation,
                pendingUserMessageID,
                pendingComposerText,
            ) = state.request,
                currentRequestID == requestID
            else {
                return .none
            }

            state.request = .idle

            switch result {
            case let .success(turn):
                Self.handleTurn(turn, state: &state)

            case let .failure(error):
                if case .sessionExpired = error {
                    state.request = .failed(error)
                    return .send(.delegate(.sessionExpired(
                        generation: state.sessionGeneration,
                    )))
                }
                if case .disabled = error {
                    state.status = .disabled
                    return .none
                }
                state.request = .failed(error)
            }

            _ = pendingUserMessageID
            _ = pendingComposerText
            _ = conversation
            return .none

        case let .statusCompleted(requestID, result):
            guard case let .loading(currentRequestID) = state.status,
                  currentRequestID == requestID
            else {
                return .none
            }

            switch result {
            case let .success(status):
                state.status = status.enabled ? .enabled(status) : .disabled

            case let .failure(error):
                if error.isCancelled {
                    state.status = .idle
                    return .none
                }
                if case .sessionExpired = error {
                    state.status = .failed(error)
                    var cancelRequest = false
                    if case .sending = state.request {
                        state.request = .failed(.sessionExpired)
                        cancelRequest = true
                    }
                    if cancelRequest {
                        return .merge(
                            .send(.delegate(.sessionExpired(
                                generation: state.sessionGeneration,
                            ))),
                            .cancel(id: CancelID.request),
                        )
                    }
                    return .send(.delegate(.sessionExpired(
                        generation: state.sessionGeneration,
                    )))
                }
                if case .disabled = error {
                    state.status = .disabled
                    return .none
                }
                state.status = .failed(error)
            }

            return .none

        case .beginChanges:
            guard case .ready = state.draft else { return .none }
            state.draft = .none
            var cancelRequest = false
            if case .sending = state.request {
                state.request = .idle
                cancelRequest = true
            } else {
                state.request = .idle
            }
            return cancelRequest ? .cancel(id: CancelID.request) : .none

        case .acceptDraft:
            guard case .ready(let draft, false) = state.draft else { return .none }
            state.draft = .ready(draft, accepted: true)
            return .send(.delegate(.acceptedReviewedDraft(
                purpose: state.purpose,
                sessionGeneration: state.sessionGeneration,
                draft: draft,
            )))

        case .resumeDraftReview:
            if case .ready(let draft, true) = state.draft {
                state.draft = .ready(draft, accepted: false)
            }
            return .none

        case .requestStartOver:
            guard state.canStartOver else { return .none }
            state.startOverConfirmation = .pending(
                messages: state.messages,
                draft: state.reviewedDraft,
            )
            return .none

        case .cancelStartOver:
            state.startOverConfirmation = nil
            return .none

        case .confirmStartOver:
            guard case let .pending(messages, draft) = state.startOverConfirmation else {
                return .none
            }
            guard messages == state.messages, draft == state.reviewedDraft else {
                state.startOverConfirmation = nil
                return .none
            }
            state.startOverConfirmation = nil

            var cancelRequest = false
            if case let .sending(
                _,
                _,
                pendingUserMessageID,
                pendingComposerText,
            ) = state.request {
                Self.restorePendingUserTurn(
                    state: &state,
                    pendingUserMessageID: pendingUserMessageID,
                    pendingComposerText: pendingComposerText,
                )
                state.request = .idle
                cancelRequest = true
            }

            state.messages = []
            state.composerText = ""
            state.composerError = nil
            state.draft = .none
            state.nextMessageID = 0
            state.photos = []
            state.photoError = nil
            state.photoProcessingID = nil

            let cancel = Effect<Action>.merge(
                .cancel(id: CancelID.request),
                .cancel(id: CancelID.photos),
            )
            return cancelRequest ? cancel : .cancel(id: CancelID.photos)

        case .resetForSessionChange:
            state.startOverConfirmation = nil

            if case let .sending(
                _,
                _,
                pendingUserMessageID,
                pendingComposerText,
            ) = state.request {
                Self.restorePendingUserTurn(
                    state: &state,
                    pendingUserMessageID: pendingUserMessageID,
                    pendingComposerText: pendingComposerText,
                )
            }

            let cancelStatus = if case .loading = state.status {
                true
            } else {
                false
            }

            state.status = .idle
            state.request = .idle
            state.draft = .none
            state.messages = []
            state.composerText = ""
            state.composerError = nil
            state.nextMessageID = 0
            state.photos = []
            state.photoError = nil
            state.photoProcessingID = nil

            if cancelStatus {
                return .merge(
                    .cancel(id: CancelID.request),
                    .cancel(id: CancelID.photos),
                    .cancel(id: CancelID.status),
                )
            }
            return .merge(
                .cancel(id: CancelID.request),
                .cancel(id: CancelID.photos),
            )

        case .delegate:
            return .none
        }
    }

    private static func applyProcessedPhotos(
        _ newPhotos: [AssistantPhoto],
        partial: Bool,
        state: inout State,
    ) {
        if state.photos.count + newPhotos.count > AssistantPhotoLimits.maxCount {
            state.photoError = AssistantPhotoError.tooMany.message
            return
        }
        let existingBytes = state.photos.reduce(0) { $0 + $1.byteCount }
        let newBytes = newPhotos.reduce(0) { $0 + $1.byteCount }
        if existingBytes + newBytes > AssistantPhotoLimits.maxTotalBytes {
            state.photoError = AssistantPhotoError.totalTooLarge.message
            return
        }
        state.photos.append(contentsOf: newPhotos)
        state.photoError = partial ? AssistantPhotoError.unreadable.message : nil
    }

    private static func handleTurn(
        _ turn: AssistantDraftTurn,
        state: inout State,
    ) {
        switch turn {
        case let .needsClarification(message):
            appendAssistant(message, state: &state)
            state.draft = .none

        case let .draftReady(assistantMessage, payload, suggestedLog, warnings):
            do {
                let reviewed = try AssistantReviewedDraft(
                    purpose: state.purpose,
                    assistantMessage: assistantMessage,
                    draft: payload,
                    suggestedLog: suggestedLog,
                    warnings: warnings,
                )
                appendAssistant(assistantMessage, state: &state)
                state.draft = .ready(reviewed, accepted: false)
                state.photos = []
                state.photoError = nil
            } catch let error as AssistantDraftValidationError {
                state.request = .failed(.invalidInput(error.message))
            } catch {
                state.request = .failed(.invalidResponse)
            }
        }
    }

    private static func appendAssistant(
        _ text: String,
        state: inout State,
    ) {
        guard let turn = try? AssistantConversationTurn(
            role: .assistant,
            text: text,
        ) else {
            return
        }
        state.messages.append(
            AssistantTranscriptMessage(
                id: state.nextMessageID,
                role: turn.role,
                text: turn.text,
            ),
        )
        state.nextMessageID += 1
    }

    private static func currentConversation(
        _ messages: [AssistantTranscriptMessage],
    ) -> AssistantConversation? {
        try? AssistantConversation(
            turns: messages.map {
                try AssistantConversationTurn(role: $0.role, text: $0.text)
            },
        )
    }

    private static func restorePendingUserTurn(
        state: inout State,
        pendingUserMessageID: Int?,
        pendingComposerText: String?,
    ) {
        guard let pendingUserMessageID else { return }
        if let index = state.messages.firstIndex(where: { $0.id == pendingUserMessageID }) {
            state.messages.remove(at: index)
        }
        if state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let pendingComposerText
        {
            state.composerText = pendingComposerText
        }
    }

    private static func map(_ error: Error) -> AssistantServiceError {
        if let serviceError = error as? AssistantServiceError {
            return serviceError
        }
        if let apiError = error as? CalCoAPIError {
            return CalCoAssistantServiceAdapter.map(apiError)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return .cancelled
        }
        return .server(error.localizedDescription)
    }

    private enum CancelID: Hashable {
        case status
        case request
        case photos
    }
}

public extension DependencyValues {
    var assistantClient: FoodAssistant.Client {
        get { self[AssistantClientKey.self] }
        set { self[AssistantClientKey.self] = newValue }
    }
}

private enum AssistantClientKey: DependencyKey {
    static let liveValue: FoodAssistant.Client = .init(
        status: { throw AssistantServiceError.disabled },
        requestDraft: { _, _, _ in throw AssistantServiceError.disabled },
    )
    static let testValue: FoodAssistant.Client = .init(
        status: { throw AssistantServiceError.disabled },
        requestDraft: { _, _, _ in throw AssistantServiceError.disabled },
    )
}

public extension FoodAssistant {
    struct Content: View {
        @Bindable var store: StoreOf<FoodAssistant>
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @FocusState private var isComposerFocused: Bool
        @SwiftUI.State private var isNearBottom = true
        @SwiftUI.State private var followsNextResponse = false
        @SwiftUI.State private var hasUnreadResponse = false
        @SwiftUI.State private var selectedPhotoItems: [PhotosPickerItem] = []
        @SwiftUI.State private var isCameraPresented = false

        public init(store: StoreOf<FoodAssistant>) {
            self.store = store
        }

        public var body: some View {
            Group {
                switch store.status {
                case .idle, .loading:
                    statusLoading
                case .disabled:
                    statusDisabled
                case let .failed(error):
                    statusFailed(error)
                case .enabled:
                    draftingContent
                }
            }
            .navigationTitle(String(localized: "assistant.title"))
            .task {
                // Returning to the page must not hide an open conversation.
                if case .enabled = store.status {
                    return
                }
                store.send(.loadStatus)
            }
            .confirmationDialog(
                String(localized: "assistant.startOver.confirm"),
                isPresented: Binding(
                    get: { store.isStartOverConfirmationPresented },
                    set: {
                        if !$0 {
                            store.send(.cancelStartOver)
                        }
                    },
                ),
                titleVisibility: .visible,
            ) {
                Button(String(localized: "assistant.discard"), role: .destructive) {
                    store.send(.confirmStartOver)
                }
                Button(String(localized: "assistant.keep"), role: .cancel) {
                    store.send(.cancelStartOver)
                }
            } message: {
                Text(String(localized: "assistant.startOver.message"))
            }
        }

        private var statusLoading: some View {
            ContentState(kind: .loading(message: String(localized: "assistant.status.loading")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .accessibilityIdentifier("assistant.status.loading")
        }

        private var statusDisabled: some View {
            ContentState(kind: .empty(
                title: String(localized: "assistant.status.disabled.title"),
                message: String(localized: "assistant.status.disabled.message"),
                systemImage: "sparkles", action: nil,
            ))
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("assistant.status.disabled")
        }

        private func statusFailed(_ error: AssistantServiceError) -> some View {
            ContentState.loadFailure(
                message: String(localized: "assistant.status.failed") + "\n" + error.message,
                pose: .from(error),
                retry: UiAction(
                    String(localized: "assistant.status.retry"), identifier: "assistant.status.retry",
                ) {
                    store.send(.retryStatus)
                },
            )
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("assistant.status.failed")
        }

        private var draftingContent: some View {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(introText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("assistant.intro")

                            transcript
                            draftReview
                            requestFailure
                            if store.isSending {
                                sendingRow
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("assistant.bottom")
                        }
                        .padding()
                        .frame(maxWidth: 760, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
                        guard old.contentOffset != new.contentOffset
                            || old.containerSize != new.containerSize else { return }
                        isNearBottom = new.contentOffset.y + new.containerSize.height
                            >= new.contentSize.height + new.contentInsets.bottom - 80
                        if isNearBottom {
                            hasUnreadResponse = false
                        }
                    }
                    .onScrollPhaseChange { _, phase in
                        if phase == .tracking || phase == .interacting {
                            followsNextResponse = false
                        }
                    }
                    .onChange(of: store.messages.count) { _, _ in
                        revealResponse(using: proxy)
                    }
                    .onChange(of: store.reviewedDraft != nil) { _, _ in
                        revealResponse(using: proxy)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if hasUnreadResponse {
                            Button {
                                scrollToBottom(using: proxy)
                            } label: {
                                Label(String(localized: "assistant.newResponse"), systemImage: "arrow.down")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .padding()
                            .accessibilityIdentifier("assistant.newResponse")
                        }
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        VStack(spacing: 0) {
                            Divider()
                            composer
                        }
                        .background(.background)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Menu {
                        Button(String(localized: "assistant.startOver"), role: .destructive) {
                            store.send(.requestStartOver)
                        }
                        .disabled(!store.canStartOver || store.isSending)
                        .accessibilityIdentifier("assistant.startOver")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(String(localized: "app.moreActions"))
                    .accessibilityIdentifier("assistant.more")
                }
            }
        }

        private var introText: String {
            switch store.purpose {
            case .customFood: String(localized: "assistant.intro.customFood")
            case .adHocLog: String(localized: "assistant.intro.adHocLog")
            }
        }

        private var transcript: some View {
            ForEach(store.messages) { message in
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        message.role == .user
                            ? String(localized: "assistant.transcript.you")
                            : String(localized: "assistant.transcript.assistant"),
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(message.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(
                    maxWidth: .infinity,
                    alignment: message.role == .user ? .trailing : .leading,
                )
                .background(
                    message.role == .user
                        ? AnyShapeStyle(Color.accentColor.opacity(0.12))
                        : AnyShapeStyle(.quaternary.opacity(0.4)),
                    in: RoundedRectangle(cornerRadius: 10),
                )
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("assistant.message.\(message.id)")
            }
        }

        @ViewBuilder
        private var draftReview: some View {
            if let draft = store.reviewedDraft {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(String(localized: "assistant.draft.title"))
                            .font(.headline)
                        Text(String(localized: "assistant.draft.note"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        labeledValue(
                            String(localized: "assistant.draft.name"),
                            draft.name,
                        )
                        if let brand = draft.brand {
                            labeledValue(
                                String(localized: "assistant.draft.brand"),
                                brand,
                            )
                        }
                        if !draft.categories.isEmpty {
                            labeledValue(
                                String(localized: "assistant.draft.categories"),
                                draft.categories.joined(separator: ", "),
                            )
                        }
                        if let quantity = draft.defaultQuantity, let unit = draft.defaultUnit {
                            labeledNumeral(
                                String(localized: "assistant.draft.defaultPortion"),
                                "\(DisplayNumberFormat.decimal(quantity)) \(unit)",
                            )
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "assistant.draft.per100g"))
                                .font(.subheadline.weight(.semibold))
                            NutritionTable(rows: draft.nutrientsPer100g.map { nutrient in
                                NutritionTableRow(
                                    id: nutrient.code,
                                    name: nutrientLabel(nutrient.code),
                                    amount: nutrient.amountPer100g,
                                    unit: nutrientUnit(nutrient),
                                )
                            }, numeralStyle: .caption)
                        }

                        if !draft.servings.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "assistant.draft.servings"))
                                    .font(.subheadline.weight(.semibold))
                                ForEach(draft.servings, id: \.unit) { serving in
                                    Text(
                                        verbatim: "1 \(serving.unit) = "
                                            + "\(DisplayNumberFormat.decimal(serving.gramsPerUnit)) g",
                                    )
                                    .numeral(.caption)
                                }
                            }
                        }

                        if let suggested = draft.suggestedLog {
                            labeledNumeral(
                                String(localized: "assistant.draft.suggestedLog"),
                                "\(DisplayNumberFormat.decimal(suggested.amount)) \(suggested.unit) "
                                    + "(\(DisplayNumberFormat.decimal(suggested.totalWeightGrams)) g)",
                            )
                        }

                        if !draft.warnings.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "assistant.draft.warnings"))
                                    .font(.subheadline.weight(.semibold))
                                ForEach(draft.warnings, id: \.self) { warning in
                                    Text(warning)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .accessibilityIdentifier("assistant.draft.warnings")
                        }

                        Text(String(localized: "assistant.draft.saveNote"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        let actionsLayout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(spacing: 10))
                            : AnyLayout(HStackLayout(spacing: 10))
                        actionsLayout {
                            Button {
                                store.send(.beginChanges)
                                isComposerFocused = true
                            } label: {
                                Text(String(localized: "assistant.draft.askChanges"))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("assistant.draft.askChanges")

                            Button {
                                store.send(.acceptDraft)
                            } label: {
                                Text(String(localized: "assistant.draft.accept"))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(store.isDraftAccepted)
                            .accessibilityIdentifier("assistant.draft.accept")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("assistant.draft")
            }
        }

        @ViewBuilder
        private var requestFailure: some View {
            if case let .failed(error) = store.request {
                GroupBox {
                    Notice(
                        message: String(localized: "assistant.error.title") + "\n" + error.message,
                        tone: .error, font: .subheadline,
                        action: store.canRetryRequest ? UiAction(
                            String(localized: "assistant.retry"), identifier: "assistant.retry",
                        ) { store.send(.retryRequest) } : nil,
                    )
                }
                .accessibilityIdentifier("assistant.error")
            }
        }

        private var sendingRow: some View {
            VStack(alignment: .leading, spacing: 12) {
                ContentState(
                    kind: .loading(message: String(localized: "assistant.sending")), placement: .row,
                )
                UiActionButton(action: UiAction(
                    String(localized: "assistant.cancel"), identifier: "assistant.cancel",
                ) { store.send(.cancelRequest) })
            }
            .accessibilityIdentifier("assistant.sending")
        }

        @ViewBuilder
        private var sendButton: some View {
            let button = Button(String(localized: "assistant.send")) {
                followsNextResponse = true
                store.send(.send)
            }
            .disabled(!store.canSend)
            .accessibilityIdentifier("assistant.send")

            if store.reviewedDraft == nil {
                button.buttonStyle(.borderedProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }

        private var composer: some View {
            VStack(alignment: .leading, spacing: 8) {
                if store.supportsImages {
                    photoSection
                }
                if let composerError = store.composerError {
                    Notice(
                        message: composerError,
                        tone: .error,
                        font: .caption,
                        messageIdentifier: "assistant.composer.error",
                    )
                }
                HStack(alignment: .bottom, spacing: 10) {
                    TextField(
                        String(localized: "assistant.composer.placeholder"),
                        text: Binding(
                            get: { store.composerText },
                            set: { store.send(.composerChanged($0)) },
                        ),
                        axis: .vertical,
                    )
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2 ... 6)
                    .focused($isComposerFocused)
                    .disabled(store.isSending)
                    .accessibilityIdentifier("assistant.composer")
                    .accessibilityLabel(String(localized: "assistant.composer.label"))

                    sendButton
                }
            }
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }

        private var photoSection: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "assistant.photos.optional"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("assistant.photos.optional")

                if store.photos.count >= AssistantPhotoLimits.maxCount {
                    Text(String(localized: "assistant.photos.max"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    photoActions
                }

                if store.photoProcessingID != nil {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(localized: "assistant.photos.processing"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("assistant.photos.processing")
                }

                if let photoError = store.photoError {
                    Notice(
                        message: photoError,
                        tone: .error,
                        font: .caption,
                        messageIdentifier: "assistant.photos.error",
                    )
                }

                if !store.photos.isEmpty {
                    photoThumbnails
                }
            }
            .fullScreenCover(isPresented: $isCameraPresented) {
                CameraCapture(
                    onCapture: { data in
                        isCameraPresented = false
                        store.send(.photoDataSelected([data]))
                    },
                    onCancel: { isCameraPresented = false },
                )
                .ignoresSafeArea()
            }
        }

        private var photoActions: some View {
            HStack(spacing: 8) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        isCameraPresented = true
                    } label: {
                        Label(String(localized: "assistant.photos.take"), systemImage: "camera")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!store.canAddPhotos)
                    .accessibilityIdentifier("assistant.photos.take")
                }

                PhotosPicker(
                    selection: $selectedPhotoItems,
                    maxSelectionCount: AssistantPhotoLimits.maxCount - store.photos.count,
                    selectionBehavior: .ordered,
                    matching: .images,
                ) {
                    Text(
                        store.photos.isEmpty
                            ? String(localized: "assistant.photos.choose")
                            : String(localized: "assistant.photos.chooseMore"),
                    )
                    .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!store.canAddPhotos)
                .accessibilityIdentifier("assistant.photos.choose")
                .onChange(of: selectedPhotoItems) { _, items in
                    guard !items.isEmpty else { return }
                    selectedPhotoItems = []
                    store.send(.photoPickerItemsSelected(items))
                }
            }
        }

        private var photoThumbnails: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(store.photos.enumerated()), id: \.element.id) { index, photo in
                        photoThumbnail(photo, index: index)
                    }
                }
                .padding(.vertical, 4)
            }
        }

        private func photoThumbnail(_ photo: AssistantPhoto, index: Int) -> some View {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image = UIImage(data: photo.thumbnail) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.secondary.opacity(0.2)
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(
                    format: String(localized: "assistant.photos.item"),
                    index + 1,
                    store.photos.count,
                ))
                .accessibilityAddTraits(.isImage)

                Button {
                    store.send(.photoRemoved(photo.id))
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.7))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isSending)
                .accessibilityLabel(String(localized: "assistant.photos.remove"))
                .accessibilityIdentifier("assistant.photos.remove.\(index)")
            }
        }

        private func revealResponse(using proxy: ScrollViewProxy) {
            if isNearBottom || followsNextResponse {
                scrollToBottom(using: proxy)
            } else {
                hasUnreadResponse = true
            }
        }

        private func scrollToBottom(using proxy: ScrollViewProxy) {
            hasUnreadResponse = false
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                proxy.scrollTo("assistant.bottom", anchor: .bottom)
            }
        }

        private func labeledValue(_ label: String, _ value: String) -> some View {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 12)
                Text(value)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        /// A labelled metric: the value uses the shared rounded numeral.
        private func labeledNumeral(_ label: String, _ value: String) -> some View {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 12)
                Text(value)
                    .numeral(.subheadline)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        private func nutrientLabel(_ code: String) -> String {
            switch code {
            case NutrientCodes.energyKcal:
                String(localized: "barcode.nutrient.energy")
            case NutrientCodes.proteinG:
                String(localized: "barcode.nutrient.protein")
            case NutrientCodes.carbsG:
                String(localized: "barcode.nutrient.carbs")
            case NutrientCodes.fatG:
                String(localized: "barcode.nutrient.fat")
            default:
                code
            }
        }

        private func nutrientUnit(_ nutrient: AssistantDraftNutrient) -> String {
            switch nutrient.code {
            case NutrientCodes.energyKcal:
                "kcal"
            case NutrientCodes.proteinG, NutrientCodes.carbsG,
                 NutrientCodes.fatG, NutrientCodes.fiberG:
                "g"
            default:
                ""
            }
        }
    }
}
