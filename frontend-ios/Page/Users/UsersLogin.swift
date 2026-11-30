import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
struct UsersLogin {
    enum Phase: Equatable, Sendable {
        case editing
        case submitting(requestID: UUID)
        case failed(LoginFailure)
    }

    @ObservableState
    struct State: Equatable {
        var server: String = ""
        var username: String = ""
        var password: String = ""
        var phase: Phase = .editing
        var hasLoadedSavedCredentials = false

        init(
            server: String = "",
            username: String = "",
            password: String = "",
            phase: Phase = .editing,
        ) {
            self.server = server
            self.username = username
            self.password = password
            self.phase = phase
        }

        var isSubmitting: Bool {
            if case .submitting = phase {
                true
            } else {
                false
            }
        }
    }

    enum Action: Equatable, Sendable {
        case task
        case serverChanged(String)
        case usernameChanged(String)
        case passwordChanged(String)
        case submit
        case submitResponse(UUID, SessionCoordinator.SignInResult)
    }

    private enum CancelID {
        case submit
    }

    @Dependency(\.sessionClient) private var sessionClient
    @Dependency(\.loginCredentials) private var loginCredentials
    @Dependency(\.uuid) private var uuid

    init() {}

    var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .task:
                guard !state.hasLoadedSavedCredentials else { return .none }
                state.hasLoadedSavedCredentials = true

                let saved = loginCredentials.load()
                if let override = loginCredentials.serverOverride() {
                    state.server = override
                } else if let remembered = loginCredentials.loadServer() {
                    state.server = remembered
                } else if let saved, !saved.server.isEmpty {
                    state.server = saved.server
                } else if state.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state.server = loginCredentials.defaultServer()
                }

                if let saved, sameServer(state.server, saved.server) {
                    if state.username.isEmpty {
                        state.username = saved.username
                    }
                    if state.password.isEmpty {
                        state.password = saved.password
                    }
                }

                return .none

            case let .serverChanged(server):
                if !sameServer(state.server, server) {
                    state.password = ""
                    if let saved = loginCredentials.load(), state.username == saved.username {
                        state.username = ""
                    }
                }
                state.server = server
                loginCredentials.saveServer(server)
                state.phase = .editing
                return .cancel(id: CancelID.submit)

            case let .usernameChanged(username):
                state.username = username
                state.phase = .editing
                return .cancel(id: CancelID.submit)

            case let .passwordChanged(password):
                state.password = password
                state.phase = .editing
                return .cancel(id: CancelID.submit)

            case .submit:
                guard !state.isSubmitting else { return .none }

                let trimmedServer = state.server
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedServer.isEmpty else {
                    state.phase = .failed(.validation(.serverRequired))
                    return .none
                }
                guard let serverURL = CalCoRuntimeConfiguration.normalizedServerURL(
                    from: trimmedServer,
                ) else {
                    state.phase = .failed(.validation(.serverInvalid))
                    return .none
                }
                let trimmedUsername = state.username
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedUsername.isEmpty else {
                    state.phase = .failed(.validation(.usernameRequired))
                    return .none
                }
                guard !state.password.isEmpty else {
                    state.phase = .failed(.validation(.passwordRequired))
                    return .none
                }

                state.username = trimmedUsername
                let requestID = uuid()
                state.phase = .submitting(requestID: requestID)

                let password = state.password
                return .run { send in
                    let result = await sessionClient.signIn(
                        serverURL.absoluteString,
                        trimmedUsername,
                        password,
                    )
                    await send(.submitResponse(requestID, result))
                }
                .cancellable(id: CancelID.submit, cancelInFlight: true)

            case let .submitResponse(requestID, result):
                guard case let .submitting(currentRequestID) = state.phase,
                      currentRequestID == requestID
                else {
                    return .none
                }

                switch result {
                case .signedIn:
                    guard let serverURL = CalCoRuntimeConfiguration.normalizedServerURL(
                        from: state.server,
                    ) else { return .none }
                    loginCredentials.save(LoginCredentials(
                        server: serverURL.absoluteString,
                        username: state.username,
                        password: state.password,
                    ))
                    state.phase = .editing
                    state.password = ""
                    return .none

                case .rejectedUnsupportedRole:
                    state.phase = .editing
                    state.password = ""
                    return .none

                case let .failed(failure):
                    state.phase = .failed(.authentication(map(failure)))
                    return .none
                }
            }
        }
    }

    private func sameServer(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = CalCoRuntimeConfiguration.normalizedServerURL(from: lhs),
              let right = CalCoRuntimeConfiguration.normalizedServerURL(from: rhs)
        else { return false }
        return left == right
    }

    private func map(_ failure: SessionCoordinator.Failure) -> AuthError {
        switch failure {
        case .invalidCredentials: .invalidCredentials
        case .invalidServer: .server(String(localized: "auth.login.serverInvalid"))
        case .networkUnavailable, .timedOut: .networkUnavailable
        case let .server(message): .server(message)
        case .cancelled, .unknown: .unknown
        }
    }
}

extension UsersLogin {
    struct Content: View {
        @Bindable var store: StoreOf<UsersLogin>
        private var failureMessage: String? {
            guard case let .failed(failure) = store.phase else { return nil }
            switch failure {
            case .validation(.serverRequired):
                return String(localized: "auth.login.serverRequired",
                              comment: "Shown when the server field is empty")
            case .validation(.serverInvalid):
                return String(localized: "auth.login.serverInvalid",
                              comment: "Shown when the server field is not a valid HTTP(S) URL")
            case .validation(.usernameRequired):
                return String(localized: "auth.login.usernameRequired",
                              comment: "Shown when the username field is empty")
            case .validation(.passwordRequired):
                return String(localized: "auth.login.passwordRequired",
                              comment: "Shown when the password field is empty")
            case .authentication(.invalidCredentials):
                return String(localized: "auth.login.error.invalidCredentials",
                              comment: "Wrong username or password")
            case .authentication(.networkUnavailable):
                return String(localized: "auth.login.error.networkUnavailable",
                              comment: "Device is offline during sign in")
            case let .authentication(.server(message)):
                return message
            case .authentication(.unknown):
                return String(localized: "auth.login.error.unknown",
                              comment: "Generic sign in failure")
            }
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField(
                            String(localized: "auth.login.server",
                                   comment: "Login form server field label"),
                            text: Binding(
                                get: { store.server },
                                set: { store.send(.serverChanged($0)) },
                            ),
                            prompt: Text(verbatim: "https://your-server.example"),
                        )
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                        #endif
                            .accessibilityIdentifier("auth.login.server")

                        TextField(
                            String(localized: "auth.login.username",
                                   comment: "Login form username field label"),
                            text: Binding(
                                get: { store.username },
                                set: { store.send(.usernameChanged($0)) },
                            ),
                        )
                        .textContentType(.username)
                        .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                            .accessibilityIdentifier("auth.login.username")

                        SecureField(
                            String(localized: "auth.login.password",
                                   comment: "Login form password field label"),
                            text: Binding(
                                get: { store.password },
                                set: { store.send(.passwordChanged($0)) },
                            ),
                        )
                        .textContentType(.password)
                        .accessibilityIdentifier("auth.login.password")
                    } header: {
                        Text(
                            String(localized: "auth.login.title",
                                   comment: "Login screen title / section header"),
                        )
                    } footer: {
                        if let message = failureMessage {
                            Text(message)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("auth.login.error")
                        }
                    }

                    Section {
                        Button {
                            store.send(.submit)
                        } label: {
                            HStack {
                                if store.isSubmitting {
                                    ProgressView()
                                }
                                Text(
                                    store.isSubmitting
                                        ? String(localized: "auth.login.submitting",
                                                 comment: "Submit button label while signing in")
                                        : String(localized: "auth.login.submit",
                                                 comment: "Login submit button label"),
                                )
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isSubmitting)
                        .accessibilityIdentifier("auth.login.submit")
                    }
                }
                #if os(iOS)
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button(String(localized: "auth.login.submit")) {
                            store.send(.submit)
                        }
                        .disabled(store.isSubmitting)
                        .accessibilityIdentifier("auth.login.keyboard.submit")
                    }
                }
                #endif
                .navigationTitle(
                    String(localized: "auth.login.title",
                           comment: "Login screen title / section header"),
                )
            }
            .task {
                store.send(.task)
            }
        }
    }
}
