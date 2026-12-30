import CalCoCore
import SwiftUI

struct Library: View {
    let view: LibraryListView
    let isSidebar: Bool
    let selectedID: String?
    let send: (LibraryListEvent) -> Void

    var body: some View {
        List {
            if let error = view.error {
                Section {
                    Notice(
                        message: error,
                        tone: .error,
                        font: .body,
                        dismiss: UiAction(String(localized: "diary.common.dismiss")) { send(.dismissMessage) },
                    )
                    .accessibilityIdentifier("library.list.delete.error")
                }
                .listRowBackground(FamilyPalette.card)
            }
            LoadedSections(status: view.status, identifier: "library", loading: String(localized: "library.loading")) {
                if view.rows.isEmpty {
                    empty
                } else {
                    ForEach(view.rows, id: \.id, content: row)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .accessibilityIdentifier("library.list")
        .sidebarListStyle(isSidebar)
        .contentMargins(.top, isSidebar ? nil : Spacing.l, for: .scrollContent)
        .searchable(
            text: Binding(get: { view.query }, set: { send(.query($0)) }),
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(String(localized: "library.search.placeholder")),
        )
        .alert(
            String(localized: "library.detail.delete.confirmTitle"),
            isPresented: Binding(get: { view.confirming != nil }, set: {
                if !$0 {
                    send(.cancelDelete)
                }
            }),
        ) {
            Button(String(localized: "library.detail.delete.confirmAction"), role: .destructive) {
                send(.confirmDelete)
            }
            .accessibilityIdentifier("library.list.delete.confirm.action")
            Button(String(localized: "diary.common.cancel"), role: .cancel) { send(.cancelDelete) }
                .accessibilityIdentifier("library.list.delete.confirm.cancel")
        } message: {
            Text(String(localized: "library.detail.delete.confirmMessage"))
        }
        .navigationTitle(String(localized: "library.title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { send(.create) } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(String(localized: "library.add"))
                .accessibilityIdentifier("library.add")
                .disabled(view.deleting != nil)
            }
        }
        .refreshesCore()
    }

    @ViewBuilder
    private var empty: some View {
        if view.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentState(
                kind: .empty(
                    title: String(localized: "library.empty"),
                    message: nil,
                    systemImage: "fork.knife",
                    action: nil,
                    mascot: .empty,
                ),
                placement: .region,
                messageIdentifier: "library.empty",
            )
            .listRowBackground(FamilyPalette.card)
        } else {
            Text(String(localized: "library.search.empty"))
                .listRowBackground(FamilyPalette.card)
                .accessibilityIdentifier("library.search.empty")
        }
    }

    private func row(_ food: LibraryItemView) -> some View {
        Button {
            send(.open(food.id))
        } label: {
            HStack(alignment: .center, spacing: Spacing.s) {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(food.name)
                        .foregroundStyle(.primary)
                    if let brand = food.brand {
                        Text(brand).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: Spacing.s)
                if view.deleting == food.id {
                    ProgressView().controlSize(.small)
                } else if !isSidebar {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.row.\(food.id)")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                send(.delete(food.id))
            } label: {
                Label(String(localized: "library.detail.delete"), systemImage: "trash")
            }
            .accessibilityIdentifier("library.row.\(food.id).delete")
        }
        .sidebarSelection(isSidebar && selectedID == food.id, onSidebar: isSidebar)
    }
}

extension View {
    /// Pull to refresh. The page shows what it has until the new data arrives.
    func refreshesCore() -> some View {
        modifier(CoreRefresh())
    }
}

private struct CoreRefresh: ViewModifier {
    @Environment(AppCore.self) private var core

    func body(content: Content) -> some View {
        content.refreshable { core.send(.foreground) }
    }
}
