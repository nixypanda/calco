import ComposableArchitecture
import Foundation
import SwiftUI

public enum WindowTab: String, Codable, Equatable, Hashable, Sendable {
    case diary
    case search
    case library
    case account

    public var title: String {
        switch self {
        case .diary: String(localized: "tab.diary")
        case .search: String(localized: "search.title")
        case .library: String(localized: "library.title")
        case .account: String(localized: "tab.settings")
        }
    }

    public var systemImage: String {
        switch self {
        case .diary: "book.closed"
        case .search: "magnifyingglass"
        case .library: "books.vertical"
        case .account: "gearshape"
        }
    }
}

@Reducer
public struct WindowRoot {
    @ObservableState
    public struct State: Equatable {
        public let sessionGeneration: UInt64
        public var sessionAccountID: String
        public var serverURL: URL?
        public var today: LocalDiaryDate
        public var selectedTab: WindowTab
        public var diaryTab: DiaryTab.State
        public var searchTab: SearchTab.State
        public var libraryTab: LibraryTab.State
        public var settingsTab: SettingsTab.State

        public var apiKeysClipboardReceipt: APIKeyClipboardReceipt? {
            settingsTab.apiKeysClipboardReceipt
        }

        public init(
            sessionGeneration: UInt64,
            today: LocalDiaryDate,
            sessionAccountID: String = "",
            serverURL: URL? = nil,
            selectedTab: WindowTab = .diary,
            settingsID: UUID = UUID(),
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
            searchTab = SearchTab.State(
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
                settingsID: settingsID,
            )
        }
    }

    public enum Action: Sendable {
        case diaryTab(DiaryTab.Action)
        case searchTab(SearchTab.Action)
        case libraryTab(LibraryTab.Action)
        case settingsTab(SettingsTab.Action)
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
        Scope(state: \.searchTab, action: \.searchTab) {
            SearchTab()
        }
        Scope(state: \.libraryTab, action: \.libraryTab) {
            LibraryTab()
        }
        Scope(state: \.settingsTab, action: \.settingsTab) {
            SettingsTab()
        }
        Reduce(core)
    }

    private func core(state: inout State, action: Action) -> Effect<Action> {
        let selectedDate = state.diaryTab.diary.diary.selectedDate
        let expire = Effect<Action>.send(.delegate(.sessionExpired(
            selectedDate: selectedDate,
            generation: state.sessionGeneration,
            reason: .expired,
        )))

        switch action {
        case let .selectTab(tab):
            guard tab != state.selectedTab else { return .none }
            let leavingAccount = state.selectedTab == .account && tab != .account
            state.selectedTab = tab
            var effects: [Effect<Action>] = []
            if leavingAccount {
                effects.append(.send(.settingsTab(.clearAPIKeyClipboard)))
            }
            if tab == .search {
                effects.append(.send(.searchTab(.search(.updateContext(date: selectedDate, mealSlot: nil)))))
            }
            return .concatenate(effects)

        case let .todayChanged(today):
            state.today = today
            return .concatenate(
                .send(.settingsTab(.todayChanged(today))),
                .send(.diaryTab(.todayChanged(today))),
                .send(.searchTab(.todayChanged(today))),
                .send(.libraryTab(.todayChanged(today))),
            )

        case .signOut:
            return .run { _ in
                _ = await sessionClient.signOut()
            }

        case let .diaryTab(.delegate(.sessionExpired(date))):
            return .send(.delegate(.sessionExpired(
                selectedDate: date,
                generation: state.sessionGeneration,
                reason: .expired,
            )))

        case .diaryTab(.delegate(.openSettings)):
            SettingsTab.clearAPIKeyClipboards(&state.settingsTab)
            state.settingsTab.path = StackState()
            state.selectedTab = .account
            return .none

        case let .searchTab(.delegate(.diaryMutated(delivery))),
             let .libraryTab(.delegate(.diaryMutated(delivery))):
            return .send(.diaryTab(.applyAuthoritativeMutation(delivery)))

        case .searchTab(.delegate(.sessionExpired)),
             .libraryTab(.delegate(.sessionExpired)),
             .settingsTab(.delegate(.sessionExpired)):
            return expire

        case let .settingsTab(.delegate(.goalSaved(targets, effectiveDate))):
            return .send(.diaryTab(.applySavedGoal(targets: targets, effectiveDate: effectiveDate)))

        case let .settingsTab(.delegate(.preferencesSaved(prefs))):
            return .send(.diaryTab(.applySavedPreferences(prefs)))

        case .diaryTab, .searchTab, .libraryTab, .settingsTab, .delegate:
            return .none
        }
    }
}

public extension WindowRoot {
    struct Content: View {
        @Bindable private var store: StoreOf<WindowRoot>

        public init(store: StoreOf<WindowRoot>) {
            self.store = store
        }

        public var body: some View {
            TabView(selection: Binding(
                get: { store.selectedTab },
                set: { store.send(.selectTab($0)) },
            )) {
                DiaryTab.Content(store: store.scope(state: \.diaryTab, action: \.diaryTab))
                    .tabItem {
                        Label(WindowTab.diary.title, systemImage: WindowTab.diary.systemImage)
                            .accessibilityIdentifier("app.tab.diary")
                    }
                    .tag(WindowTab.diary)

                SearchTab.Content(store: store.scope(state: \.searchTab, action: \.searchTab))
                    .tabItem {
                        Label(WindowTab.search.title, systemImage: WindowTab.search.systemImage)
                            .accessibilityIdentifier("app.tab.search")
                    }
                    .tag(WindowTab.search)

                LibraryTab.Content(store: store.scope(state: \.libraryTab, action: \.libraryTab))
                    .tabItem {
                        Label(WindowTab.library.title, systemImage: WindowTab.library.systemImage)
                            .accessibilityIdentifier("app.tab.library")
                    }
                    .tag(WindowTab.library)

                SettingsTab.Content(
                    store: store.scope(state: \.settingsTab, action: \.settingsTab),
                    onSignOut: { store.send(.signOut) },
                    connectedServer: store.serverURL,
                )
                .tabItem {
                    Label(WindowTab.account.title, systemImage: WindowTab.account.systemImage)
                        .accessibilityIdentifier("app.tab.settings")
                }
                .tag(WindowTab.account)
            }
        }
    }
}
