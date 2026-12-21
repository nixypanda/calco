import SwiftUI

public enum WidgetMacro: String, CaseIterable, Sendable {
    case protein
    case carbs
    case fat
}

public enum MacroPalette {
    /// design-spec.md §3.4: Ringo's ring colours, the same in both appearances.
    public static func color(_ macro: WidgetMacro) -> Color {
        switch macro {
        case .protein: Color(rgb: 0xFF6B8E)
        case .carbs: Color(rgb: 0x8CD867)
        case .fat: Color(rgb: 0xFFD447)
        }
    }
}
