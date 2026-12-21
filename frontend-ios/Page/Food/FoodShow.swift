import SwiftUI

struct FoodShow: View {
    let food: FoodDetail
    let preview: [NutrientAmount]?
    let lookupNote: String?

    var body: some View {
        let nutrients = preview ?? food.nutrients.map {
            NutrientAmount(code: $0.code, amount: $0.amountPer100g, unit: $0.unit)
        }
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
            .listRowBackground(FamilyPalette.card)
            .accessibilityIdentifier("foodDetail.header")

            if let energy = nutrients.first(where: { $0.code == NutrientCodes.energyKcal }) {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        SecondaryNumeral(DisplayNumberFormat.decimal(energy.amount))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(energy.unit)
                                .font(.subheadline.weight(.medium))
                            Text(String(localized: "foodDetail.nutrition.per100g"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("foodDetail.energy")
                }
                .listRowBackground(FamilyPalette.card)
            }

            if let lookupNote {
                Section {
                    Notice(
                        message: lookupNote,
                        tone: .info,
                        messageIdentifier: "foodDetail.lookupNote",
                    )
                }
                .listRowBackground(FamilyPalette.card)
            }

            if !food.servings.isEmpty {
                Section {
                    ForEach(Array(food.servings.enumerated()), id: \.offset) { _, serving in
                        LabeledContent {
                            Text("\(DisplayNumberFormat.decimal(serving.gramsPerUnit)) g")
                                .numeral(.body)
                        } label: {
                            Text(serving.unit)
                        }
                    }
                } header: {
                    Text(String(localized: "foodDetail.servings"))
                }
                .listRowBackground(FamilyPalette.card)
                .accessibilityIdentifier("foodDetail.servings")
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
                .listRowBackground(FamilyPalette.card)
                .accessibilityIdentifier("foodDetail.nutritionPreview")
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
    }
}
