import ComposableArchitecture
import Foundation
import SwiftUI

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
            pendingComposerText: String?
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
            draft: AssistantReviewedDraft?
        )
    }

    @ObservableState
    public struct State: Equatable {
        public let purpose: AssistantDraftPurpose
        public let initialBarcode: String?
        public let sessionGeneration: UInt64

        public var status: Status
        public var request: Request
        public var draft: Draft
        public var messages: [AssistantTranscriptMessage]
        public var composerText: String
        public var composerError: String?
        public var startOverConfirmation: StartOverConfirmation?
        public var nextMessageID: Int

        public init(
            purpose: AssistantDraftPurpose,
            initialBarcode: String? = nil,
            sessionGeneration: UInt64,
            status: Status = .idle,
            request: Request = .idle,
            draft: Draft = .none,
            messages: [AssistantTranscriptMessage] = [],
            composerText: String = "",
            composerError: String? = nil,
            startOverConfirmation: StartOverConfirmation? = nil,
            nextMessageID: Int = 0
        ) {
            self.purpose = purpose
            self.initialBarcode = initialBarcode
            self.sessionGeneration = sessionGeneration
            self.status = status
            self.request = request
            self.draft = draft
            self.messages = messages
            self.composerText = composerText
            self.composerError = composerError
            self.startOverConfirmation = startOverConfirmation
            self.nextMessageID = nextMessageID
        }

        public var isSending: Bool {
            if case .sending = request { true } else { false }
        }

        public var isEnabled: Bool {
            if case .enabled = status { true } else { false }
        }

        public var reviewedDraft: AssistantReviewedDraft? {
            if case .ready(let draft, _) = draft { draft } else { nil }
        }

        public var isDraftAccepted: Bool {
            if case .ready(_, let accepted) = draft { accepted } else { false }
        }

        public var isStartOverConfirmationPresented: Bool {
            startOverConfirmation != nil
        }

        public var canSend: Bool {
            isEnabled
                && !isSending
                && !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        public var canStartOver: Bool {
            !messages.isEmpty || reviewedDraft != nil || !composerText.isEmpty
        }

        public var canRetryRequest: Bool {
            guard case .failed(let error) = request else { return false }
            switch error {
            case .rateLimited, .providerUnavailable, .networkUnavailable, .timedOut, .server:
                return true
            case .disabled, .invalidInput, .sessionExpired, .invalidResponse, .cancelled:
                return false
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case loadStatus
        case retryStatus
        case composerChanged(String)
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
        case shutdown
        case resetForSessionChange
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case acceptedReviewedDraft(
            purpose: AssistantDraftPurpose,
            sessionGeneration: UInt64,
            draft: AssistantReviewedDraft
        )
        case sessionExpired(generation: UInt64)
    }

    public struct Client: Sendable {
        public var status: @Sendable () async throws -> AssistantStatus
        public var requestDraft: @Sendable (
            _ purpose: AssistantDraftPurpose,
            _ conversation: AssistantConversation
        ) async throws -> AssistantDraftTurn

        public init(
            status: @escaping @Sendable () async throws -> AssistantStatus,
            requestDraft: @escaping @Sendable (
                _ purpose: AssistantDraftPurpose,
                _ conversation: AssistantConversation
            ) async throws -> AssistantDraftTurn
        ) {
            self.status = status
            self.requestDraft = requestDraft
        }

        public static func live(service: any AssistantServicing) -> Self {
            Self(
                status: { try await service.assistantStatus() },
                requestDraft: { purpose, conversation in
                    try await service.requestDraft(purpose: purpose, conversation: conversation)
                }
            )
        }
    }

    @Dependency(\.assistantClient) private var assistantClient
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            self.reduce(into: &state, action: action)
        }
    }

    public func reduce(into state: inout State, action: Action) -> Effect<Action> {
        switch action {
            case .loadStatus:
                if case .loading = state.status { return .none }
                let requestID = uuid()
                state.status = .loading(requestID: requestID)
                return .run { send in
                    do {
                        let status = try await assistantClient.status()
                        await send(.statusCompleted(requestID, .success(status)))
                    } catch {
                        await send(.statusCompleted(
                            requestID,
                            .failure(Self.map(error))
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
                    text: userTurn.text
                )
                nextMessages.append(message)

                let conversation: AssistantConversation
                do {
                    conversation = try AssistantConversation(
                        turns: nextMessages.map {
                            try AssistantConversationTurn(role: $0.role, text: $0.text)
                        }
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
                state.request = .sending(
                    requestID: requestID,
                    conversation: conversation,
                    pendingUserMessageID: message.id,
                    pendingComposerText: text
                )

                return .run { send in
                    do {
                        let turn = try await assistantClient.requestDraft(
                            purpose,
                            conversation
                        )
                        await send(.requestCompleted(requestID, .success(turn)))
                    } catch {
                        await send(.requestCompleted(
                            requestID,
                            .failure(Self.map(error))
                        ))
                    }
                }
                .cancellable(id: CancelID.request, cancelInFlight: true)

            case .cancelRequest:
                guard case let .sending(
                    _,
                    _,
                    pendingUserMessageID,
                    pendingComposerText
                ) = state.request else {
                    return .none
                }
                Self.restorePendingUserTurn(
                    state: &state,
                    pendingUserMessageID: pendingUserMessageID,
                    pendingComposerText: pendingComposerText
                )
                state.request = .idle
                return .cancel(id: CancelID.request)

            case .retryRequest:
                guard state.canRetryRequest, !state.isSending else { return .none }
                guard let conversation = Self.currentConversation(state.messages) else {
                    state.request = .failed(.invalidInput(
                        AssistantConversationError.tooManyTurns.message
                    ))
                    return .none
                }
                let requestID = uuid()
                let purpose = state.purpose
                state.request = .sending(
                    requestID: requestID,
                    conversation: conversation,
                    pendingUserMessageID: nil,
                    pendingComposerText: nil
                )
                return .run { send in
                    do {
                        let turn = try await assistantClient.requestDraft(
                            purpose,
                            conversation
                        )
                        await send(.requestCompleted(requestID, .success(turn)))
                    } catch {
                        await send(.requestCompleted(
                            requestID,
                            .failure(Self.map(error))
                        ))
                    }
                }
                .cancellable(id: CancelID.request, cancelInFlight: true)

            case let .requestCompleted(requestID, result):
                guard case let .sending(
                    currentRequestID,
                    conversation,
                    pendingUserMessageID,
                    pendingComposerText
                ) = state.request,
                currentRequestID == requestID else {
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
                            generation: state.sessionGeneration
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
                guard case .loading(let currentRequestID) = state.status,
                      currentRequestID == requestID else {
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
                                    generation: state.sessionGeneration
                                ))),
                                .cancel(id: CancelID.request)
                            )
                        }
                        return .send(.delegate(.sessionExpired(
                            generation: state.sessionGeneration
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
                    draft: draft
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
                    draft: state.reviewedDraft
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
                    pendingComposerText
                ) = state.request {
                    Self.restorePendingUserTurn(
                        state: &state,
                        pendingUserMessageID: pendingUserMessageID,
                        pendingComposerText: pendingComposerText
                    )
                    state.request = .idle
                    cancelRequest = true
                }

                state.messages = []
                state.composerText = ""
                state.composerError = nil
                state.draft = .none
                state.nextMessageID = 0

                return cancelRequest ? .cancel(id: CancelID.request) : .none

            case .shutdown:
                state.startOverConfirmation = nil

                var cancelRequest = false
                if case let .sending(
                    _,
                    _,
                    pendingUserMessageID,
                    pendingComposerText
                ) = state.request {
                    Self.restorePendingUserTurn(
                        state: &state,
                        pendingUserMessageID: pendingUserMessageID,
                        pendingComposerText: pendingComposerText
                    )
                    state.request = .idle
                    cancelRequest = true
                }

                var cancelStatus = false
                if case .loading = state.status {
                    state.status = .idle
                    cancelStatus = true
                }

                var effects: [Effect<Action>] = []
                if cancelRequest { effects.append(.cancel(id: CancelID.request)) }
                if cancelStatus { effects.append(.cancel(id: CancelID.status)) }
                if effects.isEmpty { return .none }
                if effects.count == 1 { return effects[0] }
                return .merge(effects[0], effects[1])

            case .resetForSessionChange:
                state.startOverConfirmation = nil

                if case let .sending(
                    _,
                    _,
                    pendingUserMessageID,
                    pendingComposerText
                ) = state.request {
                    Self.restorePendingUserTurn(
                        state: &state,
                        pendingUserMessageID: pendingUserMessageID,
                        pendingComposerText: pendingComposerText
                    )
                }

                let cancelRequest = true
                let cancelStatus: Bool
                if case .loading = state.status {
                    cancelStatus = true
                } else {
                    cancelStatus = false
                }

                state.status = .idle
                state.request = .idle
                state.draft = .none
                state.messages = []
                state.composerText = ""
                state.composerError = nil
                state.nextMessageID = 0

                if cancelStatus {
                    return .merge(
                        .cancel(id: CancelID.request),
                        .cancel(id: CancelID.status)
                    )
                }
                return .cancel(id: CancelID.request)

            case .delegate:
                return .none
            }
    }

    private static func handleTurn(
        _ turn: AssistantDraftTurn,
        state: inout State
    ) {
        switch turn {
        case .needsClarification(let message):
            appendAssistant(message, state: &state)
            state.draft = .none

        case .draftReady(let assistantMessage, let payload, let suggestedLog, let warnings):
            do {
                let reviewed = try AssistantReviewedDraft(
                    purpose: state.purpose,
                    assistantMessage: assistantMessage,
                    draft: payload,
                    suggestedLog: suggestedLog,
                    warnings: warnings,
                    barcode: state.purpose == .customFood ? state.initialBarcode : nil
                )
                appendAssistant(assistantMessage, state: &state)
                state.draft = .ready(reviewed, accepted: false)
            } catch let error as AssistantDraftValidationError {
                state.request = .failed(.invalidInput(error.message))
            } catch {
                state.request = .failed(.invalidResponse)
            }
        }
    }

    private static func appendAssistant(
        _ text: String,
        state: inout State
    ) {
        guard let turn = try? AssistantConversationTurn(
            role: .assistant,
            text: text
        ) else {
            return
        }
        state.messages.append(
            AssistantTranscriptMessage(
                id: state.nextMessageID,
                role: turn.role,
                text: turn.text
            )
        )
        state.nextMessageID += 1
    }

    private static func currentConversation(
        _ messages: [AssistantTranscriptMessage]
    ) -> AssistantConversation? {
        try? AssistantConversation(
            turns: messages.map {
                try AssistantConversationTurn(role: $0.role, text: $0.text)
            }
        )
    }

    private static func restorePendingUserTurn(
        state: inout State,
        pendingUserMessageID: Int?,
        pendingComposerText: String?
    ) {
        guard let pendingUserMessageID else { return }
        if let index = state.messages.firstIndex(where: { $0.id == pendingUserMessageID }) {
            state.messages.remove(at: index)
        }
        if state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let pendingComposerText {
            state.composerText = pendingComposerText
        }
    }

    private static func map(_ error: Error) -> AssistantServiceError {
        if let serviceError = error as? AssistantServiceError {
            return serviceError
        }
        if let apiError = error as? CalCoAPIError {
            switch apiError {
            case .cancelled:
                return .cancelled
            case .unauthorized:
                return .sessionExpired
            case .timeout:
                return .timedOut
            case .network:
                return .networkUnavailable
            case .rateLimited(let seconds):
                return .rateLimited(retryAfterSeconds: seconds)
            case .badStatus(let statusCode, let payload):
                switch statusCode {
                case 400, 413:
                    return .invalidInput(payload.message)
                case 502:
                    return .providerUnavailable
                case 503 where payload.code == "assistant_disabled":
                    return .disabled
                default:
                    return .server(payload.message)
                }
            case .invalidURL, .invalidResponse, .decoding, .encoding:
                return .invalidResponse
            }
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
    }
}

extension DependencyValues {
    public var assistantClient: FoodAssistant.Client {
        get { self[AssistantClientKey.self] }
        set { self[AssistantClientKey.self] = newValue }
    }
}

private enum AssistantClientKey: DependencyKey {
    static let liveValue: FoodAssistant.Client = .init(
        status: { throw AssistantServiceError.disabled },
        requestDraft: { _, _ in throw AssistantServiceError.disabled }
    )
    static let testValue: FoodAssistant.Client = .init(
        status: { throw AssistantServiceError.disabled },
        requestDraft: { _, _ in throw AssistantServiceError.disabled }
    )
}


extension FoodAssistant {
    public struct Content: View {
        @Bindable var store: StoreOf<FoodAssistant>
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @FocusState private var isComposerFocused: Bool
        @SwiftUI.State private var isNearBottom = true
        @SwiftUI.State private var followsNextResponse = false
        @SwiftUI.State private var hasUnreadResponse = false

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
                case .failed(let error):
                    statusFailed(error)
                case .enabled:
                    draftingContent
                }
            }
            .navigationTitle(String(localized: "assistant.title"))
            .task {
                store.send(.loadStatus)
            }
            .onDisappear {
                store.send(.shutdown)
            }
            .confirmationDialog(
                String(localized: "assistant.startOver.confirm"),
                isPresented: Binding(
                    get: { store.isStartOverConfirmationPresented },
                    set: { if !$0 { store.send(.cancelStartOver) } }
                ),
                titleVisibility: .visible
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

        // MARK: - Status

        private var statusLoading: some View {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "assistant.status.loading"))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
            .accessibilityIdentifier("assistant.status.loading")
        }

        private var statusDisabled: some View {
            VStack(alignment: .leading, spacing: 12) {
                Label(
                    String(localized: "assistant.status.disabled.title"),
                    systemImage: "sparkles"
                )
                .font(.headline)
                Text(String(localized: "assistant.status.disabled.message"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("assistant.status.disabled")
        }

        private func statusFailed(_ error: AssistantServiceError) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                Label(
                    String(localized: "assistant.status.failed"),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.headline)
                Text(error.message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "assistant.status.retry")) {
                    store.send(.retryStatus)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("assistant.status.retry")
            }
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("assistant.status.failed")
        }

        // MARK: - Drafting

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

                            if let barcode = store.initialBarcode,
                               store.purpose == .customFood {
                                Label {
                                    Text(
                                        String(
                                            format: String(localized: "assistant.barcodeNote"),
                                            barcode
                                        )
                                    )
                                    .font(.caption)
                                } icon: {
                                    Image(systemName: "barcode")
                                }
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("assistant.barcodeNote")
                            }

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
                        if isNearBottom { hasUnreadResponse = false }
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
                            .buttonStyle(.borderedProminent)
                            .padding()
                            .accessibilityIdentifier("assistant.newResponse")
                        }
                    }
                }

                Divider()
                composer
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
                            : String(localized: "assistant.transcript.assistant")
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
                    alignment: message.role == .user ? .trailing : .leading
                )
                .background(
                    message.role == .user
                        ? AnyShapeStyle(Color.accentColor.opacity(0.12))
                        : AnyShapeStyle(.quaternary.opacity(0.4)),
                    in: RoundedRectangle(cornerRadius: 10)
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
                            draft.name
                        )
                        if let brand = draft.brand {
                            labeledValue(
                                String(localized: "assistant.draft.brand"),
                                brand
                            )
                        }
                        if let barcode = draft.barcode {
                            labeledValue(
                                String(localized: "assistant.draft.barcode"),
                                barcode
                            )
                        }
                        if !draft.categories.isEmpty {
                            labeledValue(
                                String(localized: "assistant.draft.categories"),
                                draft.categories.joined(separator: ", ")
                            )
                        }
                        if let quantity = draft.defaultQuantity, let unit = draft.defaultUnit {
                            labeledValue(
                                String(localized: "assistant.draft.defaultPortion"),
                                "\(DisplayNumberFormat.decimal(quantity)) \(unit)"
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
                                    unit: nutrientUnit(nutrient)
                                )
                            })
                            .font(.caption)
                        }

                        if !draft.servings.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "assistant.draft.servings"))
                                    .font(.subheadline.weight(.semibold))
                                ForEach(draft.servings, id: \.unit) { serving in
                                    Text(verbatim: "1 \(serving.unit) = \(DisplayNumberFormat.decimal(serving.gramsPerUnit)) g")
                                        .font(.caption)
                                }
                            }
                        }

                        if let suggested = draft.suggestedLog {
                            labeledValue(
                                String(localized: "assistant.draft.suggestedLog"),
                                "\(DisplayNumberFormat.decimal(suggested.amount)) \(suggested.unit) "
                                    + "(\(DisplayNumberFormat.decimal(suggested.totalWeightGrams)) g)"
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
            if case .failed(let error) = store.request {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(
                            String(localized: "assistant.error.title"),
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.headline)
                        Text(error.message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if store.canRetryRequest {
                            Button(String(localized: "assistant.retry")) {
                                store.send(.retryRequest)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("assistant.retry")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("assistant.error")
            }
        }

        private var sendingRow: some View {
            HStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "assistant.sending"))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "assistant.cancel"), role: .cancel) {
                    store.send(.cancelRequest)
                }
                .accessibilityIdentifier("assistant.cancel")
            }
            .accessibilityIdentifier("assistant.sending")
        }

        private var composer: some View {
            VStack(alignment: .leading, spacing: 8) {
                if let composerError = store.composerError {
                    Text(composerError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("assistant.composer.error")
                }
                HStack(alignment: .bottom, spacing: 10) {
                    TextField(
                        String(localized: "assistant.composer.placeholder"),
                        text: Binding(
                            get: { store.composerText },
                            set: { store.send(.composerChanged($0)) }
                        ),
                        axis: .vertical
                    )
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...6)
                    .focused($isComposerFocused)
                    .disabled(store.isSending)
                    .accessibilityIdentifier("assistant.composer")
                    .accessibilityLabel(String(localized: "assistant.composer.label"))

                    Button(String(localized: "assistant.send")) {
                        followsNextResponse = true
                        store.send(.send)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canSend)
                    .accessibilityIdentifier("assistant.send")
                }
            }
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }

        // MARK: - Helpers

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

        private func nutrientLabel(_ code: String) -> String {
            switch code {
            case NutrientCodes.energyKcal:
                return String(localized: "barcode.nutrient.energy")
            case NutrientCodes.proteinG:
                return String(localized: "barcode.nutrient.protein")
            case NutrientCodes.carbsG:
                return String(localized: "barcode.nutrient.carbs")
            case NutrientCodes.fatG:
                return String(localized: "barcode.nutrient.fat")
            default:
                return code
            }
        }

        private func nutrientUnit(_ nutrient: AssistantDraftNutrient) -> String {
            switch nutrient.code {
            case NutrientCodes.energyKcal:
                return "kcal"
            case NutrientCodes.proteinG, NutrientCodes.carbsG,
                 NutrientCodes.fatG, NutrientCodes.fiberG:
                return "g"
            default:
                return ""
            }
        }
    }
}
