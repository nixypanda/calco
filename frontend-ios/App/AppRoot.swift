import ComposableArchitecture
import Foundation
import SwiftUI

/// Small root reducer for authentication/session projection.
///
/// `AppRoot` is the single root reducer: it owns the auth projection, the
/// session bootstrap, foreground/day-change authority, and embeds `UsersLogin`
/// while a
/// login lifecycle is active, and embeds `WindowRoot` while signed in.
@Reducer
struct AppRoot {
    struct SignedInState: Equatable {
        var user: AuthUser
        var window: WindowRoot.State
    }

    enum Phase: Equatable {
        case restoring
        case signedOut(SessionUnavailableReason?, UsersLogin.State)
        case signingIn(UsersLogin.State)
        case unsupportedAccount(AuthUser)
        case signedIn(SignedInState)
        case restoreFailed(SessionCoordinator.Failure)
    }

    @ObservableState
    struct State: Equatable {
        var phase: Phase
        var sessionGeneration: UInt64

        init(
            phase: Phase = .restoring,
            sessionGeneration: UInt64 = 0,
        ) {
            self.phase = phase
            self.sessionGeneration = sessionGeneration
        }

        static let initial = State()

        /// Derived storage for TCA composition. Login state lives only inside
        /// `.signedOut` and `.signingIn`; it is never an independent property.
        var login: UsersLogin.State? {
            get {
                switch phase {
                case let .signedOut(_, loginState), let .signingIn(loginState):
                    loginState
                default:
                    nil
                }
            }
            set {
                guard let newValue else { return }
                switch phase {
                case let .signedOut(reason, _):
                    phase = .signedOut(reason, newValue)
                case .signingIn:
                    phase = .signingIn(newValue)
                default:
                    // Login writeback only updates an already-active login
                    // lifecycle; it cannot fabricate a signed-in/out transition.
                    return
                }
            }
        }

        /// Derived storage for TCA composition. Window state lives only inside
        /// `.signedIn`; it is never an independent property.
        var window: WindowRoot.State? {
            get {
                guard case let .signedIn(signedIn) = phase else { return nil }
                return signedIn.window
            }
            set {
                guard let newValue,
                      case let .signedIn(signedIn) = phase
                else {
                    return
                }
                phase = .signedIn(SignedInState(user: signedIn.user, window: newValue))
            }
        }
    }

    enum Action: Sendable {
        case task
        case sessionSnapshot(SessionSnapshot)
        case login(UsersLogin.Action)
        case window(WindowRoot.Action)
        /// Root foreground/day-change authority. The scene-phase observation
        /// lives once at the app root; children receive derived date changes.
        case foreground
        /// Calendar-day rollover observed once at the root, independent of
        /// scene-phase activity. `dayChanged` is idempotent, so an active
        /// transition and a calendar notification cannot produce a double read.
        case calendarDayChanged
        case dayChanged(LocalDiaryDate)
        case dismissUnsupportedAccount
        case retryRestore
        case returnToLogin
    }

    @Dependency(\.sessionClient) private var sessionClient
    @Dependency(\.date) private var date
    @Dependency(\.uuid) private var uuid
    @Dependency(\.apiKeyClient) private var apiKeyClient

    init() {}

    var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .task:
                // `start` is guarded by the shared session authority, so a
                // second window cannot reset an active session. Subscribe first
                // so the guarded startup transition is not missed.
                return .run { send in
                    let stream = await sessionClient.events()
                    _ = await sessionClient.start()
                    for await snapshot in stream {
                        await send(.sessionSnapshot(snapshot))
                    }
                }
                .cancellable(id: CancelID.sessionSubscription, cancelInFlight: true)

            case let .sessionSnapshot(snapshot):
                guard snapshot.generation >= state.sessionGeneration else {
                    return .none
                }

                // A signed-in window disappearing (logout/account switch) must
                // clear an owned clipboard secret. Capture the receipt BEFORE
                // the window state is replaced; the effect is parent-owned and
                // survives child/window removal.
                let ownedReceipt = state.window?.accountSettings?.clipboardReceipt
                let client = apiKeyClient
                let teardownClipboard: Effect<Action> = {
                    guard let ownedReceipt else { return .none }
                    return .run { _ in
                        await MainActor.run { client.clearSecret(ownedReceipt) }
                    }
                }()

                state.sessionGeneration = snapshot.generation

                switch snapshot.phase {
                case .idle, .restoring:
                    state.phase = .restoring

                case .signingIn:
                    if case let .signedOut(_, loginState) = state.phase {
                        state.phase = .signingIn(loginState)
                    } else if case let .signingIn(loginState) = state.phase {
                        state.phase = .signingIn(loginState)
                    } else {
                        state.phase = .restoring
                    }

                case let .signedOut(reason):
                    if case let .signedOut(_, loginState) = state.phase {
                        state.phase = .signedOut(reason, loginState)
                    } else if case let .signingIn(loginState) = state.phase {
                        state.phase = .signedOut(reason, loginState)
                    } else {
                        state.phase = .signedOut(reason, UsersLogin.State())
                    }

                case let .signedIn(user):
                    if user.role == .user {
                        if case let .signedIn(signedIn) = state.phase,
                           signedIn.user == user,
                           signedIn.window.sessionGeneration == snapshot.generation
                        {
                            var updated = signedIn
                            if let serverURL = snapshot.serverURL {
                                updated.window.serverURL = serverURL
                            }
                            state.phase = .signedIn(updated)
                        } else {
                            state.phase = .signedIn(SignedInState(
                                user: user,
                                window: WindowRoot.State(
                                    sessionGeneration: snapshot.generation,
                                    today: today(),
                                    sessionAccountID: user.id,
                                    serverURL: snapshot.serverURL,
                                ),
                            ))
                        }
                    } else {
                        state.phase = .unsupportedAccount(user)
                    }

                case let .unsupportedAccount(user):
                    state.phase = .unsupportedAccount(user)

                case let .restoreFailed(failure):
                    state.phase = .restoreFailed(failure)
                }

                return teardownClipboard

            case .login:
                return .none

            case let .window(.delegate(.sessionExpired(_, generation, _))):
                guard generation == state.sessionGeneration else { return .none }
                return .run { _ in
                    _ = await sessionClient.handleUnauthorized(
                        generation,
                        .expired,
                    )
                }

            case let .window(.delegate(.selectedFood(id, date, mealSlot, generation, origin))):
                guard let signedIn = signedInWindow(for: generation, in: state) else { return .none }
                let context = WindowCaptureContext(
                    date: date,
                    slot: mealSlot,
                    accountID: signedIn.user.id,
                    generation: generation,
                    origin: Self.windowOrigin(origin),
                    presentationID: uuid(),
                )
                return .send(.window(.pushDestination(.foodDetail(id: id, context: context))))

            case let .window(.delegate(.selectedMeal(id, date, mealSlot, quantity, generation, origin))):
                guard let signedIn = signedInWindow(for: generation, in: state) else { return .none }
                let context = WindowCaptureContext(
                    date: date,
                    slot: mealSlot,
                    accountID: signedIn.user.id,
                    generation: generation,
                    origin: Self.windowOrigin(origin),
                    presentationID: uuid(),
                    initialMealID: id,
                    initialPortion: quantity,
                )
                // A selected meal is a temporary logging task, so it opens as
                // the native Meals sheet with the detail already pushed on the
                // sheet's own NavigationStack. Pushing a `.mealDetail` into the
                // parent stack would nest MealFlow.Content's stack inside the
                // tab's NavigationStack and break the sheet contract.
                return .send(.window(.present(.meals(context: context))))

            case let .window(.delegate(.openMeals(date, mealSlot, generation))):
                guard let signedIn = signedInWindow(for: generation, in: state) else { return .none }
                let context = WindowCaptureContext(
                    date: date,
                    slot: mealSlot,
                    accountID: signedIn.user.id,
                    generation: generation,
                    origin: .diary,
                    presentationID: uuid(),
                )
                return .send(.window(.present(.meals(context: context))))

            case let .window(.delegate(.openLogEditor(id, date, generation))):
                // Root authority: captured generation must match both root and
                // signed-in window before any editor destination is pushed.
                guard let signedIn = signedInWindow(for: generation, in: state) else { return .none }
                let context = WindowCaptureContext(
                    date: date,
                    slot: nil,
                    accountID: signedIn.user.id,
                    generation: generation,
                    origin: .diary,
                    presentationID: uuid(),
                )
                return .send(.window(.pushDestination(.logEditor(id: id, context: context))))

            case let .window(.delegate(.addFood(slot, date, generation))):
                guard let signedIn = signedInWindow(for: generation, in: state) else { return .none }
                let context = WindowCaptureContext(
                    date: date,
                    slot: slot,
                    accountID: signedIn.user.id,
                    generation: generation,
                    origin: .diary,
                    presentationID: uuid(),
                )
                return .send(.window(.pushDestination(.search(context: context))))

            case .foreground:
                // One root trigger only. Window's `todayChanged` drives the
                // single Diary foreground/rollover path; no second refresh here.
                guard case .signedIn = state.phase else { return .none }
                return .send(.dayChanged(today()))

            case .calendarDayChanged:
                guard case .signedIn = state.phase else { return .none }
                return .send(.dayChanged(today()))

            case let .dayChanged(date):
                guard case .signedIn = state.phase,
                      let window = state.window,
                      window.today != date else { return .none }
                return .send(.window(.todayChanged(date)))

            case .window:
                return .none

            case .dismissUnsupportedAccount:
                return .run { _ in
                    await sessionClient.dismissUnsupportedAccount()
                }

            case .retryRestore:
                state.phase = .restoring
                return .run { _ in
                    _ = await sessionClient.restore()
                }

            case .returnToLogin:
                return .run { _ in
                    await sessionClient.returnToLogin()
                }
            }
        }
        .ifLet(\.login, action: \.login) {
            UsersLogin()
        }
        .ifLet(\.window, action: \.window) {
            WindowRoot()
        }
    }

    private enum CancelID: Hashable {
        case sessionSubscription
    }

    /// Root authority: a captured generation must match both the root and the
    /// signed-in window before any typed destination/presentation is created.
    private func signedInWindow(for generation: UInt64, in state: State) -> SignedInState? {
        guard generation == state.sessionGeneration,
              case let .signedIn(signedIn) = state.phase,
              signedIn.window.sessionGeneration == generation else { return nil }
        return signedIn
    }

    private static func windowOrigin(
        _ origin: FoodSearch.NavigationOrigin,
    ) -> WindowNavOrigin {
        switch origin {
        case .diaryPush: .diary
        case .searchTab: .search
        }
    }

    private func today() -> LocalDiaryDate {
        let now = date()
        let components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        return LocalDiaryDate(
            year: components.year ?? 1970,
            month: components.month ?? 1,
            day: components.day ?? 1,
        )
    }
}

extension AppRoot {
    /// Production app root. One `NativeWindowRuntime` owns one `Store<AppRoot>`
    /// for the window lifetime; all foreground/day-change authority lives here and
    /// the signed-in branch is the Store-driven `SignedInContent`.
    struct Content: View {
        let sessionAuthority: CalCoSessionAuthority

        @StateObject private var runtime: NativeWindowRuntime
        @Environment(\.scenePhase) private var scenePhase

        init(sessionAuthority: CalCoSessionAuthority) {
            self.sessionAuthority = sessionAuthority
            _runtime = StateObject(
                wrappedValue: NativeWindowRuntime(sessionAuthority: sessionAuthority),
            )
        }

        var body: some View {
            let store = runtime.store

            Group {
                switch store.phase {
                case .restoring:
                    SessionStatus(status: .restoring)

                case .signedOut, .signingIn:
                    if let loginStore = store.scope(state: \.login, action: \.login) {
                        UsersLogin.Content(store: loginStore)
                    } else {
                        SessionStatus(status: .restoring)
                    }

                case .unsupportedAccount:
                    AdminUnsupported {
                        store.send(.dismissUnsupportedAccount)
                    }

                case let .restoreFailed(failure):
                    AuthRestoreFailure(
                        failure: failure,
                        onRetry: { store.send(.retryRestore) },
                        onReturnToLogin: { store.send(.returnToLogin) },
                    )

                case .signedIn:
                    SignedInContent(store: store)
                }
            }
            .task {
                await store.send(.task).finish()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                store.send(.foreground)
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                store.send(.calendarDayChanged)
            }
        }
    }

    /// Store-driven signed-in window. Every screen is scoped from the single
    /// persistent `AppRoot`/`WindowRoot` store owned by `NativeWindowRuntime`.
    /// There is no coordinator, no view-model factory and no per-feature Store.
    struct SignedInContent: View {
        private let store: StoreOf<AppRoot>

        init(store: StoreOf<AppRoot>) {
            self.store = store
        }

        var body: some View {
            if let windowStore = store.scope(state: \.window, action: \.window) {
                WindowRoot.Content(store: windowStore)
            } else {
                SessionStatus(status: .restoring)
            }
        }
    }
}
