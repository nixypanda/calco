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
                loadServer: { "https://remembered.example.com" },
                saveServer: { _ in XCTFail("Loading an override must not overwrite the preference") },
            )
        }

        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = "http://127.0.0.1:3002"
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
        XCTAssertEqual(store.state.server, "  http://localhost:3001/ ")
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

    func testEditedServerSurvivesRelaunchWithoutLogin() async {
        let remembered = LockIsolated<String?>(nil)
        let saved = LoginCredentials(
            server: "https://old.example.com",
            username: "saved-user",
            password: "saved-password",
        )
        let credentials = LoginCredentialsClient(
            load: { saved },
            save: { _ in XCTFail("Editing must not save credentials") },
            defaultServer: { "https://default.example.com" },
            loadServer: { remembered.value },
            saveServer: { remembered.setValue($0) },
        )
        let store = TestStore(initialState: UsersLogin.State()) {
            UsersLogin()
        } withDependencies: {
            $0.loginCredentials = credentials
        }
        await store.send(.task) {
            $0.hasLoadedSavedCredentials = true
            $0.server = saved.server
            $0.username = saved.username
            $0.password = saved.password
        }
        let entered = "  new.example.com/path/ "
        await store.send(.serverChanged(entered)) {
            $0.server = entered
            $0.username = ""
            $0.password = ""
        }
        XCTAssertEqual(remembered.value, entered)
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

    func testFailedSignInPreservesExactServerOnRelaunch() async {
        let remembered = LockIsolated<String?>(nil)
        let credentials = LoginCredentialsClient(
            load: { nil },
            save: { _ in XCTFail("Failed login must not save credentials") },
            defaultServer: { "" },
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
        let entered = "  https://new.example.com/path/ "
        await store.send(.serverChanged(entered)) { $0.server = entered }
        await store.send(.usernameChanged("user")) { $0.username = "user" }
        await store.send(.passwordChanged("wrong")) { $0.password = "wrong" }
        await store.send(.submit) { $0.phase = .submitting(requestID: self.requestID) }
        await store.receive(\.submitResponse) {
            $0.phase = .failed(.authentication(.invalidCredentials))
        }
        XCTAssertEqual(store.state.server, entered)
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

    func testRememberedEmptyAndUnfinishedServersDoNotFallBack() async {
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
    }

    func testEquivalentRememberedServerCanPrefillCredentialsWithoutChangingText() async {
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
}
