@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class UsersLoginTests {
    private let requestID = UUID()
    private let user = AuthUser(
        id: "user-1",
        username: "user",
        role: .user,
        displayName: "User",
    )

    private func makeSessionClient(
        signIn: @escaping @Sendable (String, String, String) async -> SessionCoordinator.SignInResult,
    ) -> SessionClient {
        SessionClient(
            restore: { .signedOut(.signedOut) },
            signIn: signIn,
            signOut: { .completed },
            handleUnauthorized: { _, _ in false },
            dismissUnsupportedAccount: {},
            snapshot: { SessionSnapshot(phase: .idle, generation: 0) },
            events: { AsyncStream { $0.finish() } },
        )
    }

    @Test func taskPrefillsSavedCredentialsOverrideOrDefaultServer() async {
        let saved = LoginCredentials(
            server: "https://calco.example.com",
            username: "saved-user",
            password: "saved-password",
        )
        let prefillStore = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { saved },
                save: { _ in },
                defaultServer: { "https://default.example.com" },
            )
        }
        await prefillStore.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = saved.server
            $0.username = saved.username
            $0.password = saved.password
        }
        await prefillStore.finish()

        let overrideStore = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { saved },
                save: { _ in },
                defaultServer: { "https://default.example.com" },
                serverOverride: { "http://127.0.0.1:3002" },
                loadServer: { "https://remembered.example.com" },
                saveServer: { _ in Issue.record("Loading an override must not overwrite the preference") },
            )
        }
        await overrideStore.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = "http://127.0.0.1:3002"
        }
        await overrideStore.finish()

        let defaultStore = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { nil },
                save: { _ in },
                defaultServer: { "http://localhost:3001" },
            )
        }
        await defaultStore.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = "http://localhost:3001"
        }
        await defaultStore.finish()
    }

    @Test func signInSavesNormalizedCredentialsOnlyAfterSuccess() async {
        let saved = LockIsolated<LoginCredentials?>(nil)
        let signInCalls = LockIsolated<[(String, String, String)]>([])
        let user = user
        let client = makeSessionClient { server, username, password in
            signInCalls.withValue {
                $0.append((server, username, password))
            }
            return .signedIn(user)
        }
        let store = TestStore(
            initialState: UsersLogin.State(
                server: "  http://localhost:3001/ ",
                username: " user ",
                password: "secret",
            ),
        ) {
            UsersLogin()
        } withDependencies: {
            $0.sessionClient = client
            $0.loginCredentials = LoginCredentialsClient(
                load: { nil },
                save: { saved.setValue($0) },
                defaultServer: { "" },
            )
            $0.uuid = .constant(self.requestID)
        }

        await store.send(.submit) {
            $0.username = "user"
            $0.phase = .submitting(requestID: self.requestID)
        }
        await store.receive(\.submitResponse) {
            $0.phase = .editing
            $0.password = ""
        }

        #expect(signInCalls.value.map(\.0) == ["http://localhost:3001"])
        #expect(
            saved.value ==
                LoginCredentials(
                    server: "http://localhost:3001",
                    username: "user",
                    password: "secret",
                ),
        )
        #expect(store.state.server == "  http://localhost:3001/ ")
        await store.finish()
    }

    @Test func invalidServerFailsBeforeAnySignInAttempt() async {
        let signInCalls = LockIsolated(0)
        let client = makeSessionClient { _, _, _ in
            signInCalls.withValue { $0 += 1 }
            return .failed(.invalidCredentials)
        }
        let cases: [(String, UsersLogin.Phase)] = [
            ("ftp://calco.example.com", .failed(.validation(.serverInvalid))),
            ("", .failed(.validation(.serverRequired))),
        ]
        for (server, phase) in cases {
            let store = TestStore(
                initialState: UsersLogin.State(
                    server: server,
                    username: "user",
                    password: "secret",
                ),
            ) {
                UsersLogin()
            } withDependencies: {
                $0.sessionClient = client
            }

            await store.send(.submit) {
                $0.phase = phase
            }
            await store.finish()
        }
        #expect(signInCalls.value == 0)
    }

    @Test func editedAndFailedServersSurviveRelaunchWithoutCredentials() async {
        let remembered = LockIsolated<String?>(nil)
        let saved = LoginCredentials(
            server: "https://old.example.com",
            username: "saved-user",
            password: "saved-password",
        )
        let credentials = LoginCredentialsClient(
            load: { saved },
            save: { _ in Issue.record("Editing or failing must not save credentials") },
            defaultServer: { "https://default.example.com" },
            loadServer: { remembered.value },
            saveServer: { remembered.setValue($0) },
        )
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = credentials
            $0.sessionClient = self.makeSessionClient { _, _, _ in
                .failed(.invalidCredentials)
            }
            $0.uuid = .constant(self.requestID)
        }

        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = saved.server
            $0.username = saved.username
            $0.password = saved.password
        }
        let entered = "  https://new.example.com/path/ "
        await store.send(.serverChanged(entered)) {
            $0.server = entered
            $0.username = ""
            $0.password = ""
        }
        #expect(remembered.value == entered)
        await store.send(.usernameChanged("user")) { $0.username = "user" }
        await store.send(.passwordChanged("wrong")) { $0.password = "wrong" }
        await store.send(.submit) { $0.phase = .submitting(requestID: self.requestID) }
        await store.receive(\.submitResponse) {
            $0.phase = .failed(.authentication(.invalidCredentials))
        }
        await store.finish()

        let relaunched = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = credentials
        }
        await relaunched.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = entered
        }
        await relaunched.finish()
    }

    @Test func rememberedServerEdgesDoNotFallBackAndEquivalentServerStillPrefillsCredentials() async {
        for entered in ["", "https://"] {
            let store = TestStore(initialState: UsersLogin.State()) {
                UsersLogin()
            } withDependencies: {
                $0.loginCredentials = LoginCredentialsClient(
                    load: { LoginCredentials(server: "https://old.example.com", username: "u", password: "p") },
                    save: { _ in },
                    defaultServer: { "https://default.example.com" },
                    loadServer: { entered },
                )
            }
            await store.send(.task) {
                $0.hasLoadedSavedCredentials = true
                $0.server = entered
            }
            await store.finish()
        }

        let entered = "  old.example.com/ "
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { LoginCredentials(server: "https://old.example.com", username: "u", password: "p") },
                save: { _ in },
                defaultServer: { "" },
                loadServer: { entered },
            )
        }
        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = entered
            $0.username = "u"
            $0.password = "p"
        }
        await store.finish()
    }

    @Test func presentationKeepsIdleUnlessTheSessionExpired() {
        let plain = UsersLogin.State()
        #expect(plain.sessionUnavailableReason == nil)
        #expect(plain.presentation.ringoPose == .idle)
        #expect(plain.presentation.notice == nil)

        for reason in [SessionUnavailableReason.signedOut, .notFound] {
            let state = UsersLogin.State(sessionUnavailableReason: reason)
            #expect(state.sessionUnavailableReason == reason)
            #expect(state.presentation.ringoPose == .idle)
            #expect(state.presentation.notice == nil)
        }
    }

    @Test func presentationShowsExpiredNoticeUnlessAnErrorWins() {
        #expect(UsersLoginPresentation.ringoSize == 96)

        let expired = UsersLogin.State(sessionUnavailableReason: .expired)
        #expect(expired.presentation.ringoPose == .signedOut)
        #expect(expired.presentation.notice == .expiredSession)

        let failedAfterExpiry = UsersLogin.State(
            phase: .failed(.authentication(.invalidCredentials)),
            sessionUnavailableReason: .expired,
        )
        #expect(failedAfterExpiry.presentation.ringoPose == .signedOut)
        #expect(
            failedAfterExpiry.presentation.notice == nil,
            "The sign-in error Notice wins over the expired-session Notice",
        )

        let failedWithoutReason = UsersLogin.State(
            phase: .failed(.authentication(.invalidCredentials)),
        )
        #expect(failedWithoutReason.presentation.ringoPose == .idle)
        #expect(failedWithoutReason.presentation.notice == nil)
    }

    @Test func editingFieldsDoesNotFabricateOrClearSessionReason() async {
        let store = TestStore(initialState: UsersLogin.State(sessionUnavailableReason: .expired)) {
            UsersLogin()
        }

        await store.send(.serverChanged("https://example.com")) {
            $0.server = "https://example.com"
        }
        #expect(store.state.sessionUnavailableReason == .expired)
        await store.send(.usernameChanged("user")) { $0.username = "user" }
        await store.send(.passwordChanged("secret")) { $0.password = "secret" }
        #expect(store.state.sessionUnavailableReason == .expired)
        await store.finish()
    }

    @Test func signInFailureMappingIsUnchanged() async {
        let cases: [(SessionCoordinator.Failure, AuthError)] = [
            (.invalidCredentials, .invalidCredentials),
            (.networkUnavailable, .networkUnavailable),
            (.timedOut, .networkUnavailable),
            (.server(message: "Boom"), .server("Boom")),
            (.invalidServer, .server(String(localized: "auth.login.serverInvalid"))),
            (.cancelled, .unknown),
            (.unknown, .unknown),
        ]
        for (failure, expected) in cases {
            let store = TestStore(
                initialState: UsersLogin.State(
                    server: "http://localhost:3001",
                    username: "user",
                    password: "secret",
                ),
            ) {
                UsersLogin()
            } withDependencies: {
                $0.sessionClient = self.makeSessionClient { _, _, _ in .failed(failure) }
                $0.uuid = .constant(self.requestID)
            }

            await store.send(.submit) {
                $0.phase = .submitting(requestID: self.requestID)
            }
            await store.receive(\.submitResponse) {
                $0.phase = .failed(.authentication(expected))
            }
            await store.finish()
        }
    }
}
