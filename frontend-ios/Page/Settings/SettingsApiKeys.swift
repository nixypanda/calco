import ComposableArchitecture
import Dependencies
import Foundation
import SwiftUI

// Account Settings / personal API keys reducer.
//
// A newly created secret lives only in this feature State until the user finishes
// the reveal. It is never persisted. Ambiguous creates refresh metadata (GET
// only) instead of retrying the POST. 401, account change, sign-out and
// dismissal clear session-scoped state and any receipt-owned clipboard secret.
// Every RPC carries captured account/generation/requestID; the live client
// guards before transport and completions re-check identity.

public enum APIKeyListPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded([APIKey])
    /// Existing keys stay visible during a refresh: one lifecycle case, not an
    /// independent `isRefreshing` boolean beside `loaded`.
    case refreshing(previous: [APIKey])
    case failed(String)

    public var keys: [APIKey] {
        switch self {
        case let .loaded(keys), let .refreshing(previous: keys): keys
        case .idle, .loading, .failed: []
        }
    }

    public var isRefreshing: Bool {
        if case .refreshing = self {
            true
        } else {
            false
        }
    }
}

@Reducer
public struct SettingsApiKeys {
    @ObservableState
    public struct State: Equatable {
        public let accountID: String
        public let generation: UInt64

        public var keys: [APIKey] = []
        public var listPhase: APIKeyListPhase = .idle
        public var listNotice: String?

        public var isCreatePresented = false
        public var draftName = ""
        public var draftScope: APIKeyCreatableScope = .read
        public var draftExpiry: APIKeyExpiryChoice = .default
        public var createState: APIKeyCreateState = .editing
        public var createdKey: CreatedAPIKey?
        public var isSecretObscured = false
        public var copyState: APIKeyCopyState = .idle
        public var uncertainMetadataRefreshFailed = false

        public var revokeTarget: APIKey?
        public var revokingKeyID: String?
        public var revokeState: APIKeyRevokeState = .idle

        public var clipboardReceipt: APIKeyClipboardReceipt?
        public var isSceneActive = true
        public var now: Date

        public static let maximumActiveKeys = 10

        var hasLoaded = false
        var hasAttemptedCreate = false
        var sessionExpired = false
        var isUncertainRefresh = false
        var activeListRequestID: UUID?
        var activeCreateRequestID: UUID?
        var activeRevokeRequestID: UUID?

        public init(accountID: String, generation: UInt64, now: Date = Date()) {
            self.accountID = accountID
            self.generation = generation
            self.now = now
        }

        public var isMetadataReady: Bool {
            if case .loaded = listPhase {
                true
            } else {
                false
            }
        }

        public var activeKeyCount: Int {
            keys.filter { !$0.isExpired(at: now) }.count
        }

        public var hasReachedActiveKeyLimit: Bool {
            activeKeyCount >= Self.maximumActiveKeys
        }

        public var isLoadingFirstPage: Bool {
            if case .loading = listPhase {
                true
            } else {
                false
            }
        }

        public var isSessionExpired: Bool {
            sessionExpired
        }

        public var isRevoking: Bool {
            revokingKeyID != nil
        }

        public var isBusy: Bool {
            createState == .submitting || isRevoking
        }

        public var revokeErrorMessage: String? {
            if case let .failed(message) = revokeState {
                message
            } else {
                nil
            }
        }

        public var createErrorMessage: String? {
            if case let .failed(message) = createState {
                message
            } else {
                nil
            }
        }

        public var createUncertainMessage: String? {
            if case let .uncertain(message) = createState {
                message
            } else {
                nil
            }
        }

        public var isCreateFormEnabled: Bool {
            guard isCreatePresented,
                  createdKey == nil,
                  !sessionExpired else { return false }
            switch createState {
            case .submitting, .uncertain, .created: return false
            case .editing, .failed: return true
            }
        }

        public var isCreateSubmitDisabled: Bool {
            guard isCreateFormEnabled else { return true }
            return hasReachedActiveKeyLimit
        }

        public var nameValidationMessage: String? {
            guard hasAttemptedCreate || !draftName.isEmpty else { return nil }
            switch APIKeyNameValidator.validatedName(from: draftName) {
            case .success: return nil
            case .failure(.required): return String(localized: "apiKeys.create.name.required")
            case .failure(.tooLong): return String(localized: "apiKeys.create.name.tooLong")
            case .failure(.invalidCharacters): return String(localized: "apiKeys.create.name.invalid")
            }
        }

        public var isSecretRevealed: Bool {
            createdKey != nil && !isSecretObscured
        }

        public var canCopySecret: Bool {
            createdKey != nil && !isSecretObscured
        }

        func requestContext(requestID: UUID) -> APIKeyRequestContext {
            APIKeyRequestContext(
                accountID: accountID, generation: generation, requestID: requestID,
            )
        }

        mutating func clearTransientCreateError() {
            if case .failed = createState {
                createState = .editing
            }
        }
    }

    public enum Action: Sendable {
        case onAppear
        case loadIfNeeded
        case load
        case refresh
        case nowUpdated(Date)
        case keysReceived(context: APIKeyRequestContext, keys: [APIKey])
        case loadFailed(context: APIKeyRequestContext, message: String, unauthorized: Bool)
        case presentCreateForm
        case cancelCreateForm
        case createSheetDidDisappear
        case draftNameChanged(String)
        case draftScopeChanged(APIKeyCreatableScope)
        case draftExpiryChanged(APIKeyExpiryChoice)
        case submitCreate
        case createReceived(context: APIKeyRequestContext, created: CreatedAPIKey)
        case createFailed(context: APIKeyRequestContext, error: APIKeyServiceError)
        case refreshMetadataForUncertainCreate
        case finishSecretReveal
        case hideSecret
        case revealSecret
        case copySecret
        case scenePhaseChanged(isActive: Bool)
        case requestRevoke(APIKey)
        case cancelRevoke
        case confirmRevoke
        case revokeReceived(context: APIKeyRequestContext, id: String)
        case revokeFailed(context: APIKeyRequestContext, error: APIKeyServiceError)
        case clearOnDismiss
        case accountChanged(String)
        case signOut
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(generation: UInt64)
        case accountChanged(id: String, generation: UInt64)
        case dismiss(generation: UInt64)
    }

    @Dependency(\.apiKeyClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce<State, Action> { (state: inout State, action: Action) -> Effect<Action> in
            switch action {
            case .onAppear, .loadIfNeeded:
                guard !state.hasLoaded else { return .none }
                state.hasLoaded = true
                return Self.startLoad(&state, client: client, uuid: uuid)

            case .load, .refresh:
                return Self.startLoad(&state, client: client, uuid: uuid)

            case let .nowUpdated(now):
                state.now = now
                return .none

            case let .keysReceived(request, keys):
                guard Self.isAuthorized(state, request: request),
                      state.activeListRequestID == request.requestID else { return .none }
                state.activeListRequestID = nil
                state.keys = keys
                state.listPhase = .loaded(keys)
                state.listNotice = nil
                state.isUncertainRefresh = false
                state.uncertainMetadataRefreshFailed = false
                if let target = state.revokeTarget,
                   !keys.contains(where: { $0.id == target.id })
                {
                    state.revokeTarget = nil
                }
                return .none

            case let .loadFailed(request, message, unauthorized):
                guard Self.isAuthorized(state, request: request),
                      state.activeListRequestID == request.requestID else { return .none }
                state.activeListRequestID = nil
                if unauthorized {
                    return Self.expireSession(&state, client: client)
                }
                let hadKeys = !state.keys.isEmpty
                if hadKeys {
                    state.listPhase = .loaded(state.keys)
                    state.listNotice = message
                } else {
                    state.listPhase = .failed(message)
                }
                if state.isUncertainRefresh {
                    state.uncertainMetadataRefreshFailed = true
                    state.isUncertainRefresh = false
                }
                return .none

            case .presentCreateForm:
                guard !state.sessionExpired, !state.isBusy, state.createdKey == nil else { return .none }
                guard state.isMetadataReady else { return .none }
                guard !state.hasReachedActiveKeyLimit else {
                    state.listNotice = String(localized: "apiKeys.limit.message")
                    return .none
                }
                Self.resetCreateDraft(&state, client: client)
                state.isCreatePresented = true
                return .none

            case .cancelCreateForm:
                guard state.createState != .submitting, state.createdKey == nil else { return .none }
                Self.resetCreateDraft(&state, client: client)
                state.isCreatePresented = false
                return .none

            case .createSheetDidDisappear:
                guard state.isCreatePresented else { return .none }
                Self.resetCreateDraft(&state, client: client)
                state.isCreatePresented = false
                return .none

            case let .draftNameChanged(name):
                guard name != state.draftName else { return .none }
                state.draftName = name
                state.clearTransientCreateError()
                return .none

            case let .draftScopeChanged(scope):
                guard scope != state.draftScope else { return .none }
                state.draftScope = scope
                state.clearTransientCreateError()
                return .none

            case let .draftExpiryChanged(expiry):
                guard expiry != state.draftExpiry else { return .none }
                state.draftExpiry = expiry
                state.clearTransientCreateError()
                return .none

            case .submitCreate:
                guard state.isCreateFormEnabled,
                      !state.hasReachedActiveKeyLimit,
                      !state.sessionExpired,
                      state.isMetadataReady else { return .none }
                state.hasAttemptedCreate = true
                guard case let .success(name) = APIKeyNameValidator.validatedName(from: state.draftName) else {
                    return .none
                }
                let requestModel = APIKeyCreateRequest(
                    name: name, scope: state.draftScope,
                    expiresInDays: state.draftExpiry.expiresInDays,
                )
                let request = state.requestContext(requestID: uuid())
                state.activeCreateRequestID = request.requestID
                state.createState = .submitting
                state.copyState = .idle
                return .run { send in
                    do {
                        let created = try await client.createKey(requestModel, request)
                        guard await Self.isCurrent(request, client: client) else { return }
                        await send(.createReceived(context: request, created: created))
                    } catch {
                        await Self.handleCreateError(
                            error, request: request, send: send, client: client,
                        )
                    }
                }

            case let .createReceived(request, created):
                guard Self.isAuthorized(state, request: request),
                      state.activeCreateRequestID == request.requestID else { return .none }
                state.activeCreateRequestID = nil
                state.createdKey = created
                // A response can land while the app is inactive. Never reveal a
                // freshly minted secret without an active, deliberate reveal.
                state.isSecretObscured = !state.isSceneActive
                state.copyState = .idle
                state.createState = .created
                if let index = state.keys.firstIndex(where: { $0.id == created.key.id }) {
                    state.keys[index] = created.key
                } else {
                    state.keys.insert(created.key, at: 0)
                }
                state.listPhase = .loaded(state.keys)
                state.listNotice = nil
                return .none

            case let .createFailed(request, error):
                guard Self.isAuthorized(state, request: request),
                      state.activeCreateRequestID == request.requestID else { return .none }
                state.activeCreateRequestID = nil
                if error.isUnauthorized {
                    return Self.expireSession(&state, client: client)
                }
                if error.isAmbiguousCreateFailure {
                    state.createState = .uncertain(
                        String(localized: "apiKeys.create.uncertain.message"),
                    )
                    state.uncertainMetadataRefreshFailed = false
                    return Self.startUncertainRefresh(&state, client: client, uuid: uuid)
                }
                state.createState = .failed(Self.message(for: error))
                return .none

            case .refreshMetadataForUncertainCreate:
                guard case .uncertain = state.createState, !state.sessionExpired else { return .none }
                return Self.startUncertainRefresh(&state, client: client, uuid: uuid)

            case .finishSecretReveal:
                guard state.createdKey != nil else { return .none }
                Self.resetCreateDraft(&state, client: client)
                state.isCreatePresented = false
                return .none

            case .hideSecret:
                guard state.createdKey != nil else { return .none }
                state.isSecretObscured = true
                return .none

            case .revealSecret:
                guard state.createdKey != nil, state.isSceneActive else { return .none }
                state.isSecretObscured = false
                state.copyState = .idle
                return .none

            case .copySecret:
                guard let secret = state.createdKey?.secret, state.canCopySecret else { return .none }
                let receipt = client.copySecret(
                    secret.value,
                    state.accountID,
                    state.generation,
                )
                state.clipboardReceipt = receipt
                state.copyState = receipt == nil ? .failed : .copied
                return .none

            case let .scenePhaseChanged(isActive):
                state.isSceneActive = isActive
                guard !isActive, state.createdKey != nil else { return .none }
                state.isSecretObscured = true
                state.copyState = .idle
                return .none

            case let .requestRevoke(key):
                guard !state.sessionExpired,
                      !state.isCreatePresented,
                      !state.isBusy,
                      state.revokeTarget == nil else { return .none }
                state.revokeState = .idle
                state.revokeTarget = key
                return .none

            case .cancelRevoke:
                guard state.revokingKeyID == nil else { return .none }
                state.revokeTarget = nil
                state.revokeState = .idle
                return .none

            case .confirmRevoke:
                guard let target = state.revokeTarget,
                      state.revokingKeyID == nil,
                      !state.sessionExpired else { return .none }
                let request = state.requestContext(requestID: uuid())
                state.activeRevokeRequestID = request.requestID
                state.revokeTarget = nil
                state.revokingKeyID = target.id
                state.revokeState = .revoking
                return .run { send in
                    do {
                        try await client.revokeKey(target.id, request)
                        guard await Self.isCurrent(request, client: client) else { return }
                        await send(.revokeReceived(context: request, id: target.id))
                    } catch {
                        await Self.handleRevokeError(
                            error, request: request, send: send, client: client,
                        )
                    }
                }

            case let .revokeReceived(request, id):
                guard Self.isAuthorized(state, request: request),
                      state.activeRevokeRequestID == request.requestID else { return .none }
                state.activeRevokeRequestID = nil
                state.keys.removeAll { $0.id == id }
                // The list view renders `listPhase`, not `keys`. Keep the
                // displayed phase in sync on revoke success exactly as
                // `createReceived` does, or the revoked row stays on screen.
                state.listPhase = .loaded(state.keys)
                state.listNotice = nil
                state.revokingKeyID = nil
                state.revokeState = .idle
                return .none

            case let .revokeFailed(request, error):
                guard Self.isAuthorized(state, request: request),
                      state.activeRevokeRequestID == request.requestID else { return .none }
                state.activeRevokeRequestID = nil
                state.revokingKeyID = nil
                if error.isUnauthorized {
                    return Self.expireSession(&state, client: client)
                }
                state.revokeState = .failed(Self.message(for: error))
                return .none

            case .clearOnDismiss:
                clearOnDismiss(&state)
                return .none

            case let .accountChanged(newAccountID):
                guard newAccountID != state.accountID else { return .none }
                return .send(.delegate(.accountChanged(
                    id: newAccountID, generation: state.generation,
                )))

            case .signOut:
                Self.clearSessionScopedState(&state, client: client)
                return .none

            case .delegate:
                return .none
            }
        }
    }

    /// Synchronous cleanup shared with the parent before it removes this child.
    func clearOnDismiss(_ state: inout State) {
        Self.clearOwnedClipboardSecret(&state, client: client)
        guard state.createdKey != nil || state.clipboardReceipt != nil else { return }
        state.createdKey = nil
        state.isSecretObscured = false
        state.copyState = .idle
        state.uncertainMetadataRefreshFailed = false
        state.createState = .editing
        state.activeCreateRequestID = nil
    }

    /// Pure identity comparison; live @MainActor authority is awaited in effects.
    private static func isAuthorized(
        _ state: State, request: APIKeyRequestContext,
    ) -> Bool {
        request.accountID == state.accountID
            && request.generation == state.generation
    }

    private static func isCurrent(
        _ request: APIKeyRequestContext, client: APIKeyClient,
    ) async -> Bool {
        await MainActor.run {
            client.isCurrentSession(request.accountID, request.generation)
        }
    }

    private static func startLoad(
        _ state: inout State, client: APIKeyClient, uuid: UUIDGenerator,
    ) -> Effect<Action> {
        guard !state.sessionExpired else { return .none }
        let request = state.requestContext(requestID: uuid())
        state.activeListRequestID = request.requestID
        let hadKeys = !state.keys.isEmpty
        state.listPhase = hadKeys ? .refreshing(previous: state.keys) : .loading
        return .run { send in
            do {
                let keys = try await client.listKeys(request)
                guard await isCurrent(request, client: client) else { return }
                await send(.keysReceived(context: request, keys: keys))
            } catch {
                await handleLoadError(error, request: request, send: send, client: client)
            }
        }
    }

    private static func startUncertainRefresh(
        _ state: inout State, client: APIKeyClient, uuid: UUIDGenerator,
    ) -> Effect<Action> {
        guard case .uncertain = state.createState, !state.sessionExpired else { return .none }
        state.uncertainMetadataRefreshFailed = false
        state.isUncertainRefresh = true
        return startLoad(&state, client: client, uuid: uuid)
    }

    private static func handleLoadError(
        _ error: Error, request: APIKeyRequestContext,
        send: Send<Action>, client: APIKeyClient,
    ) async {
        guard await isCurrent(request, client: client) else { return }
        let serviceError = (error as? APIKeyServiceError) ?? .unknown
        await send(.loadFailed(
            context: request,
            message: message(for: serviceError),
            unauthorized: serviceError.isUnauthorized,
        ))
    }

    private static func handleCreateError(
        _ error: Error, request: APIKeyRequestContext,
        send: Send<Action>, client: APIKeyClient,
    ) async {
        guard await isCurrent(request, client: client) else { return }
        await send(.createFailed(
            context: request, error: (error as? APIKeyServiceError) ?? .unknown,
        ))
    }

    private static func handleRevokeError(
        _ error: Error, request: APIKeyRequestContext,
        send: Send<Action>, client: APIKeyClient,
    ) async {
        guard await isCurrent(request, client: client) else { return }
        await send(.revokeFailed(
            context: request, error: (error as? APIKeyServiceError) ?? .unknown,
        ))
    }

    private static func expireSession(
        _ state: inout State, client: APIKeyClient,
    ) -> Effect<Action> {
        guard !state.sessionExpired else { return .none }
        state.sessionExpired = true
        state.activeListRequestID = nil
        state.activeCreateRequestID = nil
        state.activeRevokeRequestID = nil
        let message = String(localized: "diary.error.sessionExpired")
        clearOwnedClipboardSecret(&state, client: client)
        state.keys = []
        state.listPhase = .failed(message)
        state.listNotice = nil
        state.isCreatePresented = false
        resetCreateDraftFields(&state)
        state.revokeTarget = nil
        state.revokingKeyID = nil
        state.revokeState = .idle
        return .send(.delegate(.sessionExpired(generation: state.generation)))
    }

    private static func clearSessionScopedState(
        _ state: inout State, client: APIKeyClient,
    ) {
        state.activeListRequestID = nil
        state.activeCreateRequestID = nil
        state.activeRevokeRequestID = nil
        state.hasLoaded = false
        state.sessionExpired = false
        state.keys = []
        state.listPhase = .idle
        state.listNotice = nil
        state.isCreatePresented = false
        resetCreateDraft(&state, client: client)
        state.revokeTarget = nil
        state.revokingKeyID = nil
        state.revokeState = .idle
    }

    private static func resetCreateDraft(
        _ state: inout State, client: APIKeyClient,
    ) {
        clearOwnedClipboardSecret(&state, client: client)
        state.activeCreateRequestID = nil
        resetCreateDraftFields(&state)
    }

    private static func resetCreateDraftFields(_ state: inout State) {
        state.draftName = ""
        state.draftScope = .read
        state.draftExpiry = .default
        state.hasAttemptedCreate = false
        state.createState = .editing
        state.createdKey = nil
        state.isSecretObscured = false
        state.copyState = .idle
        state.uncertainMetadataRefreshFailed = false
        state.isUncertainRefresh = false
    }

    private static func clearOwnedClipboardSecret(
        _ state: inout State, client: APIKeyClient,
    ) {
        guard let receipt = state.clipboardReceipt else { return }
        state.clipboardReceipt = nil
        client.clearSecret(receipt)
    }

    private static func message(for error: APIKeyServiceError) -> String {
        switch error {
        case .unauthorized: return String(localized: "diary.error.sessionExpired")
        case .networkUnavailable: return String(localized: "apiKeys.error.network")
        case .timedOut: return String(localized: "apiKeys.error.timeout")
        case .cancelled: return String(localized: "apiKeys.error.cancelled")
        case .rateLimited: return String(localized: "apiKeys.error.rateLimited")
        case .limitReached: return String(localized: "apiKeys.limit.message")
        case .notFound: return String(localized: "apiKeys.error.notFound")
        case let .rejected(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? String(localized: "apiKeys.error.rejected") : trimmed
        case .server: return String(localized: "apiKeys.error.server")
        case .invalidResponse: return String(localized: "apiKeys.error.invalidResponse")
        case .unknown: return String(localized: "apiKeys.error.unknown")
        }
    }
}

public extension SettingsApiKeys {
    struct Content: View {
        @Bindable private var store: StoreOf<SettingsApiKeys>
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @FocusState private var isNameFocused: Bool
        private let observedAccountID: String
        private let onClose: () -> Void

        public init(store: StoreOf<SettingsApiKeys>, onClose: @escaping () -> Void) {
            self.store = store
            observedAccountID = store.accountID
            self.onClose = onClose
        }

        private var backPlacement: ToolbarItemPlacement {
            #if os(iOS)
                .navigationBarLeading
            #else
                .navigation
            #endif
        }

        public var body: some View {
            Group {
                list
                    .navigationTitle(String(localized: "apiKeys.title"))
                #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                #endif
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                store.send(.presentCreateForm)
                            } label: {
                                Image(systemName: "plus")
                            }
                            .disabled(
                                store.hasReachedActiveKeyLimit
                                    || store.isLoadingFirstPage
                                    || store.isSessionExpired
                                    || store.isBusy
                                    || !store.isMetadataReady,
                            )
                            .accessibilityLabel(String(localized: "apiKeys.create"))
                            .accessibilityIdentifier("settings.apiKeys.create")
                        }
                    }
                    .refreshable { store.send(.refresh) }
                    .task { store.send(.onAppear) }
                    .onChange(of: scenePhase) { _, phase in
                        store.send(.scenePhaseChanged(isActive: phase == .active))
                    }
                    .onChange(of: observedAccountID) { _, newValue in
                        store.send(.accountChanged(newValue))
                    }
                    .sheet(isPresented: createSheetBinding) {
                        createSheet
                    }
                    .alert(
                        String(localized: "apiKeys.revoke.title"),
                        isPresented: revokeAlertBinding,
                        presenting: store.revokeTarget,
                    ) { _ in
                        Button(String(localized: "apiKeys.revoke.confirm"), role: .destructive) {
                            store.send(.confirmRevoke)
                        }
                        Button(String(localized: "diary.common.cancel"), role: .cancel) {
                            store.send(.cancelRevoke)
                        }
                    } message: { key in
                        Text(
                            String(
                                format: String(localized: "apiKeys.revoke.message"),
                                key.name,
                                key.tokenHint,
                            ),
                        )
                    }
                    .interactiveDismissDisabled(store.isCreatePresented || store.isRevoking)
            }
            .navigationBarBackButtonHidden(store.isBusy)
            .accessibilityIdentifier("settings.apiKeys")
            #if os(macOS)
                .frame(minWidth: 440, idealWidth: 540, maxWidth: 680)
            #endif
                .onDisappear { store.send(.clearOnDismiss) }
        }

        private func close() {
            guard !store.isBusy else { return }
            store.send(.clearOnDismiss)
            store.send(.delegate(.dismiss(generation: store.generation)))
            onClose()
        }

        // MARK: - List

        private var list: some View {
            List {
                if let notice = store.listNotice {
                    Section {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.apiKeys.notice")
                    }
                }

                if let message = store.revokeErrorMessage {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.apiKeys.revoke.error")
                    }
                }

                keysSection

                Section {
                    if store.hasReachedActiveKeyLimit {
                        Label(
                            String(localized: "apiKeys.limit.message"),
                            systemImage: "exclamationmark.circle",
                        )
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.apiKeys.limit")
                    }

                    Text(String(localized: "apiKeys.description"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("settings.apiKeys.list")
        }

        private var keysSection: some View {
            Section {
                switch store.listPhase {
                case .idle:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(String(localized: "apiKeys.loading"))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("settings.apiKeys.loading")

                case .loading:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(String(localized: "apiKeys.loading"))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("settings.apiKeys.loading")

                case let .failed(message):
                    VStack(alignment: .leading, spacing: 10) {
                        Text(message)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.apiKeys.error")
                        Button(String(localized: "diary.common.retry")) {
                            store.send(.refresh)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("settings.apiKeys.retry")
                    }

                case let .loaded(keys), let .refreshing(previous: keys):
                    if keys.isEmpty {
                        ContentUnavailableView {
                            Label(
                                String(localized: "apiKeys.empty.title"),
                                systemImage: "key",
                            )
                        } description: {
                            Text(String(localized: "apiKeys.empty.message"))
                        }
                        .accessibilityIdentifier("settings.apiKeys.empty")
                    } else {
                        ForEach(keys) { key in
                            keyRow(key)
                        }
                    }
                }

                if store.listPhase.isRefreshing {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(String(localized: "apiKeys.refreshing"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("settings.apiKeys.refreshing")
                }
            } header: {
                Text(String(localized: "apiKeys.list.title"))
            } footer: {
                Text(String(localized: "apiKeys.limit.footer"))
            }
        }

        private func keyRow(_ key: APIKey) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                Text(key.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityValue(
                        dynamicTypeSize.isAccessibilitySize ? metadataLabel(for: key) : "",
                    )

                Text(scopeLabel(key.scope))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(
                    String(
                        format: String(localized: "apiKeys.hint"),
                        key.tokenHint,
                    ),
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if !dynamicTypeSize.isAccessibilitySize {
                    Text(metadataLabel(for: key))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if key.isExpired(at: store.now) {
                    Label(
                        String(localized: "apiKeys.expired"),
                        systemImage: "clock.badge.exclamationmark",
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                }

                HStack(spacing: 10) {
                    if store.revokingKeyID == key.id {
                        ProgressView()
                        Text(String(localized: "apiKeys.revoking"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings.apiKeys.revoking")
                    } else {
                        Button(String(localized: "apiKeys.revoke"), role: .destructive) {
                            store.send(.requestRevoke(key))
                        }
                        .buttonStyle(.borderless)
                        .disabled(store.isBusy || store.isCreatePresented)
                        .accessibilityLabel(
                            String(format: String(localized: "apiKeys.revoke.named"), key.name),
                        )
                        .accessibilityIdentifier("settings.apiKeys.revoke.\(key.id)")
                    }
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.apiKeys.row.\(key.id)")
        }

        private func scopeLabel(_ scope: APIKeyScope) -> String {
            switch scope {
            case .read: String(localized: "apiKeys.scope.read")
            case .readWrite: String(localized: "apiKeys.scope.readWrite")
            case .unknown: String(localized: "apiKeys.scope.unknown")
            }
        }

        private func metadataLabel(for key: APIKey) -> String {
            var parts = [
                String(
                    format: String(localized: "apiKeys.created"),
                    APIKeyTimestamp.displayString(from: key.createdAt),
                ),
            ]
            if let lastUsedAt = key.lastUsedAt {
                parts.append(
                    String(
                        format: String(localized: "apiKeys.lastUsed"),
                        APIKeyTimestamp.displayString(from: lastUsedAt),
                    ),
                )
            } else {
                parts.append(String(localized: "apiKeys.neverUsed"))
            }
            if let expiresAt = key.expiresAt {
                parts.append(
                    String(
                        format: String(localized: "apiKeys.expires"),
                        APIKeyTimestamp.displayString(from: expiresAt),
                    ),
                )
            } else {
                parts.append(String(localized: "apiKeys.neverExpires"))
            }
            return parts.joined(separator: " · ")
        }

        // MARK: - Create / reveal sheet

        private var createSheetBinding: Binding<Bool> {
            Binding(
                get: { store.isCreatePresented },
                set: { isPresented in
                    if !isPresented {
                        store.send(.createSheetDidDisappear)
                    }
                },
            )
        }

        private var createSheet: some View {
            NavigationStack {
                Group {
                    if let created = store.createdKey {
                        secretReveal(created)
                    } else {
                        createForm
                    }
                }
                .navigationTitle(
                    store.createdKey == nil
                        ? String(localized: "apiKeys.create.title")
                        : String(localized: "apiKeys.secret.title"),
                )
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    if store.createdKey == nil {
                        ToolbarItem(placement: backPlacement) {
                            Button {
                                isNameFocused = false
                                store.send(.cancelCreateForm)
                            } label: {
                                Text(String(localized: "diary.common.cancel"))
                            }
                            .disabled(store.createState == .submitting)
                            .accessibilityIdentifier("settings.apiKeys.create.cancel")
                        }
                    }
                }
                .interactiveDismissDisabled()
                .onChange(of: scenePhase) { _, phase in
                    store.send(.scenePhaseChanged(isActive: phase == .active))
                }
                .onDisappear { store.send(.createSheetDidDisappear) }
            }
            #if os(iOS)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            #endif
            #if os(macOS)
            .frame(minWidth: 440, idealWidth: 540, maxWidth: 680)
            #endif
        }

        private var createForm: some View {
            Form {
                Section {
                    TextField(String(localized: "apiKeys.create.name"), text: nameBinding)
                        .focused($isNameFocused)
                        .submitLabel(.done)
                        .onSubmit { isNameFocused = false }
                        .disabled(!store.isCreateFormEnabled)
                        .accessibilityIdentifier("settings.apiKeys.create.name")

                    if let message = store.nameValidationMessage {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.apiKeys.create.nameError")
                    }
                } header: {
                    Text(String(localized: "apiKeys.create.details"))
                } footer: {
                    Text(String(localized: "apiKeys.create.description"))
                }

                Section {
                    Picker(
                        String(localized: "apiKeys.create.scope"),
                        selection: scopeBinding,
                    ) {
                        Text(String(localized: "apiKeys.scope.read"))
                            .tag(APIKeyCreatableScope.read)
                        Text(String(localized: "apiKeys.scope.readWrite"))
                            .tag(APIKeyCreatableScope.readWrite)
                    }
                    .pickerStyle(.inline)
                    .disabled(!store.isCreateFormEnabled)
                    .accessibilityIdentifier("settings.apiKeys.create.scope")

                    Text(scopeDescription(store.draftScope))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text(String(localized: "apiKeys.create.scope"))
                }

                Section {
                    Picker(
                        String(localized: "apiKeys.create.expiry"),
                        selection: expiryBinding,
                    ) {
                        ForEach(APIKeyExpiryChoice.allCases, id: \.self) { choice in
                            Text(expiryLabel(choice)).tag(choice)
                        }
                    }
                    .disabled(!store.isCreateFormEnabled)
                    .accessibilityIdentifier("settings.apiKeys.create.expiry")
                } header: {
                    Text(String(localized: "apiKeys.create.expiry"))
                }

                if let message = store.createErrorMessage {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.apiKeys.create.error")
                    }
                }

                if let message = store.createUncertainMessage {
                    Section {
                        Label(
                            String(localized: "apiKeys.create.uncertain.title"),
                            systemImage: "questionmark.circle",
                        )
                        .font(.headline)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("settings.apiKeys.create.uncertain")

                        Text(message)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)

                        if store.uncertainMetadataRefreshFailed {
                            Text(String(localized: "apiKeys.create.uncertain.refreshFailed"))
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.apiKeys.create.uncertain.refreshError")
                        }

                        Button(String(localized: "apiKeys.create.refresh")) {
                            store.send(.refreshMetadataForUncertainCreate)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("settings.apiKeys.create.refresh")
                    }
                }

                Section {
                    Text(String(localized: "apiKeys.create.storageWarning"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                createSubmitBar
            }
            .disabled(store.createState == .submitting)
            .accessibilityHidden(store.createState == .submitting)
            .overlay {
                if store.createState == .submitting {
                    submittingOverlay
                }
            }
        }

        private var createSubmitBar: some View {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    isNameFocused = false
                    store.send(.submitCreate)
                } label: {
                    HStack(spacing: 8) {
                        if store.createState == .submitting {
                            ProgressView().accessibilityHidden(true)
                        }
                        Text(
                            store.createState == .submitting
                                ? String(localized: "apiKeys.create.submitting")
                                : String(localized: "apiKeys.create.submit"),
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .disabled(store.isCreateSubmitDisabled)
                .accessibilityIdentifier("settings.apiKeys.create.submitBottom")
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
        }

        private var submittingOverlay: some View {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                    Text(String(localized: "apiKeys.create.submitting"))
                        .font(.headline)
                }
                .padding(24)
                .background(.background, in: RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.apiKeys.create.submitting")
        }

        private func scopeDescription(_ scope: APIKeyCreatableScope) -> String {
            switch scope {
            case .read: String(localized: "apiKeys.create.scope.readDescription")
            case .readWrite: String(localized: "apiKeys.create.scope.readWriteDescription")
            }
        }

        private func expiryLabel(_ choice: APIKeyExpiryChoice) -> String {
            switch choice {
            case .days30: String(localized: "apiKeys.create.expiry.30Days")
            case .days90: String(localized: "apiKeys.create.expiry.90Days")
            case .days365: String(localized: "apiKeys.create.expiry.365Days")
            case .never: String(localized: "apiKeys.create.expiry.never")
            }
        }

        // MARK: - One-time secret

        private func secretReveal(_ created: CreatedAPIKey) -> some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label(
                        String(localized: "apiKeys.secret.warning"),
                        systemImage: "exclamationmark.triangle.fill",
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.apiKeys.secret.warning")

                    if store.isSecretRevealed {
                        Text(created.secret.value)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .privacySensitive()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityIdentifier("settings.apiKeys.secret")

                        Button(String(localized: "apiKeys.secret.hide")) {
                            store.send(.hideSecret)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("settings.apiKeys.secret.hide")
                    } else {
                        Text(String(localized: "apiKeys.secret.hidden"))
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityIdentifier("settings.apiKeys.secret.hidden")

                        Button(String(localized: "apiKeys.secret.reveal")) {
                            store.send(.revealSecret)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("settings.apiKeys.secret.reveal")
                    }

                    HStack(spacing: 12) {
                        Button {
                            store.send(.copySecret)
                        } label: {
                            Label(
                                String(localized: "apiKeys.secret.copy"),
                                systemImage: "doc.on.doc",
                            )
                        }
                        .buttonStyle(.bordered)
                        .disabled(!store.canCopySecret)
                        .accessibilityLabel(String(localized: "apiKeys.secret.copy.accessibility"))
                        .accessibilityIdentifier("settings.apiKeys.secret.copy")

                        switch store.copyState {
                        case .idle: EmptyView()
                        case .copied:
                            Label(
                                String(localized: "apiKeys.secret.copied"),
                                systemImage: "checkmark.circle.fill",
                            )
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("settings.apiKeys.secret.copied")
                        case .failed:
                            Text(String(localized: "apiKeys.secret.copyFailed"))
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.apiKeys.secret.copyError")
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "apiKeys.secret.usage"))
                            .font(.subheadline)
                        Text(String(localized: "apiKeys.secret.usageExample"))
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }

                    Text(String(localized: "apiKeys.secret.storage"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        store.send(.finishSecretReveal)
                    } label: {
                        Text(String(localized: "apiKeys.close"))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("settings.apiKeys.secret.done")
                }
                .padding()
                .privacySensitive()
            }
        }

        private var revokeAlertBinding: Binding<Bool> {
            Binding(
                get: { store.revokeTarget != nil },
                set: { isPresented in
                    if !isPresented {
                        store.send(.cancelRevoke)
                    }
                },
            )
        }

        private var nameBinding: Binding<String> {
            Binding(get: { store.draftName }, set: { store.send(.draftNameChanged($0)) })
        }

        private var scopeBinding: Binding<APIKeyCreatableScope> {
            Binding(get: { store.draftScope }, set: { store.send(.draftScopeChanged($0)) })
        }

        private var expiryBinding: Binding<APIKeyExpiryChoice> {
            Binding(get: { store.draftExpiry }, set: { store.send(.draftExpiryChanged($0)) })
        }
    }
}
