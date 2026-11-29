// Shared fixtures for Library feature tests.

@testable import CalCo
import Foundation

enum LibraryTestFixtures {
    static let definitions: [NutrientDefinition] = [
        NutrientDefinition(code: "ENERGY_KCAL", name: "Energy", unit: "kcal", category: "energy"),
        NutrientDefinition(code: "PROTEIN_G", name: "Protein", unit: "g", category: "macro"),
        NutrientDefinition(code: "CARBS_G", name: "Carbohydrates", unit: "g", category: "macro"),
        NutrientDefinition(code: "FAT_G", name: "Fat", unit: "g", category: "macro"),
        NutrientDefinition(code: "FIBER_G", name: "Fiber", unit: "g", category: "macro"),
    ]

    static func food(
        id: String,
        name: String = "Oats",
        brand: String? = nil,
        categories: [String] = [],
        energy: String = "100",
        protein: String = "4",
        carbs: String = "10",
        fat: String = "2",
    ) -> CustomFood {
        CustomFood(
            id: id,
            name: name,
            brand: brand,
            categories: categories,
            defaultQuantity: "100",
            defaultUnit: "g",
            nutrients: [
                CustomFoodNutrient(code: "ENERGY_KCAL", amountPer100g: energy, unit: "kcal"),
                CustomFoodNutrient(code: "PROTEIN_G", amountPer100g: protein, unit: "g"),
                CustomFoodNutrient(code: "CARBS_G", amountPer100g: carbs, unit: "g"),
                CustomFoodNutrient(code: "FAT_G", amountPer100g: fat, unit: "g"),
            ],
        )
    }
}
