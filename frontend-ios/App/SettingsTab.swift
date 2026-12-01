import ComposableArchitecture
import SwiftUI

@Reducer
public struct SettingsTab {
    @Reducer
    public enum Path {
        case accountSettings(SettingsApiKeys)
    }

    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public let accountID: String
        public var settings: DiarySettings.State
        public var path = StackState<Path.State>()

        public var apiKeysClipboardReceipt: APIKeyClipboardReceipt? {
            for element in path {
                if case let .accountSettings(settings) = element {
                    return settings.clipboardReceipt
                }
            }
            return nil
        }

        public init(
            sessionGeneration: UInt64,
            accountID: String,
            today: LocalDiaryDate,
            settingsID: UUID,
        ) {
            self.sessionGeneration = sessionGeneration
            self.accountID = accountID
            settings = DiarySettings.State(
                accountID: accountID,
                today: today,
                timeZone: .current,
                sessionGeneration: sessionGeneration,
                id: settingsID,
                locale: .current,
            )
        }
    }

    public enum Action: Sendable {
        case settings(DiarySettings.Action)
        case path(StackActionOf<Path>)
        case todayChanged(LocalDiaryDate)
        case clearAPIKeyClipboard
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case goalSaved(targets: DiaryGoalTargets, effectiveDate: LocalDiaryDate)
        case preferencesSaved(DiaryPrefs)
        case sessionExpired
    }

    @Dependency(\.date) var date

    static func clearAPIKeyClipboards(_ state: inout State) {
        for id in state.path.ids {
            guard case var .accountSettings(child)? = state.path[id: id] else { continue }
            SettingsApiKeys().clearOnDismiss(&child)
            state.path[id: id] = .accountSettings(child)
        }
    }

    public var body: some ReducerOf<Self> {
        Scope(state: \.settings, action: \.settings) {
            DiarySettings()
        }
        Reduce(core)
            .forEach(\.path, action: \.path)
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case .settings(.delegate(.openAccountSettings)):
            guard !state.path.contains(where: { element in
                if case .accountSettings = element {
                    return true
                }
                return false
            }) else { return .none }
            state.path.append(.accountSettings(SettingsApiKeys.State(
                accountID: state.accountID,
                generation: state.sessionGeneration,
                now: date(),
            )))
            return .none

        case let .settings(.delegate(.goalSaved(_, _, targets, date))):
            return .send(.delegate(.goalSaved(targets: targets, effectiveDate: date)))

        case let .settings(.delegate(.preferencesSaved(_, _, prefs))):
            return .send(.delegate(.preferencesSaved(prefs)))

        case .settings(.delegate(.sessionExpired)):
            return .send(.delegate(.sessionExpired))

        case .path(.element(_, .accountSettings(.delegate(.sessionExpired)))):
            return .send(.delegate(.sessionExpired))

        case let .path(.popFrom(id)):
            if case var .accountSettings(child)? = state.path[id: id] {
                SettingsApiKeys().clearOnDismiss(&child)
                state.path[id: id] = .accountSettings(child)
            }
            return .none

        case let .todayChanged(today):
            return .send(.settings(.todayChanged(today)))

        case .clearAPIKeyClipboard:
            Self.clearAPIKeyClipboards(&state)
            return .none

        case .settings, .path, .delegate:
            return .none
        }
    }
}

extension SettingsTab.Path.State: Equatable {}
extension SettingsTab.Path.State: Sendable {}
extension SettingsTab.Path.Action: Sendable {}

public extension SettingsTab {
    struct Content: View {
        @Bindable private var store: StoreOf<SettingsTab>
        private let onSignOut: () -> Void
        private let connectedServer: URL?

        public init(
            store: StoreOf<SettingsTab>,
            onSignOut: @escaping () -> Void,
            connectedServer: URL?,
        ) {
            self.store = store
            self.onSignOut = onSignOut
            self.connectedServer = connectedServer
        }

        public var body: some View {
            NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
                DiarySettings.Content(
                    store: store.scope(state: \.settings, action: \.settings),
                    onSignOut: onSignOut,
                    connectedServer: connectedServer,
                )
            } destination: { pathStore in
                switch pathStore.case {
                case let .accountSettings(accountStore):
                    SettingsApiKeys.Content(store: accountStore)
                }
            }
        }
    }
}
