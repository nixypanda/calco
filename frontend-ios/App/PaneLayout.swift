import SwiftUI

/// The window's layout, decided once so every tab agrees.
enum PaneLayout: Equatable {
    /// One column: iPhone, narrow windows and accessibility text sizes.
    case stack
    /// Library and Settings show a list beside its detail.
    case sidebar
    /// Diary and Search also show two panes.
    case twoPane

    /// Every landscape iPad is at least 1080 pt wide; a 13-inch iPad in
    /// portrait is at most 1032 pt and stays single column.
    static let twoPaneMinimumWidth: CGFloat = 1060

    static func resolve(width: CGFloat, isRegular: Bool, isAccessibilitySize: Bool) -> Self {
        guard isRegular, !isAccessibilitySize else { return .stack }
        return width >= twoPaneMinimumWidth ? .twoPane : .sidebar
    }
}

extension EnvironmentValues {
    @Entry var paneLayout: PaneLayout = .stack
}
