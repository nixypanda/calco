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
        VStack(alignment: .leading, spacing: Spacing.s) {
            if showsCalories {
                calories
            }
            MacroSplitBar(shares: nutrition?.macroShares ?? [])
            columns {
                macro(.protein, "PROTEIN_G", percent: percents?[0])
                macro(.carbs, "CARBS_G", percent: percents?[1])
                macro(.fat, "FAT_G", percent: percents?[2])
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var calories: some View {
        let value = rounded(amount("ENERGY_KCAL"), scale: 0) ?? "—"
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            SecondaryNumeral(value)
                .accessibilityLabel("\(String(localized: "meals.nutrient.energy")), \(value) kcal")
                .accessibilityIdentifier(ifPresent: identifierPrefix.map { "\($0).energy" })
            Text(verbatim: "kcal")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func amount(_ code: String) -> String? {
        nutrition?.rows.first { $0.code == code }?.value
    }

    /// Whole percents that always add up to 100.
    private var percents: [Int]? {
        guard let shares = nutrition?.macroShares, shares.contains(where: { $0 > 0 }) else { return nil }
        let protein = Int((shares[0] * 100).rounded())
        let carbs = min(100 - protein, Int((shares[1] * 100).rounded()))
        return [protein, carbs, 100 - protein - carbs]
    }

    private func rounded(_ raw: String?, scale: Int) -> String? {
        guard let raw, let value = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite else { return nil }
        return DisplayNumberFormat.trimmedDecimal(Decimal(value), scale: scale)
    }

    private func macro(
        _ kind: WidgetMacro,
        _ code: String,
        percent: Int?,
    ) -> some View {
        let name = kind.name
        let grams = rounded(amount(code), scale: 1).map { "\($0) g" } ?? "—"
        let share = percent.map { "\($0)%" }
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
