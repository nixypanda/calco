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
        public var searchTab: SearchTab.State
        public var libraryTab: LibraryTab.State
        public var settingsTab: SettingsTab.State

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

        case let .searchTab(.delegate(.diaryMutated(delivery))),
             let .libraryTab(.delegate(.diaryMutated(delivery))):
            return .send(.diaryTab(.applyAuthoritativeMutation(delivery)))

        case .searchTab(.delegate(.sessionExpired)),
             .libraryTab(.delegate(.sessionExpired)),
             .settingsTab(.delegate(.sessionExpired)):
            return endSession(state: &state, selectedDate: selectedDate)

        case let .settingsTab(.delegate(.goalSaved(targets, effectiveDate))):
            return .send(.diaryTab(.applySavedGoal(targets: targets, effectiveDate: effectiveDate)))

        case let .settingsTab(.delegate(.preferencesSaved(prefs))):
            return .send(.diaryTab(.applySavedPreferences(prefs)))

        case .diaryTab, .searchTab, .libraryTab, .settingsTab, .delegate:
            return .none
        }
    }

    private func stopDepartingBarcode(_ state: inout State) -> Effect<Action> {
        switch state.selectedTab {
        case .diary: DiaryTab.stopBarcodeWork(&state.diaryTab).map { .diaryTab($0) }
        case .search: SearchTab.stopBarcodeWork(&state.searchTab).map { .searchTab($0) }
        case .library, .account: .none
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

        public init(store: StoreOf<WindowRoot>) {
            self.store = store
        }

        public var body: some View {
            GeometryReader { geometry in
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
                .environment(\.paneLayout, .resolve(
                    width: geometry.size.width,
                    isRegular: horizontalSizeClass == .regular,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
                ))
            }
        }
    }
}
