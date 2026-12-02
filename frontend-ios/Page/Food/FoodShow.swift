import SwiftUI

struct FoodShow: View {
    let food: FoodDetail
    let preview: [NutrientAmount]?
    let lookupNote: String?

    var body: some View {
        Form {
            Section {
                Text(food.name)
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("foodDetail.name")
                if let brand = food.brand, !brand.isEmpty {
                    Text(brand)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("foodDetail.brand")
                }
            }
            .accessibilityIdentifier("foodDetail.header")

            if let lookupNote {
                Section {
                    Notice(
                        message: lookupNote,
                        tone: .info,
                        messageIdentifier: "foodDetail.lookupNote",
                    )
                }
            }

            if !food.servings.isEmpty {
                Section {
                    ForEach(Array(food.servings.enumerated()), id: \.offset) { _, serving in
                        LabeledContent(
                            serving.unit,
                            value: "\(serving.gramsPerUnit) g",
                        )
                    }
                } header: {
                    Text(String(localized: "foodDetail.servings"))
                }
                .accessibilityIdentifier("foodDetail.servings")
            }

            let nutrients = preview ?? food.nutrients.map {
                NutrientAmount(code: $0.code, amount: $0.amountPer100g, unit: $0.unit)
            }
            if !nutrients.isEmpty {
                Section {
                    NutritionTable(rows: nutrients.map {
                        NutritionTableRow(
                            id: $0.code,
                            name: logNutritionLabel(for: $0.code),
                            amount: $0.amount,
                            unit: $0.unit,
                        )
                    })
                } header: {
                    let title = preview == nil
                        ? String(localized: "foodDetail.nutrition.per100g")
                        : String(localized: "foodDetail.nutritionPreview")
                    Text(title)
                }
                .accessibilityIdentifier("foodDetail.nutritionPreview")
            }
        }
        .navigationTitle(food.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
