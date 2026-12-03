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

struct WindowUndoAttempt: Equatable, Sendable {
    let id: UUID
    let context: LogUndoClient.RequestContext
    let logID: String
    let date: LocalDiaryDate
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
        public var toast: LogToast?
        var pendingUndo: WindowUndoAttempt?
        public var pendingRestoreDeletionID: UUID?
        var isEndingSession = false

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
        case logged(FoodLog, ownerID: UUID)
        case undoTapped
        case undoCompleted(id: UUID, generation: UInt64, result: Result<LogUndoClient.Success, LogUndoClient.Failure>)
        case dismissTapped
        case timerFired(id: UUID)
        case sceneDidEnterBackground
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(selectedDate: LocalDiaryDate, generation: UInt64, reason: SessionUnavailableReason)
    }

    @Dependency(\.sessionClient) private var sessionClient
    @Dependency(\.continuousClock) private var clock
    @Dependency(\.uuid) private var uuid
    @Dependency(\.logUndoClient) private var logUndoClient

    private enum CancelID: Hashable {
        case toastTimer
        case undoRequest
    }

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
            state.isEndingSession = true
            state.toast = nil
            state.pendingUndo = nil
            state.pendingRestoreDeletionID = nil
            return .concatenate(
                .send(.diaryTab(.diary(.stopRowWork))),
                .merge(
                    .cancel(id: CancelID.toastTimer),
                    .cancel(id: CancelID.undoRequest),
                    .run { _ in
                        _ = await sessionClient.signOut()
                    },
                ),
            )

        case let .diaryTab(.delegate(.logDeletePending(id, foodName, logID, date))):
            guard !state.isEndingSession else { return .none }
            return showToast(LogToast(
                id: uuid(), ownerID: id, logID: logID, date: date,
                generation: state.sessionGeneration, accountID: state.sessionAccountID,
                foodName: foodName, phase: .shown, kind: .deleted(id),
            ), state: &state)

        case let .diaryTab(.delegate(.logDeleteRestored(id, intent))):
            guard !state.isEndingSession, state.pendingRestoreDeletionID == id else { return .none }
            return showToast(LogToast(
                id: uuid(), ownerID: id, logID: intent.logID, date: intent.date,
                generation: state.sessionGeneration, accountID: state.sessionAccountID,
                foodName: intent.foodName, phase: .shown, kind: .restored,
            ), state: &state)

        case let .diaryTab(.delegate(.logMoved(log, toSlot))):
            guard !state.isEndingSession else { return .none }
            return showToast(LogToast(
                id: uuid(), ownerID: uuid(), logID: log.id, date: log.logDate,
                generation: state.sessionGeneration, accountID: state.sessionAccountID,
                foodName: log.itemName, phase: .shown, kind: .moved(toSlot),
            ), state: &state)

        case let .diaryTab(.delegate(.logCopied(log))):
            guard !state.isEndingSession, log.itemReference != nil else { return .none }
            return showToast(LogToast(
                id: uuid(), ownerID: uuid(), logID: log.id, date: log.logDate,
                generation: state.sessionGeneration, accountID: state.sessionAccountID,
                foodName: log.itemName, phase: .shown, kind: .copied,
            ), state: &state)

        case let .diaryTab(.delegate(.sessionExpired(date))):
            return endSession(state: &state, selectedDate: date)

        case let .diaryTab(.delegate(.foodLogged(log, presentation: .diaryAddFood))):
            let ownerID = state.diaryTab.pendingFoodLogFeedbackOwnerID ?? uuid()
            state.diaryTab.pendingFoodLogFeedbackOwnerID = nil
            return .send(.logged(log, ownerID: ownerID))

        case let .searchTab(.delegate(.foodLogged(log, presentation: .search))):
            let ownerID = state.searchTab.pendingFoodLogFeedbackOwnerID ?? uuid()
            state.searchTab.pendingFoodLogFeedbackOwnerID = nil
            return .send(.logged(log, ownerID: ownerID))

        case .diaryTab(.delegate(.openSettings)):
            SettingsTab.clearAPIKeyClipboards(&state.settingsTab)
            state.settingsTab.path = StackState()
            let stop = stopDepartingBarcode(&state)
            state.selectedTab = .account
            return stop

        case let .searchTab(.delegate(.diaryMutated(delivery))),
             let .libraryTab(.delegate(.diaryMutated(delivery))):
            return .send(.diaryTab(.applyAuthoritativeMutation(delivery)))

        case .searchTab(.delegate(.sessionExpired)),
             .libraryTab(.delegate(.sessionExpired)),
             .settingsTab(.delegate(.sessionExpired)):
            return endSession(state: &state, selectedDate: selectedDate)

        case let .logged(log, ownerID):
            guard !state.isEndingSession,
                  !log.id.isEmpty,
                  case .product = log.item
            else {
                return .none
            }
            let toast = LogToast(
                id: uuid(),
                ownerID: ownerID,
                logID: log.id,
                date: log.logDate,
                generation: state.sessionGeneration,
                accountID: state.sessionAccountID,
                foodName: log.itemName,
                phase: .shown,
            )
            return showToast(toast, state: &state)

        case .undoTapped:
            guard !state.isEndingSession,
                  let toast = state.toast,
                  toast.generation == state.sessionGeneration,
                  toast.accountID == state.sessionAccountID,
                  toast.actionTitle != nil
            else {
                return .none
            }
            if case let .deleted(id) = toast.kind {
                state.toast = nil
                state.pendingRestoreDeletionID = id
                return .concatenate(
                    .cancel(id: CancelID.toastTimer),
                    .send(.diaryTab(.diary(.deletions(.restore(id))))),
                )
            }
            guard toast.usesNetworkUndo, state.pendingUndo == nil else { return .none }
            let attemptID = uuid()
            let context = LogUndoClient.RequestContext(
                accountID: toast.accountID,
                generation: toast.generation,
                ownerID: toast.ownerID,
            )
            let attempt = WindowUndoAttempt(
                id: attemptID,
                context: context,
                logID: toast.logID,
                date: toast.date,
            )
            state.pendingUndo = attempt
            let undoing = LogToast(
                id: attemptID,
                ownerID: toast.ownerID,
                logID: toast.logID,
                date: toast.date,
                generation: toast.generation,
                accountID: toast.accountID,
                foodName: toast.foodName,
                phase: .undoing,
                kind: toast.kind,
            )
            let client = logUndoClient
            return .merge(
                showToast(undoing, state: &state),
                .run { send in
                    let result = await client.deleteLog(context, toast.logID, toast.date)
                    guard !Task.isCancelled else { return }
                    await send(.undoCompleted(
                        id: attemptID,
                        generation: context.generation,
                        result: result,
                    ))
                }
                .cancellable(id: CancelID.undoRequest, cancelInFlight: true),
            )

        case let .undoCompleted(id, generation, result):
            guard !state.isEndingSession,
                  generation == state.sessionGeneration,
                  let attempt = state.pendingUndo,
                  attempt.id == id,
                  attempt.context.generation == generation,
                  attempt.context.accountID == state.sessionAccountID
            else {
                return .none
            }
            state.pendingUndo = nil

            switch result {
            case .success:
                let deletion = DiaryMutationDelivery(
                    generation: attempt.context.generation,
                    editor: .deleted(id: attempt.logID, date: attempt.date, notice: nil),
                )
                let fanout = Effect<Action>.send(.diaryTab(.applyAuthoritativeMutation(deletion)))
                guard let toast = state.toast,
                      toast.id == id,
                      toast.phase == .undoing
                else {
                    return fanout
                }
                let removed = LogToast(
                    id: uuid(),
                    ownerID: toast.ownerID,
                    logID: toast.logID,
                    date: toast.date,
                    generation: toast.generation,
                    accountID: toast.accountID,
                    foodName: toast.foodName,
                    phase: .undone,
                    kind: toast.kind,
                )
                return .merge(fanout, showToast(removed, state: &state))

            case .failure(.sessionExpired):
                return endSession(state: &state, selectedDate: selectedDate)

            case .failure(.sessionChanged):
                if state.toast?.id == id {
                    state.toast = nil
                }
                return .none

            case .failure(.requestFailed):
                guard let toast = state.toast,
                      toast.id == id,
                      toast.phase == .undoing
                else {
                    return .none
                }
                let failed = LogToast(
                    id: uuid(),
                    ownerID: toast.ownerID,
                    logID: toast.logID,
                    date: toast.date,
                    generation: toast.generation,
                    accountID: toast.accountID,
                    foodName: toast.foodName,
                    phase: .undoFailed,
                    kind: toast.kind,
                )
                return showToast(failed, state: &state)
            }

        case .dismissTapped:
            state.pendingRestoreDeletionID = nil
            guard let toast = state.toast, toast.phase != .undoing else { return .none }
            state.toast = nil
            return .merge(.cancel(id: CancelID.toastTimer), commitDeletedToast(toast))

        case let .timerFired(id):
            guard let toast = state.toast, toast.id == id, toast.phase != .undoing else { return .none }
            state.pendingRestoreDeletionID = nil
            state.toast = nil
            return commitDeletedToast(toast)

        case .sceneDidEnterBackground:
            var effects: [Effect<Action>] = [.send(.diaryTab(.diary(.deletions(.commitUndoable))))]
            if let toast = state.toast, case .deleted = toast.kind {
                state.toast = nil
                state.pendingRestoreDeletionID = nil
                effects.append(.cancel(id: CancelID.toastTimer))
            }
            return .merge(effects)

        case let .settingsTab(.delegate(.goalSaved(targets, effectiveDate))):
            return .send(.diaryTab(.applySavedGoal(targets: targets, effectiveDate: effectiveDate)))

        case let .settingsTab(.delegate(.preferencesSaved(prefs))):
            return .send(.diaryTab(.applySavedPreferences(prefs)))

        case .diaryTab, .searchTab, .libraryTab, .settingsTab, .delegate:
            return .none
        }
    }

    private func commitDeletedToast(_ toast: LogToast) -> Effect<Action> {
        guard case let .deleted(id) = toast.kind else { return .none }
        return .send(.diaryTab(.diary(.deletions(.commit(id)))))
    }

    private func showToast(_ toast: LogToast, state: inout State) -> Effect<Action> {
        let old = state.toast
        state.pendingRestoreDeletionID = nil
        state.toast = toast
        var effects: [Effect<Action>] = [
            toast.phase == .undoing ? .cancel(id: CancelID.toastTimer) : dismissTimer(id: toast.id),
        ]
        if let old, old.id != toast.id {
            effects.append(commitDeletedToast(old))
        }
        return .merge(effects)
    }

    private func stopDepartingBarcode(_ state: inout State) -> Effect<Action> {
        switch state.selectedTab {
        case .diary: DiaryTab.stopBarcodeWork(&state.diaryTab).map { .diaryTab($0) }
        case .search: SearchTab.stopBarcodeWork(&state.searchTab).map { .searchTab($0) }
        case .library, .account: .none
        }
    }

    private func dismissTimer(id: UUID) -> Effect<Action> {
        .run { [clock] send in
            do {
                try await clock.sleep(for: .seconds(6))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await send(.timerFired(id: id))
        }
        .cancellable(id: CancelID.toastTimer, cancelInFlight: true)
    }

    private func endSession(
        state: inout State,
        selectedDate: LocalDiaryDate,
    ) -> Effect<Action> {
        state.isEndingSession = true
        state.toast = nil
        state.pendingUndo = nil
        state.pendingRestoreDeletionID = nil
        return .concatenate(
            .send(.diaryTab(.diary(.stopRowWork))),
            .merge(
                .cancel(id: CancelID.toastTimer),
                .cancel(id: CancelID.undoRequest),
                .send(.delegate(.sessionExpired(
                    selectedDate: selectedDate,
                    generation: state.sessionGeneration,
                    reason: .expired,
                ))),
            ),
        )
    }
}

public extension WindowRoot {
    struct Content: View {
        @Bindable private var store: StoreOf<WindowRoot>
        @SwiftUI.State private var toastCardHeight: CGFloat = 0
        @SwiftUI.State private var tabBottomY: CGFloat?
        @SwiftUI.State private var contentSafeBottomY: [WindowTab: CGFloat] = [:]

        private let tabViewCoordinateSpace = "windowRoot.tabView"

        public init(store: StoreOf<WindowRoot>) {
            self.store = store
        }

        public var body: some View {
            Toast(
                toastContent,
                bottomInset: toastBottomInset ?? 0,
                cardHeight: $toastCardHeight,
            ) {
                TabView(selection: Binding(
                    get: { store.selectedTab },
                    set: { store.send(.selectTab($0)) },
                )) {
                    reservesToastSpace(
                        DiaryTab.Content(store: store.scope(state: \.diaryTab, action: \.diaryTab)),
                        for: .diary,
                    )
                    .tabItem {
                        Label(WindowTab.diary.title, systemImage: WindowTab.diary.systemImage)
                            .accessibilityIdentifier("app.tab.diary")
                    }
                    .tag(WindowTab.diary)

                    reservesToastSpace(
                        SearchTab.Content(store: store.scope(state: \.searchTab, action: \.searchTab)),
                        for: .search,
                    )
                    .tabItem {
                        Label(WindowTab.search.title, systemImage: WindowTab.search.systemImage)
                            .accessibilityIdentifier("app.tab.search")
                    }
                    .tag(WindowTab.search)

                    reservesToastSpace(
                        LibraryTab.Content(store: store.scope(state: \.libraryTab, action: \.libraryTab)),
                        for: .library,
                    )
                    .tabItem {
                        Label(WindowTab.library.title, systemImage: WindowTab.library.systemImage)
                            .accessibilityIdentifier("app.tab.library")
                    }
                    .tag(WindowTab.library)

                    reservesToastSpace(
                        SettingsTab.Content(
                            store: store.scope(state: \.settingsTab, action: \.settingsTab),
                            onSignOut: { store.send(.signOut) },
                            connectedServer: store.serverURL,
                        ),
                        for: .account,
                    )
                    .tabItem {
                        Label(WindowTab.account.title, systemImage: WindowTab.account.systemImage)
                            .accessibilityIdentifier("app.tab.settings")
                    }
                    .tag(WindowTab.account)
                }
                .coordinateSpace(name: tabViewCoordinateSpace)
                .overlay {
                    GeometryReader { geometry in
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { _ in
                                geometry.frame(in: .named(tabViewCoordinateSpace)).maxY
                            } action: { value in
                                tabBottomY = value
                            }
                    }
                    .accessibilityHidden(true)
                }
            }
        }

        private var toastContent: ToastContent? {
            // Wait for this tab's geometry instead of briefly showing at Toast's generic fallback.
            guard let toast = store.toast, toastBottomInset != nil else { return nil }
            let action = toast.actionTitle.map { title in
                UiAction(
                    title,
                    identifier: "toast.undo",
                    prominence: .prominent,
                    isDisabled: toast.usesNetworkUndo && store.pendingUndo != nil,
                ) {
                    store.send(.undoTapped)
                }
            }
            let dismiss = toast.showsDismiss
                ? UiAction(
                    String(localized: "toast.dismiss"),
                    identifier: "toast.dismiss",
                ) {
                    store.send(.dismissTapped)
                }
                : nil
            return ToastContent(
                id: toast.id,
                message: toast.message,
                tone: noticeTone(toast.tone),
                action: action,
                dismiss: dismiss,
                feedback: toastFeedback(toast),
            )
        }

        private func toastFeedback(_ toast: LogToast) -> SensoryFeedback? {
            switch toast.kind {
            case .deleted: .impact(weight: .medium)
            case .restored, .moved: .success
            case .logged, .copied:
                switch toast.phase {
                case .shown, .undone: .success
                case .undoFailed: .error
                case .undoing: nil
                }
            }
        }

        private var toastBottomInset: CGFloat? {
            guard let tabBottomY,
                  let safeBottomY = contentSafeBottomY[store.selectedTab]
            else {
                return nil
            }
            return max(0, tabBottomY - safeBottomY) + 8
        }

        private func noticeTone(_ tone: LogToast.Tone) -> Notice.Tone {
            switch tone {
            case .success: .success
            case .info: .info
            case .error: .error
            }
        }

        private func reservesToastSpace(
            _ content: some View,
            for tab: WindowTab,
        ) -> some View {
            content
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    GeometryReader { geometry in
                        Color.clear
                            .accessibilityHidden(true)
                            .onGeometryChange(for: CGFloat.self) { _ in
                                geometry.frame(in: .named(tabViewCoordinateSpace)).maxY
                            } action: { value in
                                guard store.selectedTab == tab else { return }
                                contentSafeBottomY[tab] = value
                            }
                    }
                    .frame(
                        height: store.selectedTab == tab && store.toast != nil
                            ? toastCardHeight + 8
                            : 1,
                    )
                    .accessibilityHidden(true)
                }
        }
    }
}
