import SwiftUI

public enum WidgetMacro: String, CaseIterable, Sendable {
    case protein
    case carbs
    case fat
}

public enum MacroPalette {
    public static let calories: Color = .blue

    public static func color(_ macro: WidgetMacro) -> Color {
        switch macro {
        case .protein: .pink
        case .carbs: .green
        case .fat: .orange
        }
    }
}
