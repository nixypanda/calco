import CalCoCore
import SwiftUI

struct MealList: View {
    let view: LibraryListView
    let isSidebar: Bool
    let showsAdd: Bool
    let selectedID: String?
    let send: (LibraryListEvent) -> Void

    private var isBusy: Bool {
        view.logging != nil || view.deleting != nil
    }

    var body: some View {
        Group {
            switch view.status {
            case .loading:
                ContentState(kind: .loading(message: String(localized: "meals.list.loading")))
            case let .failed(problem):
                ScrollView {
                    LoadFailure(problem: problem, retryIdentifier: "meals.list.retry")
                        .frame(maxWidth: 480)
                        .padding()
                        .frame(maxWidth: .infinity, minHeight: 320)
                }
                .accessibilityIdentifier("meals.list.error")
            case .ready where view.rows.isEmpty && !isSearching:
                emptyView
            case .ready:
                mealList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FamilyPalette.paper)
        .navigationTitle(String(localized: "meals.list.title"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: Binding(get: { view.query }, set: { send(.query($0)) }),
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(String(localized: "meals.list.search.placeholder")),
        )
        .alert(
            String(localized: "meals.detail.delete.confirmTitle"),
            isPresented: Binding(get: { view.confirming != nil }, set: {
                if !$0 {
                    send(.cancelDelete)
                }
            }),
        ) {
            Button(String(localized: "meals.detail.delete.confirmAction"), role: .destructive) {
                send(.confirmDelete)
            }
            .accessibilityIdentifier("meals.list.delete.confirm.action")
            Button(String(localized: "diary.common.cancel"), role: .cancel) { send(.cancelDelete) }
                .accessibilityIdentifier("meals.list.delete.confirm.cancel")
        } message: {
            Text(String(localized: "meals.detail.delete.confirmMessage"))
        }
        .toolbar {
            if showsAdd {
                ToolbarItem(placement: .primaryAction) {
                    Button { send(.create) } label: {
                        Label(String(localized: "meals.list.add"), systemImage: "plus")
                    }
                    .disabled(isBusy)
                    .accessibilityIdentifier("meals.list.add")
                }
            }
        }
    }

    private var isSearching: Bool {
        !view.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var emptyView: some View {
        VStack(spacing: Spacing.l) {
            message
                .padding(.horizontal)
            ContentState(kind: .empty(
                title: String(localized: "meals.list.empty.title"),
                message: String(localized: "meals.list.empty.message"),
                systemImage: "fork.knife",
                action: UiAction(
                    String(localized: "meals.list.add"),
                    identifier: "meals.list.empty.add",
                    prominence: .prominent,
                    isDisabled: isBusy,
                ) { send(.create) },
                mascot: .empty,
            ))
            .accessibilityIdentifier("meals.list.empty")
        }
    }

    @ViewBuilder
    private var message: some View {
        if let text = view.error ?? view.logged.map({ _ in String(localized: "meals.list.quickAdd.added") }) {
            Notice(
                message: text,
                tone: view.error == nil ? .success : .error,
                dismiss: UiAction(String(localized: "meals.common.dismiss")) { send(.dismissMessage) },
            )
            .accessibilityIdentifier("meals.list.quickAdd.message")
        }
    }

    private var mealList: some View {
        List {
            if view.error != nil || view.logged != nil {
                Section { message }
                    .listRowBackground(FamilyPalette.card)
            }
            Section {
                if view.rows.isEmpty {
                    ContentState(
                        kind: .empty(
                            title: String(localized: "meals.list.search.empty"),
                            message: nil,
                            systemImage: "magnifyingglass",
                            action: nil,
                        ),
                        placement: .row,
                    )
                    .accessibilityIdentifier("meals.list.search.empty")
                } else {
                    ForEach(view.rows, id: \.id, content: row)
                }
            }
            .listRowBackground(FamilyPalette.card)
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .sidebarListStyle(isSidebar)
        .contentMargins(.top, isSidebar ? nil : Spacing.l, for: .scrollContent)
        .refreshesCore()
        .accessibilityIdentifier("meals.list")
    }

    private func row(_ meal: LibraryItemView) -> some View {
        HStack(alignment: .center, spacing: Spacing.m) {
            Button {
                send(.open(meal.id))
            } label: {
                HStack(alignment: .center, spacing: Spacing.s) {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(meal.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !meal.portion.isEmpty {
                            Text(meal.portion)
                                .numeral(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: Spacing.s)
                    if !isSidebar {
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
            .disabled(isBusy)
            .accessibilityIdentifier("meals.list.row.\(meal.id)")
            .accessibilityHint(String(localized: "meals.list.openHint"))

            Button {
                send(.quickAdd(meal.id))
            } label: {
                Group {
                    if view.logging == meal.id {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "plus.circle")
                            .font(.title3)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(format: String(localized: "meals.list.quickAdd.a11y"), meal.name))
            .accessibilityIdentifier("meals.list.quickAdd.\(meal.id)")
            .disabled(isBusy || view.logged != nil || view.error != nil)
        }
        .padding(.vertical, Spacing.xxs)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                send(.delete(meal.id))
            } label: {
                Label(String(localized: "meals.detail.delete"), systemImage: "trash")
            }
            .accessibilityIdentifier("meals.list.row.\(meal.id).delete")

            Button {
                send(.edit(meal.id))
            } label: {
                Label(String(localized: "meals.list.edit"), systemImage: "pencil")
            }
            .accessibilityIdentifier("meals.list.row.\(meal.id).edit")
        }
        .sidebarSelection(isSidebar && selectedID == meal.id, onSidebar: isSidebar)
    }
}
