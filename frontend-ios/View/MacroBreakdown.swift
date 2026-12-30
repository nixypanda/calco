import CalCoCore
import SwiftUI

extension NutritionView {
    /// What `MacroBreakdown` already shows.
    static let summarised: Set = ["ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G"]
}

/// What a portion is made of: optionally its calories, how the macros split
/// them, and the grams of each macro. Every screen that shows a food's
/// nutrition uses this block.
struct MacroBreakdown: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let nutrition: NutritionView?
    var showsCalories = false
    var identifierPrefix: String?

    var body: some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.m))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.s))
        let composition = nutrition?.composition
        VStack(alignment: .leading, spacing: Spacing.s) {
            if showsCalories {
                calories
            }
            MacroSplitBar(shares: nutrition?.macroShares ?? [])
            columns {
                macro(.protein, composition?.protein)
                macro(.carbs, composition?.carbs)
                macro(.fat, composition?.fat)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var calories: some View {
        let value = nutrition?.composition.energy ?? "—"
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            SecondaryNumeral(value)
                .accessibilityLabel("\(String(localized: "meals.nutrient.energy")), \(value) kcal")
                .accessibilityIdentifier(ifPresent: identifierPrefix.map { "\($0).energy" })
            Text(verbatim: "kcal")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func macro(
        _ kind: WidgetMacro,
        _ amount: NutritionMacroView?,
    ) -> some View {
        let name = kind.name
        let grams = (amount?.grams).map { "\($0) g" } ?? "—"
        let share = (amount?.percent).map { "\($0)%" }
        return VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(spacing: Spacing.xs) {
                MacroDot(color: MacroPalette.color(kind))
                Text([name, share].compactMap(\.self).joined(separator: " "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .accessibilityHidden(true)
            Text(grams)
                .numeral(.headline)
                .accessibilityLabel([name, grams, share].compactMap(\.self).joined(separator: ", "))
                .accessibilityIdentifier(ifPresent: identifierPrefix.map { "\($0).\(kind.rawValue)" })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}
