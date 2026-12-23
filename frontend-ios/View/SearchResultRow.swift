import SwiftUI

struct SearchResultRow: View {
    let result: LogItemSearchResult
    /// Hidden in My Meals, where every row is a meal.
    var showsKindPill: Bool = true
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                switch result {
                case let .product(product, lastUsed):
                    productContent(product)
                    lastUsedContent(lastUsed)
                case let .meal(meal, lastUsed):
                    mealContent(meal)
                    lastUsedContent(lastUsed)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private var accessibilityIdentifier: String {
        switch result {
        case let .product(product, _): "search.result.\(product.id)"
        case let .meal(meal, _): "search.result.meal.\(meal.id)"
        }
    }

    @ViewBuilder
    private func productContent(_ product: FoodSearchResult) -> some View {
        Text(product.name)
            .font(.body)
            .foregroundStyle(.primary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        if let brand = product.brand, !brand.isEmpty {
            Text(brand)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        if !product.categories.isEmpty {
            Text(product.categories.joined(separator: ", "))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func mealContent(_ meal: MealSearchResult) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Text(meal.name)
                .font(.body)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if showsKindPill {
                LogItemKindPill()
            }
        }
        Text(mealSubtitle(meal))
            .numeral(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private func mealSubtitle(_ meal: MealSearchResult) -> String {
        var parts = [
            String(
                format: String(localized: "search.meal.ingredients"),
                Int64(meal.componentCount),
            ),
        ]
        if let energyKcal = meal.nutritionSummary?.energyKcal {
            parts.append(String(
                format: String(localized: "search.meal.kcal"),
                DisplayNumberFormat.decimal(energyKcal),
            ))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func lastUsedContent(_ lastUsed: LastUsed?) -> some View {
        if let lastUsed {
            Text(lastUsed.quantity.described)
                .numeral(.subheadline)
                .foregroundStyle(.secondary)
            Text(String(
                format: String(localized: "search.recents.lastUsed"),
                lastUsed.date.shortDisplayTitle(),
            ))
            .font(.caption)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
