import CalCoCore
import SwiftUI

struct SettingsTab: View {
    @Environment(AppCore.self) private var core
    @Environment(\.paneLayout) private var paneLayout
    @State private var isSignOutPresented = false

    private var panes: [PaneView] {
        core.stacks[.settings] ?? []
    }

    var body: some View {
        let (stack, sheet) = Array(panes.dropFirst()).splitAtSheet {
            if case .newApiKey = $0 {
                true
            } else {
                false
            }
        }
        Group {
            if paneLayout == .stack {
                PaneStack(below: panes.first?.id, panes: stack) { list(isSidebar: false) }
            } else {
                SidebarSplit {
                    NavigationStack { list(isSidebar: true) }
                } detail: {
                    PaneStack(below: panes.first?.id, panes: stack, isDetail: true) { emptyDetail }
                }
            }
        }
        .modifier(PaneSheet(below: stack.last?.id ?? panes.first?.id, panes: sheet))
    }

    private var emptyDetail: some View {
        ContentState(kind: .empty(
            title: String(localized: "settings.detail.empty.title"),
            message: String(localized: "settings.detail.empty.message"),
            systemImage: "gearshape",
            action: nil,
        ))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.detail.empty")
        .background(FamilyPalette.paper)
    }

    private func isOpen(_ target: SettingsTarget) -> Bool {
        guard let page = panes.last?.page else { return false }
        switch (target, page) {
        case (.goals, .goals(_)), (.mealSlots, .mealSlots(_)),
             (.apiKeys, .apiKeys(_)), (.apiKeys, .newApiKey(_)):
            return true
        default:
            return false
        }
    }

    /// Beside its detail the list replaces the open page, but never one with unsaved changes.
    private func open(_ target: SettingsTarget) {
        guard !isOpen(target), !panes.contains(where: \.dirty) else { return }
        if panes.count > 1, let root = panes.first {
            core.send(.back(root.id))
        }
        core.send(.openSettings(target))
    }

    private func list(isSidebar: Bool) -> some View {
        List {
            if let notice = core.model.notice {
                Notice(message: notice, tone: .success, messageIdentifier: "settings.saved")
                    .listRowBackground(FamilyPalette.card)
            }
            Section(String(localized: "tab.diary")) {
                row(String(localized: "settings.goals.title"), icon: "target",
                    identifier: "settings.row.goals",
                    isSelected: isSidebar && isOpen(.goals),
                    onSidebar: isSidebar,
                    showsChevron: !isSidebar)
                {
                    open(.goals)
                }
                row(String(localized: "settings.slots.title"), icon: "list.bullet",
                    identifier: "settings.row.slots",
                    isSelected: isSidebar && isOpen(.mealSlots),
                    onSidebar: isSidebar,
                    showsChevron: !isSidebar)
                {
                    open(.mealSlots)
                }
            }
            .listRowBackground(FamilyPalette.card)
            Section {
                row(String(localized: "apiKeys.title"), icon: "key",
                    identifier: "settings.apiKeys.entry",
                    isSelected: isSidebar && isOpen(.apiKeys),
                    onSidebar: isSidebar,
                    showsChevron: !isSidebar) { open(.apiKeys) }
                if let server = LoginServer.current {
                    LabeledContent(String(localized: "settings.server.connected"),
                                   value: server.absoluteString)
                        .sidebarSelection(false, onSidebar: isSidebar)
                        .accessibilityIdentifier("settings.server.connected")
                }
            } header: {
                Text(String(localized: "settings.account.title"))
            }
            .listRowBackground(FamilyPalette.card)
            Section {
                Button(role: .destructive) { isSignOutPresented = true } label: {
                    Label(String(localized: "auth.signOut"), systemImage: "rectangle.portrait.and.arrow.right")
                }
                .accessibilityIdentifier("auth.signOut")
                .confirmationDialog(String(localized: "settings.signOut.confirmTitle"),
                                    isPresented: $isSignOutPresented, titleVisibility: .visible)
                {
                    Button(String(localized: "auth.signOut"), role: .destructive) {
                        core.send(.logout)
                    }
                    .accessibilityIdentifier("settings.signOut.confirm")
                    Button(String(localized: "diary.common.cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized: "settings.signOut.confirmMessage"))
                }
                .sidebarSelection(false, onSidebar: isSidebar)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .sidebarListStyle(isSidebar)
        .accessibilityIdentifier("settings.root")
        .navigationTitle(String(localized: "tab.settings"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(
        _ title: String, icon: String, identifier: String,
        isSelected: Bool = false, onSidebar: Bool = false,
        showsChevron: Bool = true,
        action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Label(title, systemImage: icon)
                Spacer()
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .sidebarSelection(isSelected, onSidebar: onSidebar)
    }
}
