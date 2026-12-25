import SwiftUI

/// Nutrition for the quantity being logged or edited: calories and macros
/// first, then every other nutrient the food has.
struct FoodLogNutrition: View {
    let nutrients: [NutrientAmount]
    let identifierPrefix: String
    let tableIdentifier: String

    private static let summarised: Set<String> = [
        NutrientCodes.energyKcal, NutrientCodes.proteinG, NutrientCodes.carbsG, NutrientCodes.fatG,
    ]

    var body: some View {
        if let summary = makeLogNutritionSummary(from: nutrients) {
            Section {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    MacroSplitBar { code in
                        nutrients.first { $0.code.caseInsensitiveCompare(code) == .orderedSame }?.amount
                    }
                    MacroSummary(
                        items: [
                            (label: String(localized: "meals.nutrient.energy"),
                             value: "\(summary.energyDisplay) kcal", color: nil),
                            (label: String(localized: "meals.nutrient.protein"),
                             value: "\(summary.proteinDisplay) g", color: macroColor(.protein)),
                            (label: String(localized: "meals.nutrient.carbs"),
                             value: "\(summary.carbsDisplay) g", color: macroColor(.carbs)),
                            (label: String(localized: "meals.nutrient.fat"),
                             value: "\(summary.fatDisplay) g", color: macroColor(.fat)),
                        ],
                        identifierPrefix: identifierPrefix,
                        identifierSuffixes: ["energy", "protein", "carbs", "fat"],
                    )
                }
                if !otherRows.isEmpty {
                    NutritionTable(rows: otherRows, accessibilityScope: tableIdentifier)
                }
            } header: {
                Text(String(localized: "foodDetail.nutritionPreview"))
            }
            .listRowBackground(FamilyPalette.card)
        }
    }

    private var otherRows: [NutritionTableRow] {
        nutrients
            .filter { !Self.summarised.contains($0.code.uppercased()) }
            .map {
                NutritionTableRow(
                    id: $0.code,
                    name: logNutritionLabel(for: $0.code),
                    amount: $0.amount,
                    unit: $0.unit,
                )
            }
    }
}
