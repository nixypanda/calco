import SwiftUI

/// A list column beside its detail. The background fills the strip behind the
/// status bar that the split view otherwise leaves in the window colour.
struct SidebarSplit<Sidebar: View, Detail: View>: View {
    private let sidebar: Sidebar
    private let detail: Detail

    init(@ViewBuilder sidebar: () -> Sidebar, @ViewBuilder detail: () -> Detail) {
        self.sidebar = sidebar()
        self.detail = detail()
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .background(FamilyPalette.paper)
    }
}

extension View {
    /// Sidebar lists share one look; the same list pushed on iPhone stays grouped.
    @ViewBuilder
    func sidebarListStyle(_ isSidebar: Bool) -> some View {
        if isSidebar {
            listStyle(.sidebar)
        } else {
            listStyle(.insetGrouped)
        }
    }

    /// Marks the row whose detail is open beside the list. Grouped rows sit
    /// on `card`; a system sidebar keeps its native transparent row. The
    /// selected row uses the family selection tint (design-spec §2).
    func sidebarSelection(_ isSelected: Bool, onSidebar: Bool = false) -> some View {
        listRowBackground(
            isSelected
                ? AnyView(
                    RoundedRectangle(cornerRadius: CornerRadius.control, style: .continuous)
                        .fill(FamilyPalette.accentSoft),
                )
                : onSidebar ? AnyView(Color.clear) : AnyView(FamilyPalette.card),
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
