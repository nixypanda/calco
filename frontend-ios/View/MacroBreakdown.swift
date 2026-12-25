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

    /// `amount` returns the grams for a nutrient code.
    init(amount: (String) -> String?) {
        shares = MacroShares(
            protein: NutritionMath.safeAmount(amount(NutrientCodes.proteinG)),
            carbs: NutritionMath.safeAmount(amount(NutrientCodes.carbsG)),
            fat: NutritionMath.safeAmount(amount(NutrientCodes.fatG)),
        )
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

/// The macro split bar with its legend in grams.
struct MacroBreakdown: View {
    private let amount: (String) -> String?

    init(amount: @escaping (String) -> String?) {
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
        VStack(alignment: .leading, spacing: Spacing.m) {
            MacroSplitBar(amount: amount)
            MacroSummary(items: [
                (label: String(localized: "meals.nutrient.protein"),
                 value: grams(NutrientCodes.proteinG), color: macroColor(.protein)),
                (label: String(localized: "meals.nutrient.carbs"),
                 value: grams(NutrientCodes.carbsG), color: macroColor(.carbs)),
                (label: String(localized: "meals.nutrient.fat"),
                 value: grams(NutrientCodes.fatG), color: macroColor(.fat)),
            ])
        }
        .accessibilityElement(children: .contain)
    }

    private func grams(_ code: String) -> String {
        amount(code).map { "\(DisplayNumberFormat.decimal($0)) g" } ?? "—"
    }
}
