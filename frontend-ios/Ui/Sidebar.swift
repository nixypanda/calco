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
        .background(Color(uiColor: .systemGroupedBackground))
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

    /// Marks the row whose detail is open beside the list.
    func sidebarSelection(_ isSelected: Bool) -> some View {
        listRowBackground(
            isSelected
                ? RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.accentColor.opacity(0.15))
                : nil,
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
