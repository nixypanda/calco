import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct UsersLogin {
    public enum Phase: Equatable, Sendable {
        case editing
        case submitting(requestID: UUID)
        case failed(LoginFailure)
    }

    @ObservableState
    public struct State: Equatable {
        public var username: String = ""
        public var password: String = ""
        public var phase: Phase = .editing

        public init(
            username: String = "",
            password: String = "",
            phase: Phase = .editing,
        ) {
            self.username = username
            self.password = password
            self.phase = phase
        }

        public var isSubmitting: Bool {
            if case .submitting = phase {
                true
            } else {
                false
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case usernameChanged(String)
        case passwordChanged(String)
        case submit
        case submitResponse(UUID, SessionCoordinator.SignInResult)
    }

    private enum CancelID {
        case submit
    }

    @Dependency(\.sessionClient) private var sessionClient
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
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

                let requestID = uuid()
                state.phase = .submitting(requestID: requestID)

                let password = state.password
                return .run { send in
                    let result = await sessionClient.signIn(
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
                    state.phase = .editing
                    state.password = ""
                    return .none

                case .rejectedUnsupportedRole:
                    // The shared session authority owns unsupported-account
                    // presentation. The leaf only stops its own submission.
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

    private func map(_ failure: SessionCoordinator.Failure) -> AuthError {
        switch failure {
        case .invalidCredentials: .invalidCredentials
        case .networkUnavailable, .timedOut: .networkUnavailable
        case let .server(message): .server(message)
        case .cancelled, .unknown: .unknown
        }
    }
}

public extension UsersLogin {
    struct Content: View {
        @Bindable var store: StoreOf<UsersLogin>
        private var failureMessage: String? {
            guard case let .failed(failure) = store.phase else { return nil }
            switch failure {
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

        public var body: some View {
            NavigationStack {
                Form {
                    Section {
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
        }
    }
}
