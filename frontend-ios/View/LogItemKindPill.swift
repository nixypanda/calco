import SwiftUI

/// The "Meal" badge that marks a meal among mixed search and recent rows.
struct LogItemKindPill: View {
    var body: some View {
        Text(String(localized: "search.meal.pill"))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xxs)
            .background(Color.accentColor.opacity(0.15), in: Capsule())
    }
}
