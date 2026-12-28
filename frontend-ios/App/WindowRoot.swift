import ComposableArchitecture
import Foundation
import SwiftUI

public enum WindowTab: String, Codable, Equatable, Hashable, Sendable {
    case diary
    case library
    case account
    case assistant

    public var title: String {
        switch self {
        case .diary: String(localized: "tab.diary")
        case .library: String(localized: "library.title")
        case .account: String(localized: "tab.settings")
        case .assistant: String(localized: "chat.title")
        }
    }
}

@Reducer
public struct WindowRoot {
    @ObservableState
    public struct State: Equatable, Identifiable {
        public struct Identity: Equatable, Hashable, Sendable {
            public let accountID: String
            public let generation: UInt64
        }

        public let sessionGeneration: UInt64
        public let sessionAccountID: String
        public var serverURL: URL?
        public var today: LocalDiaryDate
        public var selectedTab: WindowTab
        public var diaryTab: DiaryTab.State
        public var libraryTab: LibraryTab.State
        public var settingsTab: SettingsTab.State
        public var assistantTab: AssistantChat.State

        public var id: Identity {
            Identity(accountID: sessionAccountID, generation: sessionGeneration)
        }

        public var apiKeysClipboardReceipt: APIKeyClipboardReceipt? {
            settingsTab.apiKeysClipboardReceipt
        }

        public init(
            sessionGeneration: UInt64,
            today: LocalDiaryDate,
            sessionAccountID: String = "",
            serverURL: URL? = nil,
            selectedTab: WindowTab = .diary,
        ) {
            self.sessionGeneration = sessionGeneration
            self.sessionAccountID = sessionAccountID
            self.serverURL = serverURL
            self.today = today
            self.selectedTab = selectedTab
            diaryTab = DiaryTab.State(
                sessionGeneration: sessionGeneration,
                accountID: sessionAccountID,
                today: today,
            )
            libraryTab = LibraryTab.State(
                sessionGeneration: sessionGeneration,
                accountID: sessionAccountID,
                today: today,
                libraryPresentationID: UUID(),
                mealsContextID: UUID(),
            )
            settingsTab = SettingsTab.State(
                sessionGeneration: sessionGeneration,
                accountID: sessionAccountID,
                today: today,
            )
            assistantTab = AssistantChat.State(
                accountID: sessionAccountID,
                sessionGeneration: sessionGeneration,
                today: today,
            )
        }
    }

    public enum Action: Sendable {
        case diaryTab(DiaryTab.Action)
        case libraryTab(LibraryTab.Action)
        case settingsTab(SettingsTab.Action)
        case assistantTab(AssistantChat.Action)
        case selectTab(WindowTab)
        case todayChanged(LocalDiaryDate)
        case signOut
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(selectedDate: LocalDiaryDate, generation: UInt64, reason: SessionUnavailableReason)
    }

    @Dependency(\.sessionClient) private var sessionClient

    public var body: some ReducerOf<Self> {
        Scope(state: \.diaryTab, action: \.diaryTab) {
            DiaryTab()
        }
        Scope(state: \.libraryTab, action: \.libraryTab) {
            LibraryTab()
        }
        Scope(state: \.settingsTab, action: \.settingsTab) {
            SettingsTab()
        }
        Scope(state: \.assistantTab, action: \.assistantTab) {
            AssistantChat()
        }
        Reduce(core)
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        let selectedDate = state.diaryTab.diary.diary.selectedDate

        switch action {
        case let .selectTab(tab):
            guard tab != state.selectedTab else { return .none }
            let leavingAccount = state.selectedTab == .account && tab != .account
            let stop = stopDepartingBarcode(&state)
            state.selectedTab = tab
            var effects: [Effect<Action>] = [stop]
            if leavingAccount {
                effects.append(.send(.settingsTab(.clearAPIKeyClipboard)))
            }
            return .concatenate(effects)

        case let .todayChanged(today):
            state.today = today
            return .concatenate(
                .send(.settingsTab(.todayChanged(today))),
                .send(.diaryTab(.todayChanged(today))),
                .send(.assistantTab(.todayChanged(today))),
                .send(.libraryTab(.todayChanged(today))),
            )

        case .signOut:
            return .concatenate(
                .send(.diaryTab(.diary(.stopRowWork))),
                .run { _ in
                    _ = await sessionClient.signOut()
                },
            )

        case let .diaryTab(.delegate(.sessionExpired(date))):
            return endSession(state: &state, selectedDate: date)

        case let .diaryTab(.delegate(.openSettings(destination))):
            SettingsTab.clearAPIKeyClipboards(&state.settingsTab)
            let stop = stopDepartingBarcode(&state)
            state.selectedTab = .account
            return .concatenate(stop, .send(.settingsTab(.open(destination))))

        case let .assistantTab(.delegate(.diaryMutated(delivery))),
             let .libraryTab(.delegate(.diaryMutated(delivery))):
            return .send(.diaryTab(.applyAuthoritativeMutation(delivery)))

        case .assistantTab(.delegate(.sessionExpired)),
             .libraryTab(.delegate(.sessionExpired)),
             .settingsTab(.delegate(.sessionExpired)):
            return endSession(state: &state, selectedDate: selectedDate)

        case let .settingsTab(.delegate(.goalSaved(targets, effectiveDate))):
            return .send(.diaryTab(.applySavedGoal(targets: targets, effectiveDate: effectiveDate)))

        case let .settingsTab(.delegate(.preferencesSaved(prefs))):
            return .send(.diaryTab(.applySavedPreferences(prefs)))

        case .diaryTab, .libraryTab, .settingsTab, .assistantTab, .delegate:
            return .none
        }
    }

    private func stopDepartingBarcode(_ state: inout State) -> Effect<Action> {
        switch state.selectedTab {
        case .diary: DiaryTab.stopBarcodeWork(&state.diaryTab).map { .diaryTab($0) }
        case .library, .account, .assistant: .none
        }
    }

    private func endSession(
        state: inout State,
        selectedDate: LocalDiaryDate,
    ) -> Effect<Action> {
        .concatenate(
            .send(.diaryTab(.diary(.stopRowWork))),
            .send(.delegate(.sessionExpired(
                selectedDate: selectedDate,
                generation: state.sessionGeneration,
                reason: .expired,
            ))),
        )
    }
}

public extension WindowRoot {
    struct Content: View {
        @Bindable private var store: StoreOf<WindowRoot>
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.displayScale) private var displayScale

        public init(store: StoreOf<WindowRoot>) {
            self.store = store
        }

        /// iOS 26 sets only the search tab apart from the others. iOS 27 draws
        /// that one inside the bar and has a role of its own for this. A regular
        /// width has a top bar, where the role would drop the title.
        private var assistantRole: TabRole? {
            if horizontalSizeClass == .regular {
                nil
            } else if #available(iOS 27, *) {
                .prominent
            } else {
                .search
            }
        }

        public var body: some View {
            GeometryReader { geometry in
                TabView(selection: Binding(
                    get: { store.selectedTab },
                    set: { store.send(.selectTab($0)) },
                )) {
                    Tab(WindowTab.diary.title, systemImage: "book.closed", value: .diary) {
                        DiaryTab.Content(store: store.scope(state: \.diaryTab, action: \.diaryTab))
                    }
                    .accessibilityIdentifier("app.tab.diary")

                    Tab(WindowTab.library.title, systemImage: "books.vertical", value: .library) {
                        LibraryTab.Content(store: store.scope(state: \.libraryTab, action: \.libraryTab))
                    }
                    .accessibilityIdentifier("app.tab.library")

                    Tab(WindowTab.account.title, systemImage: "gearshape", value: .account) {
                        SettingsTab.Content(
                            store: store.scope(state: \.settingsTab, action: \.settingsTab),
                            onSignOut: { store.send(.signOut) },
                            connectedServer: store.serverURL,
                        )
                    }
                    .accessibilityIdentifier("app.tab.settings")

                    Tab(value: .assistant, role: assistantRole) {
                        AssistantChat.Content(store: store.scope(state: \.assistantTab, action: \.assistantTab))
                    } label: {
                        Label {
                            Text(WindowTab.assistant.title)
                        } icon: {
                            RingoTabIcon.image(colorScheme: colorScheme, scale: displayScale)
                        }
                    }
                    .accessibilityIdentifier("app.tab.assistant")
                }
                .environment(\.paneLayout, .resolve(
                    width: geometry.size.width,
                    isRegular: horizontalSizeClass == .regular,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
                ))
            }
        }
    }
}
