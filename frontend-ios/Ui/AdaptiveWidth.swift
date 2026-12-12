import SwiftUI

/// Limits scrolling content to a readable width while the scroll view itself
/// still fills the pane, so the scrollbar and top blur reach the pane edges.
private struct AdaptiveContentWidth: ViewModifier {
    private struct Pane: Equatable {
        var width: CGFloat = 0
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
    }

    @State private var pane = Pane()
    let maxWidth: CGFloat
    let background: Color

    /// `nil` keeps the system's default card inset. An explicit zero would
    /// remove it and push cards against the pane edges.
    private var extra: CGFloat? {
        // Centre within the visible width: a split detail's leading safe area
        // is added back separately below, so it must not count as free space.
        let value = (pane.width - pane.leading - pane.trailing - maxWidth) / 2
        return value > 20 ? value : nil
    }

    func body(content: Content) -> some View {
        content
            // Content margins replace the safe area rather than adding to
            // it, and a split detail extends under the floating sidebar.
            .contentMargins(.leading, extra.map { $0 + pane.leading }, for: .scrollContent)
            .contentMargins(.trailing, extra.map { $0 + pane.trailing }, for: .scrollContent)
            .background(background)
            .onGeometryChange(for: Pane.self) { geometry in
                Pane(
                    width: geometry.size.width,
                    leading: geometry.safeAreaInsets.leading,
                    trailing: geometry.safeAreaInsets.trailing,
                )
            } action: { pane = $0 }
    }
}

extension View {
    /// For `List`, `Form` and `ScrollView` screens.
    func adaptiveContentWidth(
        _ maxWidth: CGFloat,
        background: Color = Color(uiColor: .systemGroupedBackground),
    ) -> some View {
        modifier(AdaptiveContentWidth(maxWidth: maxWidth, background: background))
    }

    /// For fixed, non-scrolling content such as a status message.
    func centeredContentWidth(
        _ maxWidth: CGFloat,
        background: Color = Color(uiColor: .systemBackground),
    ) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(background)
    }
}
