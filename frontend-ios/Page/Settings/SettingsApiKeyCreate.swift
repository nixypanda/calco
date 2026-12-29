import CalCoCore
import SwiftUI

struct SettingsApiKeyCreate: View {
    let view: NewKeyView
    let page: PageContext
    let send: @MainActor (NewKeyEvent) -> Void
    @FocusState private var isNameFocused: Bool
    @State private var isRevealed = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let token = view.token {
                secret(token)
                    .navigationTitle(String(localized: "apiKeys.secret.title"))
            } else {
                form
                    .navigationTitle(String(localized: "apiKeys.create.title"))
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button(String(localized: "diary.common.cancel"), action: page.close)
                                .disabled(view.busy)
                                .accessibilityIdentifier("settings.apiKeys.create.cancel")
                        }
                    }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled()
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                isRevealed = false
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var form: some View {
        Form {
            Section {
                TextField(
                    String(localized: "apiKeys.create.name"),
                    text: Binding(get: { view.name }, set: { send(.name($0)) }),
                )
                .focused($isNameFocused)
                .submitLabel(.done)
                .onSubmit { isNameFocused = false }
                .disabled(view.busy)
                .accessibilityIdentifier("settings.apiKeys.create.name")
            }
            .listRowBackground(FamilyPalette.card)

            Section {
                Picker(
                    String(localized: "apiKeys.create.scope"),
                    selection: Binding(get: { view.scope }, set: { send(.scope($0)) }),
                ) {
                    Text(String(localized: "apiKeys.scope.read"))
                        .tag(KeyScope.read)
                    Text(String(localized: "apiKeys.scope.readWrite"))
                        .tag(KeyScope.readWrite)
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .disabled(view.busy)
                .accessibilityIdentifier("settings.apiKeys.create.scope")

                Text(view.scopeDescription)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(String(localized: "apiKeys.create.scope"))
            }
            .listRowBackground(FamilyPalette.card)

            Section {
                Picker(
                    String(localized: "apiKeys.create.expiry"),
                    selection: Binding(get: { view.expiresInDays }, set: { send(.expiresInDays($0)) }),
                ) {
                    ForEach(view.expiries, id: \.self) { expiry in
                        Text(expiry.label).tag(expiry.days)
                    }
                }
                .disabled(view.busy)
                .accessibilityIdentifier("settings.apiKeys.create.expiry")
            }
            .listRowBackground(FamilyPalette.card)

            if let error = view.error {
                Section {
                    if view.uncertain {
                        Label(
                            String(localized: "apiKeys.create.uncertain.title"),
                            systemImage: "questionmark.circle",
                        )
                        .font(.headline)
                        .foregroundStyle(Color("WarningFg"))
                        .accessibilityIdentifier("settings.apiKeys.create.uncertain")
                    }
                    Notice(message: error, tone: .error, messageIdentifier: "settings.apiKeys.create.error")
                    if view.uncertain {
                        Button(String(localized: "apiKeys.create.refresh"), action: page.close)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("settings.apiKeys.create.refresh")
                    }
                }
                .listRowBackground(FamilyPalette.card)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            createSubmitBar
        }
        .disabled(view.busy)
        .accessibilityHidden(view.busy)
        .overlay {
            if view.busy {
                submittingOverlay
            }
        }
    }

    private var createSubmitBar: some View {
        PinnedActionBar {
            Button {
                isNameFocused = false
                send(.submit)
            } label: {
                PinnedActionLabel(
                    title: view.busy
                        ? String(localized: "apiKeys.create.submitting")
                        : String(localized: "apiKeys.create.submit"),
                    isBusy: view.busy,
                )
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            .disabled(view.busy)
            .accessibilityIdentifier("settings.apiKeys.create.submitBottom")
        }
    }

    private var submittingOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()
            VStack(spacing: Spacing.m) {
                ProgressView()
                Text(String(localized: "apiKeys.create.submitting"))
                    .font(.headline)
            }
            .padding(Spacing.xxl)
            .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.apiKeys.create.submitting")
    }

    private func secret(_ token: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                Notice(
                    message: String(localized: "apiKeys.secret.warning"),
                    tone: .warning,
                    systemImage: "exclamationmark.triangle.fill",
                    font: .subheadline.weight(.semibold),
                    messageIdentifier: "settings.apiKeys.secret.warning",
                )

                if isRevealed {
                    Text(token)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .privacySensitive()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.m)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: CornerRadius.control))
                        .accessibilityIdentifier("settings.apiKeys.secret")

                    Button(String(localized: "apiKeys.secret.hide")) {
                        isRevealed = false
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("settings.apiKeys.secret.hide")
                } else {
                    Text(String(localized: "apiKeys.secret.hidden"))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.m)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: CornerRadius.control))
                        .accessibilityIdentifier("settings.apiKeys.secret.hidden")

                    Button(String(localized: "apiKeys.secret.reveal")) {
                        isRevealed = true
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("settings.apiKeys.secret.reveal")
                }

                HStack(spacing: Spacing.m) {
                    Button {
                        send(.copy)
                    } label: {
                        Label(
                            String(localized: "apiKeys.secret.copy"),
                            systemImage: "doc.on.doc",
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(view.copy == .copying || !isRevealed)
                    .accessibilityLabel(String(localized: "apiKeys.secret.copy.accessibility"))
                    .accessibilityIdentifier("settings.apiKeys.secret.copy")

                    switch view.copy {
                    case .idle, .copying: EmptyView()
                    case .copied:
                        Notice(
                            message: String(localized: "apiKeys.secret.copied"),
                            tone: .success,
                            font: .footnote.weight(.semibold),
                            messageIdentifier: "settings.apiKeys.secret.copied",
                        )
                    case .failed:
                        Notice(
                            message: String(localized: "apiKeys.secret.copyFailed"),
                            tone: .error,
                            messageIdentifier: "settings.apiKeys.secret.copyError",
                        )
                    }
                }

                VStack(alignment: .leading, spacing: Spacing.s) {
                    Text(String(localized: "apiKeys.secret.usage"))
                        .font(.subheadline)
                    Text(String(localized: "apiKeys.secret.usageExample"))
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.m)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: CornerRadius.control))
                }

                Text(String(localized: "apiKeys.secret.storage"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    send(.done)
                } label: {
                    Text(String(localized: "apiKeys.close"))
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("settings.apiKeys.secret.done")
            }
            .padding()
            .privacySensitive()
        }
    }
}
