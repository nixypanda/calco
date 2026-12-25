import SwiftUI

/// Each macro's share of the calories they provide together (4/4/9 kcal per
/// gram), matching the web macro bar.
struct MacroShares: Equatable {
    let protein: Double
    let carbs: Double
    let fat: Double

    /// `nil` when no macro provides any calories.
    init?(protein: Double, carbs: Double, fat: Double) {
        let calories = [protein * 4, carbs * 4, fat * 9].map { $0.isFinite ? max(0, $0) : 0 }
        let total = calories.reduce(0, +)
        guard total > 0, total.isFinite else { return nil }
        self.protein = calories[0] / total
        self.carbs = calories[1] / total
        self.fat = calories[2] / total
    }

    /// `amount` returns the grams for a nutrient code.
    init?(amount: (String) -> String?) {
        self.init(
            protein: NutritionMath.safeAmount(amount(NutrientCodes.proteinG)),
            carbs: NutritionMath.safeAmount(amount(NutrientCodes.carbsG)),
            fat: NutritionMath.safeAmount(amount(NutrientCodes.fatG)),
        )
    }

    /// Whole percents that always add up to 100.
    var percents: (protein: Int, carbs: Int, fat: Int) {
        let protein = Int((protein * 100).rounded())
        let carbs = min(100 - protein, Int((carbs * 100).rounded()))
        return (protein, carbs, 100 - protein - carbs)
    }
}

struct MacroDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}

/// The protein, carbs and fat split as one bar. It has no numbers of its own,
/// so assistive technology reads the legend beside it instead.
struct MacroSplitBar: View {
    private let shares: MacroShares?

    init(shares: MacroShares?) {
        self.shares = shares
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                if let shares {
                    macroColor(.protein).frame(width: proxy.size.width * shares.protein)
                    macroColor(.carbs).frame(width: proxy.size.width * shares.carbs)
                    macroColor(.fat).frame(width: proxy.size.width * shares.fat)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 24)
        .background(FamilyPalette.track)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

/// What a portion is made of: optionally its calories, how the macros split
/// them, and the grams of each macro. Every screen that shows a food's
/// nutrition uses this block.
struct MacroBreakdown: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let amount: (String) -> String?
    private let showsCalories: Bool
    private let identifierPrefix: String?

    init(
        showsCalories: Bool = false,
        identifierPrefix: String? = nil,
        amount: @escaping (String) -> String?,
    ) {
        self.showsCalories = showsCalories
        self.identifierPrefix = identifierPrefix
        self.amount = amount
    }

    init(summary: NutritionSummary) {
        self.init { code in
            switch code {
            case NutrientCodes.proteinG: summary.proteinG
            case NutrientCodes.carbsG: summary.carbsG
            case NutrientCodes.fatG: summary.fatG
            default: nil
            }
        }
    }

    var body: some View {
        let shares = MacroShares(amount: amount)
        let columns = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.m))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.s))
        VStack(alignment: .leading, spacing: Spacing.s) {
            if showsCalories {
                calories
            }
            MacroSplitBar(shares: shares)
            columns {
                macro(.protein, NutrientCodes.proteinG, String(localized: "diary.macro.protein"),
                      percent: shares?.percents.protein)
                macro(.carbs, NutrientCodes.carbsG, String(localized: "diary.macro.carbs"),
                      percent: shares?.percents.carbs)
                macro(.fat, NutrientCodes.fatG, String(localized: "diary.macro.fat"),
                      percent: shares?.percents.fat)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var calories: some View {
        let value = rounded(amount(NutrientCodes.energyKcal), scale: 0) ?? "—"
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            SecondaryNumeral(value)
                .accessibilityLabel("\(String(localized: "meals.nutrient.energy")), \(value) kcal")
                .accessibilityIdentifier(ifPresent: identifierPrefix.map { "\($0).energy" })
            Text(verbatim: "kcal")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func rounded(_ raw: String?, scale: Int) -> String? {
        guard let raw, let value = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite else { return nil }
        return DisplayNumberFormat.trimmedDecimal(Decimal(value), scale: scale)
    }

    private func macro(
        _ kind: DiaryMacroKind,
        _ code: String,
        _ name: String,
        percent: Int?,
    ) -> some View {
        let grams = rounded(amount(code), scale: 1).map { "\($0) g" } ?? "—"
        let share = percent.map { "\($0)%" }
        return VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(spacing: Spacing.xs) {
                MacroDot(color: macroColor(kind))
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
