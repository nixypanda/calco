import SwiftUI

/// The "Meal" badge that marks a meal among mixed search and recent rows.
struct LogItemKindPill: View {
    var body: some View {
        Text(String(localized: "search.meal.pill"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.15), in: Capsule())
    }
}
