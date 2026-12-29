import CalCoCore
import SwiftUI

struct SearchResultRow: View {
    let result: ResultView
    /// Hidden in My Meals, where every row is a meal.
    var showsKindPill = true
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Text(result.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if result.isMeal, showsKindPill {
                        LogItemKindPill()
                    }
                }
                if let brand = result.brand {
                    Text(brand)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let categories = result.categories {
                    Text(categories)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let ingredients = result.ingredients {
                    Text([ingredients, result.kcal].compactMap(\.self).joined(separator: " · "))
                        .numeral(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let quantity = result.lastQuantity {
                    Text(quantity)
                        .numeral(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(result.isMeal ? "search.result.meal.\(result.id)" : "search.result.\(result.id)")
    }
}
