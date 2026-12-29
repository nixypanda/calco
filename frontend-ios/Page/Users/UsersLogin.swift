import CalCoCore
import SwiftUI

struct UsersLogin: View {
    private enum Field { case server, username, password }

    let view: SignInView
    /// Called with what is about to be sent, to remember if it works.
    let onSubmit: @MainActor (LoginCredentials) -> Void
    let send: @MainActor (SignInEvent) -> Void
    /// The core learns the server only on submit; until then it is a preference of this device.
    @State private var server = ""
    @State private var failure: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedField: Field?

    private func load() {
        guard server.isEmpty else { return }
        server = LoginServer.draft
        guard let saved = KeychainLoginCredentialsStore.shared.load(),
              LoginServer.areSame(server, saved.server), view.username.isEmpty, view.password.isEmpty
        else { return }
        send(.username(saved.username))
        send(.password(saved.password))
    }

    private func edit(_ event: SignInEvent) {
        failure = nil
        send(event)
    }

    /// A password typed for one server never goes to another.
    private func changeServer(to next: String) {
        guard next != server else { return }
        if !LoginServer.areSame(server, next) {
            send(.password(""))
            if let saved = KeychainLoginCredentialsStore.shared.load(), saved.username == view.username {
                send(.username(""))
            }
        }
        failure = nil
        server = next
        LoginServerStore.shared.save(next)
    }

    private func submit() {
        guard !view.busy else { return }
        guard !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failure = String(localized: "auth.login.serverRequired")
            return
        }
        guard let url = CalCoRuntimeConfiguration.normalizedServerURL(from: server) else {
            failure = String(localized: "auth.login.serverInvalid")
            return
        }
        failure = nil
        onSubmit(LoginCredentials(
            server: url.absoluteString,
            username: view.username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: view.password,
        ))
        send(.server(url.absoluteString))
        send(.submit)
    }

    private func revealPassword(_ proxy: ScrollViewProxy) {
        guard focusedField == .username, !dynamicTypeSize.isAccessibilitySize else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: Motion.standard)) {
            proxy.scrollTo(Field.password, anchor: .bottom)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    Section {
                        VStack(spacing: Spacing.m) {
                            RingoView(pose: view.expired ? .signedOut : .idle, size: 96)
                            if view.expired, failure == nil {
                                Notice(
                                    message: String(
                                        localized: "auth.login.expired",
                                        comment: "Shown on sign-in when the session expired",
                                    ),
                                    tone: .info,
                                    messageIdentifier: "auth.login.expired",
                                )
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }

                    Section {
                        TextField(
                            String(localized: "auth.login.server",
                                   comment: "Login form server field label"),
                            text: Binding(
                                get: { server },
                                set: changeServer,
                            ),
                            prompt: Text(verbatim: "https://your-server.example"),
                        )
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .focused($focusedField, equals: .server)
                        .accessibilityIdentifier("auth.login.server")

                        TextField(
                            String(localized: "auth.login.username",
                                   comment: "Login form username field label"),
                            text: Binding(
                                get: { view.username },
                                set: { edit(.username($0)) },
                            ),
                        )
                        .textContentType(.username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($focusedField, equals: .username)
                        .accessibilityIdentifier("auth.login.username")

                        SecureField(
                            String(localized: "auth.login.password",
                                   comment: "Login form password field label"),
                            text: Binding(
                                get: { view.password },
                                set: { edit(.password($0)) },
                            ),
                        )
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                        .id(Field.password)
                        .accessibilityIdentifier("auth.login.password")
                    } footer: {
                        if let message = failure ?? view.error {
                            Notice(
                                message: message,
                                tone: .error,
                                messageIdentifier: "auth.login.error",
                            )
                        }
                    }
                    .listRowBackground(FamilyPalette.card)

                    Section {
                        Button {
                            submit()
                        } label: {
                            HStack(spacing: Spacing.s) {
                                if view.busy {
                                    ProgressView()
                                }
                                Text(
                                    view.busy
                                        ? String(localized: "auth.login.submitting",
                                                 comment: "Submit button label while signing in")
                                        : String(localized: "auth.login.submit",
                                                 comment: "Login submit button label"),
                                )
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(view.busy)
                        .accessibilityIdentifier("auth.login.submit")
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                .scrollContentBackground(.hidden)
                .background { FamilyPalette.paper.ignoresSafeArea(.all) }
                .onChange(of: focusedField) { revealPassword(proxy) }
                .onReceive(
                    NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification),
                ) { _ in revealPassword(proxy) }
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(String(localized: "auth.login.submit")) {
                        submit()
                    }
                    .disabled(view.busy)
                    .accessibilityIdentifier("auth.login.keyboard.submit")
                }
            }
            .navigationTitle(
                String(localized: "auth.login.title",
                       comment: "Login screen title / section header"),
            )
            .adaptiveContentWidth(480)
        }
        .task {
            load()
        }
    }
}
