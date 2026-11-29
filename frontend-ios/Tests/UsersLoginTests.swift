@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class UsersLoginTests: XCTestCase {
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

    func testTaskPrefillsSavedServerUsernameAndPassword() async {
        let saved = LoginCredentials(
            server: "https://calco.example.com",
            username: "saved-user",
            password: "saved-password",
        )
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { saved },
                save: { _ in },
                defaultServer: { "https://default.example.com" },
            )
        }

        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = saved.server
            $0.username = saved.username
            $0.password = saved.password
        }
        await store.finish()
    }

    func testTaskPrefersExplicitServerOverrideOverSavedServer() async {
        let saved = LoginCredentials(
            server: "https://saved.example.com",
            username: "saved-user",
            password: "saved-password",
        )
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { saved },
                save: { _ in },
                defaultServer: { "https://default.example.com" },
                serverOverride: { "http://127.0.0.1:3002" },
            )
        }

        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = "http://127.0.0.1:3002"
            $0.username = saved.username
            $0.password = saved.password
        }
        await store.finish()
    }

    func testTaskUsesDefaultServerWhenNoLoginWasSaved() async {
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = LoginCredentialsClient(
                load: { nil },
                save: { _ in },
                defaultServer: { "http://localhost:3001" },
            )
        }

        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = "http://localhost:3001"
        }
        await store.finish()
    }

    func testSignInSavesNormalizedCredentialsOnlyAfterSuccess() async {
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
            $0.server = "http://localhost:3001"
            $0.username = "user"
            $0.phase = .submitting(requestID: self.requestID)
        }
        await store.receive(\.submitResponse) {
            $0.phase = .editing
            $0.password = ""
        }

        XCTAssertEqual(
            signInCalls.value.map(\.0),
            ["http://localhost:3001"],
        )
        XCTAssertEqual(
            saved.value,
            LoginCredentials(
                server: "http://localhost:3001",
                username: "user",
                password: "secret",
            ),
        )
        await store.finish()
    }

    func testInvalidServerFailsBeforeAnySignInAttempt() async {
        let signInCalls = LockIsolated(0)
        let client = makeSessionClient { _, _, _ in
            signInCalls.withValue { $0 += 1 }
            return .failed(.invalidCredentials)
        }
        let store = TestStore(
            initialState: UsersLogin.State(
                server: "ftp://calco.example.com",
                username: "user",
                password: "secret",
            ),
        ) {
            UsersLogin()
        } withDependencies: {
            $0.sessionClient = client
        }

        await store.send(.submit) {
            $0.phase = .failed(.validation(.serverInvalid))
        }

        XCTAssertEqual(signInCalls.value, 0)
        await store.finish()
    }

    func testEmptyServerFailsWithServerRequired() async {
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        }

        await store.send(.submit) {
            $0.phase = .failed(.validation(.serverRequired))
        }
        await store.finish()
    }
}
