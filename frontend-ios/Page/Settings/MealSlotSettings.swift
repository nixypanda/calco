import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct MealSlotSettings {
    public typealias RequestContext = DiarySettings.RequestContext
    public typealias SettingsPhase<Value: Equatable & Sendable> = DiarySettings.SettingsPhase<Value>
    public typealias Lifecycle = DiarySettings.Lifecycle
    public typealias Failure = DiarySettings.Failure
    public enum PreferencesSaveState: Equatable, Sendable {
        case idle
        case saving
        case savedPendingDelivery
        case failed(String)
        case needsReconciliation(String, PreferencesReconciliation)
        case reconciling(String, PreferencesReconciliation)

        public var isSaving: Bool {
            switch self {
            case .saving, .reconciling: true
            default: false
            }
        }

        public var isReconciliation: Bool {
            switch self {
            case .needsReconciliation, .reconciling: true
            default: false
            }
        }

        public var errorMessage: String? {
            switch self {
            case let .failed(message),
                 let .needsReconciliation(message, _),
                 let .reconciling(message, _):
                message
            default:
                nil
            }
        }
    }

    public struct PreferencesReconciliation: Equatable, Sendable {
        public let context: RequestContext
        public let requested: DiaryPreferences
        public let previous: DiaryPreferences
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let id: UUID
        public let accountID: String
        public let sessionGeneration: UInt64

        public var prefsPhase: SettingsPhase<DiaryPreferences> = .idle
        public var selectedSlots: Set<MealSlot> = []
        public var prefsSave: PreferencesSaveState = .idle
        public var prefsLoadToken = 0

        public var lifecycle: Lifecycle = .active

        public init(
            accountID: String,
            sessionGeneration: UInt64,
            id: UUID = UUID(),
        ) {
            self.id = id
            self.accountID = accountID
            self.sessionGeneration = sessionGeneration
        }

        public var isSaving: Bool {
            prefsSave.isSaving
        }

        public var isAwaitingSavedDelivery: Bool {
            prefsSave == .savedPendingDelivery
        }

        public var isLeaveGuarded: Bool {
            hasUnsavedPreferencesChanges || isSaving || isAwaitingSavedDelivery
        }

        public var isSessionExpired: Bool {
            lifecycle == .expired
        }

        public var canEditForm: Bool {
            lifecycle == .active && !isSaving && !isAwaitingSavedDelivery
        }

        public var canSavePreferences: Bool {
            guard canEditForm, hasUnsavedPreferencesChanges else { return false }
            switch prefsSave {
            case .idle, .failed:
                break
            case .saving, .savedPendingDelivery, .needsReconciliation, .reconciling:
                return false
            }
            if case .loaded = prefsPhase {
                return true
            } else {
                return false
            }
        }

        public var canEditPreferenceFields: Bool {
            canEditForm && !prefsSave.isReconciliation
        }

        public var hasUnsavedPreferencesChanges: Bool {
            guard case let .loaded(preferences) = prefsPhase else { return false }
            return selectedSlots != preferences.enabledSlots
        }

        public var preferencesValidationMessage: String? {
            guard case .loaded = prefsPhase else { return nil }
            return selectedSlots.isEmpty ? String(localized: "settings.slots.error.empty") : nil
        }

        public var preferencesSaveErrorMessage: String? {
            guard let message = prefsSave.errorMessage else { return nil }
            return message == preferencesValidationMessage ? nil : message
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                settingsID: id,
            )
        }
    }

    public enum Action: Equatable, Sendable {
        case task
        case load
        case closeTapped
        case retryPreferences
        case toggleSlot(MealSlot, Bool)
        case savePreferences
        case checkSavedPreferences
        case prefsReceived(context: RequestContext, token: Int, result: Result<DiaryPreferences, Failure>)
        case prefsSaveReceived(context: RequestContext, token: Int, result: Result<DiaryPreferences, Failure>)
        case prefsReconcileReceived(context: RequestContext, token: Int, result: Result<DiaryPreferences, Failure>)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case preferencesSaved(
            settingsID: UUID,
            generation: UInt64,
            prefs: DiaryPrefs,
        )
        case sessionExpired(settingsID: UUID, generation: UInt64)
        case close(settingsID: UUID)
    }

    @Dependency(\.diarySettingsClient) private var client

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .task:
                guard state.prefsPhase == .idle, state.canEditForm else { return .none }
                return .send(.load)

            case .load:
                guard state.canEditForm else { return .none }
                state.prefsLoadToken += 1
                state.prefsPhase = .loading
                state.prefsSave = .idle
                return fetchPreferences(context: state.requestContext, token: state.prefsLoadToken)

            case .closeTapped:
                guard !state.isSaving, !state.isAwaitingSavedDelivery else { return .none }
                return .send(.delegate(.close(settingsID: state.id)))

            case .retryPreferences:
                guard state.canEditForm else { return .none }
                state.prefsLoadToken += 1
                let token = state.prefsLoadToken
                state.prefsPhase = .loading
                state.prefsSave = .idle
                return fetchPreferences(context: state.requestContext, token: token)

            case let .toggleSlot(slot, enabled):
                guard state.canEditPreferenceFields else { return .none }
                if enabled {
                    state.selectedSlots.insert(slot)
                } else {
                    state.selectedSlots.remove(slot)
                }
                switch state.prefsSave {
                case .failed:
                    state.prefsSave = .idle
                default:
                    break
                }
                return .none

            case .savePreferences:
                guard state.canSavePreferences,
                      case .loaded = state.prefsPhase else { return .none }
                guard !state.selectedSlots.isEmpty else {
                    state.prefsSave = .failed(String(localized: "settings.slots.error.empty"))
                    return .none
                }

                let token = state.prefsLoadToken
                let context = state.requestContext
                let request = DiaryPreferences(enabledSlots: state.selectedSlots)
                state.prefsSave = .saving
                let client = client
                return .run { send in
                    do {
                        let preferences = try await client.updatePreferences(context, request)
                        await send(.prefsSaveReceived(context: context, token: token, result: .success(preferences)))
                    } catch {
                        await send(.prefsSaveReceived(
                            context: context,
                            token: token,
                            result: .failure(DiarySettings.mapFailure(error)),
                        ))
                    }
                }

            case .checkSavedPreferences:
                guard state.lifecycle == .active,
                      !state.isSaving,
                      case let .needsReconciliation(message, pending) = state.prefsSave
                else {
                    return .none
                }
                return performPreferencesReconciliation(
                    pending,
                    token: state.prefsLoadToken,
                    message: message,
                    state: &state,
                )

            case let .prefsReceived(context, token, result):
                guard Self.isCurrent(context, in: state),
                      token == state.prefsLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                switch result {
                case let .failure(failure):
                    if failure == .unauthorized {
                        return expire(state: &state)
                    }
                    state.prefsPhase = .failed(failure.message, pose: .from(failure))
                    return .none
                case let .success(preferences):
                    guard !preferences.enabledSlots.isEmpty else {
                        state.prefsPhase = .failed(String(localized: "settings.error.generic"))
                        return .none
                    }
                    applyLoadedPreferences(state: &state, preferences: preferences)
                    state.prefsSave = .idle
                    return .none
                }

            case let .prefsSaveReceived(context, token, result):
                guard Self.isCurrent(context, in: state),
                      token == state.prefsLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                switch result {
                case let .success(preferences):
                    return applySavedPreferences(state: &state, preferences: preferences)
                case let .failure(failure):
                    switch failure {
                    case .unauthorized:
                        state.prefsSave = .failed(failure.message)
                        return expire(state: &state)
                    case let .rejected(message), let .message(message):
                        state.prefsSave = .failed(message)
                        return .none
                    case .ambiguous, .unreachable, .cancelled:
                        let message = failure.message
                        guard case let .loaded(previous) = state.prefsPhase else {
                            state.prefsSave = .failed(message)
                            return .none
                        }
                        let attempt = PreferencesReconciliation(
                            context: context,
                            requested: DiaryPreferences(enabledSlots: state.selectedSlots),
                            previous: previous,
                        )
                        state.prefsSave = .needsReconciliation(message, attempt)
                        return performPreferencesReconciliation(
                            attempt,
                            token: token,
                            message: message,
                            state: &state,
                        )
                    }
                }

            case let .prefsReconcileReceived(context, token, result):
                guard Self.isCurrent(context, in: state),
                      token == state.prefsLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                guard case let .reconciling(_, pending) = state.prefsSave,
                      pending.context == context else { return .none }
                switch result {
                case let .failure(failure):
                    if failure == .unauthorized {
                        state.prefsSave = .failed(failure.message)
                        return expire(state: &state)
                    }
                    state.prefsSave = .needsReconciliation(
                        String(localized: "settings.slots.error.reconcileFailed"),
                        pending,
                    )
                    return .none
                case let .success(preferences):
                    guard !preferences.enabledSlots.isEmpty else {
                        state.prefsSave = .needsReconciliation(
                            String(localized: "settings.slots.error.reconcileFailed"),
                            pending,
                        )
                        return .none
                    }
                    let canonical = DiaryPreferences(enabledSlots: preferences.enabledSlots)
                    if canonical == pending.requested {
                        return applySavedPreferences(state: &state, preferences: canonical)
                    }
                    state.prefsPhase = .loaded(canonical)
                    state.prefsSave = .failed(canonical == pending.previous
                        ? String(localized: "settings.slots.error.reconciled")
                        : String(localized: "settings.slots.error.reconciledChanged"))
                    return .none
                }

            case .delegate:
                return .none
            }
        }
    }

    private func fetchPreferences(context: RequestContext, token: Int) -> Effect<Action> {
        let client = client
        return .run { send in
            do {
                let preferences = try await client.fetchPreferences(context)
                await send(.prefsReceived(context: context, token: token, result: .success(preferences)))
            } catch {
                await send(.prefsReceived(
                    context: context,
                    token: token,
                    result: .failure(DiarySettings.mapLoadFailure(error)),
                ))
            }
        }
    }

    private func performPreferencesReconciliation(
        _ pending: PreferencesReconciliation,
        token: Int,
        message: String,
        state: inout State,
    ) -> Effect<Action> {
        state.prefsSave = .reconciling(message, pending)
        let client = client
        let context = pending.context
        return .run { send in
            do {
                let preferences = try await client.fetchPreferences(context)
                await send(.prefsReconcileReceived(context: context, token: token, result: .success(preferences)))
            } catch {
                await send(.prefsReconcileReceived(
                    context: context,
                    token: token,
                    result: .failure(DiarySettings.mapFailure(error)),
                ))
            }
        }
    }

    private func expire(state: inout State) -> Effect<Action> {
        guard state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
        state.lifecycle = .expired
        let message = String(localized: "diary.error.sessionExpired")
        state.prefsPhase = .failed(message, pose: .signedOut)
        if state.prefsSave.isSaving {
            state.prefsSave = .failed(message)
        }
        return .send(.delegate(.sessionExpired(
            settingsID: state.id,
            generation: state.sessionGeneration,
        )))
    }

    private func applyLoadedPreferences(state: inout State, preferences: DiaryPreferences) {
        let canonical = DiaryPreferences(enabledSlots: preferences.enabledSlots)
        state.prefsPhase = .loaded(canonical)
        state.selectedSlots = canonical.enabledSlots
    }

    private func applySavedPreferences(state: inout State, preferences: DiaryPreferences) -> Effect<Action> {
        guard !preferences.enabledSlots.isEmpty else {
            state.prefsSave = .failed(String(localized: "settings.error.generic"))
            return .none
        }
        let canonical = DiaryPreferences(enabledSlots: preferences.enabledSlots)
        state.prefsPhase = .loaded(canonical)
        state.selectedSlots = canonical.enabledSlots
        state.prefsSave = .savedPendingDelivery
        return .send(.delegate(.preferencesSaved(
            settingsID: state.id,
            generation: state.sessionGeneration,
            prefs: CalCoStoreMapping.diaryPrefs(from: canonical),
        )))
    }

    private static func isCurrent(_ context: RequestContext, in state: State) -> Bool {
        context == state.requestContext
    }

    private static func next(_ token: inout Int) -> Int {
        token += 1
        return token
    }
}

public extension MealSlotSettings {
    struct Content: View {
        @Bindable private var store: StoreOf<MealSlotSettings>
        // Split pane with a lone detail: system Back would only reach the
        // empty pane, so hide it; the guarded chevron below still discards.
        private let hidesBack: Bool
        @SwiftUI.State private var isDiscardPresented = false

        public init(store: StoreOf<MealSlotSettings>, hidesBack: Bool = false) {
            self.store = store
            self.hidesBack = hidesBack
        }

        public var body: some View {
            Form { mealSlotSection }
                .scrollContentBackground(.hidden)
                .background(FamilyPalette.paper)
                .accessibilityIdentifier("settings.slots")
                .navigationTitle(String(localized: "settings.slots.title"))
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarBackButtonHidden(store.isLeaveGuarded || hidesBack)
                .interactiveDismissDisabled(store.isLeaveGuarded)
                .toolbar {
                    if store.isLeaveGuarded {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                isDiscardPresented = true
                            } label: {
                                Label(String(localized: "library.common.back"), systemImage: "chevron.left")
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .disabled(store.isSaving || store.isAwaitingSavedDelivery)
                            .accessibilityIdentifier("settings.slots.back")
                        }
                    }
                    if !store.prefsSave.isReconciliation {
                        ToolbarItem(placement: .confirmationAction) {
                            Button { store.send(.savePreferences) } label: {
                                saveButtonLabel(
                                    title: String(localized: "settings.slots.save"),
                                    saving: store.prefsSave == .saving,
                                )
                            }
                            .disabled(!store.canSavePreferences)
                            .accessibilityIdentifier("settings.slots.save")
                        }
                    }
                }
                .alert(String(localized: "diary.editor.discard.title"), isPresented: $isDiscardPresented) {
                    Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                        store.send(.closeTapped)
                    }
                    Button(String(localized: "diary.common.cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized: "editor.discard.message"))
                }
                .task { await store.send(.task).finish() }
        }

        private func slotBinding(_ slot: MealSlot) -> Binding<Bool> {
            Binding(
                get: { store.selectedSlots.contains(slot) },
                set: { desired in
                    store.send(.toggleSlot(slot, desired))
                },
            )
        }

        private var mealSlotSection: some View {
            Section {
                switch store.prefsPhase {
                case .idle, .loading:
                    loadingRow(identifier: "settings.slots.loading")
                case let .failed(message, pose):
                    loadFailureRow(
                        message: message,
                        pose: pose,
                        identifier: "settings.slots.error",
                        retryIdentifier: "settings.slots.retry",
                    ) {
                        Task { await store.send(.retryPreferences).finish() }
                    }
                case .loaded:
                    ForEach(MealSlot.allCases, id: \.self) { slot in
                        Toggle(isOn: slotBinding(slot)) {
                            Text(DiaryLabels.mealSlotName(slot))
                        }
                        .disabled(!store.canEditPreferenceFields)
                        .accessibilityIdentifier("settings.slots.\(slot.rawValue)")
                    }

                    if let message = store.preferencesValidationMessage {
                        validationText(message, identifier: "settings.slots.validationError")
                    }
                    if let message = store.preferencesSaveErrorMessage {
                        validationText(message, identifier: "settings.slots.saveError")
                    }

                    if store.prefsSave.isReconciliation {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Spacing.m) { preferencesSaveControls }
                            VStack(alignment: .leading, spacing: Spacing.s) { preferencesSaveControls }
                        }
                    }
                }
            } footer: {
                if case .loaded = store.prefsPhase {
                    Text(String(localized: "settings.slots.description"))
                }
            }
            .listRowBackground(FamilyPalette.card)
        }

        @ViewBuilder
        private var preferencesSaveControls: some View {
            if store.prefsSave.isReconciliation {
                Button(String(localized: "settings.slots.reconcile")) {
                    store.send(.checkSavedPreferences)
                }
                .buttonStyle(.bordered)
                .disabled(store.isSaving)
                .accessibilityIdentifier("settings.slots.reconcile")
            }
        }

        private func loadingRow(identifier: String) -> some View {
            ContentState(kind: .loading(message: String(localized: "settings.loading")), placement: .row)
                .accessibilityIdentifier(identifier)
        }

        private func loadFailureRow(
            message: String,
            pose: RingoFailurePose?,
            identifier: String,
            retryIdentifier: String,
            retry: @escaping @MainActor () -> Void,
        ) -> some View {
            ContentState.loadFailure(
                message: message,
                pose: pose,
                retry: UiAction(
                    String(localized: "diary.common.retry"),
                    identifier: retryIdentifier,
                    perform: retry,
                ),
                messageIdentifier: identifier,
            )
        }

        private func validationText(_ message: String, identifier: String) -> some View {
            Notice(message: message, tone: .error, messageIdentifier: identifier)
        }

        private func saveButtonLabel(title: String, saving: Bool) -> some View {
            HStack(spacing: Spacing.s) {
                if saving {
                    ProgressView()
                        .accessibilityHidden(true)
                }
                Text(saving ? String(localized: "diary.editor.saving") : title)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }
}
