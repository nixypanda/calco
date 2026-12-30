import CalCoCore
import SwiftUI

struct LibraryTab: View {
    @Environment(AppCore.self) private var core
    @Environment(\.paneLayout) private var paneLayout
    @State private var pendingOpen: LibraryListEvent?

    private var segment: TabRoot {
        core.library
    }

    private var panes: [PaneView] {
        core.stacks[segment] ?? []
    }

    private var segments: Binding<LibrarySegment> {
        Binding(
            get: { segment == .meals ? .meals : .foods },
            set: { core.select($0 == .meals ? .meals : .foods) },
        )
    }

    var body: some View {
        let stack = Array(panes.dropFirst())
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
        // Each segment has a stack of its own.
        .id(segment)
        .alert(
            String(localized: "diary.editor.discard.title"),
            isPresented: Binding(get: { pendingOpen != nil }, set: {
                if !$0 {
                    pendingOpen = nil
                }
            }),
            presenting: pendingOpen,
        ) { event in
            Button(String(localized: "diary.editor.discard.action"), role: .destructive) { replace(with: event) }
                .accessibilityIdentifier("library.replace.confirm")
            Button(String(localized: "diary.common.cancel"), role: .cancel) {}
                .accessibilityIdentifier("library.replace.cancel")
        } message: { _ in
            Text(String(localized: "editor.discard.message"))
        }
    }

    @ViewBuilder
    private func list(isSidebar: Bool) -> some View {
        if let pane = panes.first, case let .library(view) = pane.page {
            // After Back a toolbar control that stayed through the push ignores taps.
            let isOnTop = isSidebar || panes.count == 1
            let selected = isSidebar ? panes.dropFirst().first.flatMap(itemID) : nil
            Group {
                if segment == .meals {
                    MealList(view: view, isSidebar: isSidebar, showsAdd: isOnTop, selectedID: selected, send: open)
                } else {
                    Library(view: view, isSidebar: isSidebar, selectedID: selected, send: open)
                }
            }
            .toolbar {
                if isOnTop {
                    ToolbarItem(placement: .principal) {
                        LibrarySegmentPicker(selection: segments)
                    }
                }
            }
        }
    }

    private func itemID(_ pane: PaneView) -> String? {
        switch pane.page {
        case let .meal(view):
            return view.id
        case let .mealEditor(view):
            return view.id
        case let .customFood(view):
            return view.id
        case let .foodEditor(view):
            guard case let .edit(id) = view.mode else { return nil }
            return id
        default:
            return nil
        }
    }

    /// Beside its detail the list replaces the open page, and asks first if that loses changes.
    private func open(_ event: LibraryListEvent) {
        switch event {
        case .open, .create, .edit:
            if panes.contains(where: \.dirty) {
                pendingOpen = event
            } else {
                replace(with: event)
            }
        default:
            send(event)
        }
    }

    private func replace(with event: LibraryListEvent) {
        if panes.count > 1, let root = panes.first {
            core.send(.back(root.id))
        }
        send(event)
    }

    private func send(_ event: LibraryListEvent) {
        guard let root = panes.first else { return }
        core.send(root.id, .library(event))
    }

    private var emptyDetail: some View {
        ContentState(kind: segment == .meals
            ? .empty(
                title: String(localized: "meals.detail.empty.title"),
                message: String(localized: "meals.detail.empty.message"),
                systemImage: "fork.knife",
                action: nil,
            )
            : .empty(
                title: String(localized: "library.detail.empty.title"),
                message: String(localized: "library.detail.empty.message"),
                systemImage: "books.vertical",
                action: nil,
            ))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier(segment == .meals ? "library.meals.detail.empty" : "library.detail.empty")
            .background(FamilyPalette.paper)
    }
}
