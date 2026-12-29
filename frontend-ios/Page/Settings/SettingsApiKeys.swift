import CalCoCore
import SwiftUI

struct SettingsApiKeys: View {
    @Environment(AppCore.self) private var core
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let view: KeysView
    let page: PageContext
    let send: @MainActor (KeysEvent) -> Void

    var body: some View {
        List {
            if let error = view.error {
                Section {
                    Notice(message: error, tone: .error, messageIdentifier: "settings.apiKeys.revoke.error")
                }
                .listRowBackground(FamilyPalette.card)
            }
            LoadedSections(
                status: view.status, identifier: "settings.apiKeys", loading: String(localized: "apiKeys.loading"),
            ) {
                keysSection
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .accessibilityIdentifier("settings.apiKeys")
        .navigationTitle(String(localized: "apiKeys.title"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "settings.apiKeys.back", isBusy: view.revoking)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { send(.create) } label: {
                    Image(systemName: "plus")
                }
                .disabled(view.limitReached || view.revoking || view.status != .ready)
                .accessibilityLabel(String(localized: "apiKeys.create"))
                .accessibilityIdentifier("settings.apiKeys.create")
            }
        }
        .refreshable { core.send(.foreground) }
        .alert(
            String(localized: "apiKeys.revoke.title"),
            isPresented: Binding(
                get: { view.confirming != nil && !view.revoking },
                set: {
                    if !$0 {
                        send(.cancelRevoke)
                    }
                },
            ),
        ) {
            Button(String(localized: "apiKeys.revoke.confirm"), role: .destructive) { send(.confirmRevoke) }
            Button(String(localized: "diary.common.cancel"), role: .cancel) { send(.cancelRevoke) }
        } message: {
            Text(view.confirmText ?? "")
        }
        .onDisappear(perform: core.device.clearCopiedSecret)
    }

    @ViewBuilder
    private var keysSection: some View {
        Section {
            if view.keys.isEmpty {
                ContentState(kind: .empty(
                    title: String(localized: "apiKeys.empty.title"),
                    message: String(localized: "apiKeys.empty.message"),
                    systemImage: "key",
                    action: nil,
                    mascot: .empty,
                ))
                .accessibilityIdentifier("settings.apiKeys.empty")
            }
            ForEach(view.keys, id: \.id, content: keyRow)
        } header: {
            Text(String(localized: "apiKeys.list.title"))
        } footer: {
            if !view.limitReached {
                Text(String(localized: "apiKeys.limit.footer"))
            }
        }
        .listRowBackground(FamilyPalette.card)

        if view.limitReached {
            Section {
                Notice(
                    message: String(localized: "apiKeys.limit.message"),
                    tone: .warning,
                    systemImage: "exclamationmark.circle",
                    messageIdentifier: "settings.apiKeys.limit",
                )
            }
            .listRowBackground(FamilyPalette.card)
        }
    }

    private func metadata(_ key: KeyView) -> String {
        [key.created, key.lastUsed, key.expires].joined(separator: " · ")
    }

    private func keyRow(_ key: KeyView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(key.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityValue(
                        dynamicTypeSize.isAccessibilitySize ? metadata(key) : "",
                    )

                Text(key.scope)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(key.hint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !dynamicTypeSize.isAccessibilitySize {
                    Text(metadata(key))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if key.expired {
                Notice(
                    message: String(localized: "apiKeys.expired"),
                    tone: .error,
                    systemImage: "clock.badge.exclamationmark",
                    font: .caption.weight(.semibold),
                )
            }

            HStack(spacing: Spacing.s) {
                if view.revoking, view.confirming == key.id {
                    ProgressView()
                    Text(String(localized: "apiKeys.revoking"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.apiKeys.revoking")
                } else {
                    Button(role: .destructive) {
                        send(.revoke(key.id))
                    } label: {
                        Text(String(localized: "apiKeys.revoke"))
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(view.revoking)
                    .accessibilityLabel(
                        String(format: String(localized: "apiKeys.revoke.named"), key.name),
                    )
                    .accessibilityIdentifier("settings.apiKeys.revoke.\(key.id)")
                }
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.apiKeys.row.\(key.id)")
    }
}
