import SwiftUI

/// The measured geometry of the system's floating tab bar on iPhone: a pill, a
/// gap, then the round button set apart. SwiftUI doesn't expose it, and controls
/// floating above the bar must share its edges.
enum FloatingBar {
    static let height: CGFloat = 62
    /// A text field stacked on the bar shares its widths, not its height.
    static let fieldHeight: CGFloat = 48
    static let sideMargin: CGFloat = 21
    static let gap: CGFloat = Spacing.s
}

extension View {
    /// A glass control as wide as the tab bar's own round button, and round
    /// unless it is given a smaller height.
    func floatingBarButton(_ glass: Glass = .regular, height: CGFloat = FloatingBar.height) -> some View {
        frame(width: FloatingBar.height, height: height)
            .contentShape(Capsule())
            .glassEffect(glass.interactive(), in: Capsule())
    }
}
