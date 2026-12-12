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

    static func food(id: String, name: String = "Oats") -> CustomFood {
        CustomFood(
            id: id,
            name: name,
            brand: nil,
            categories: [],
            defaultQuantity: "100",
            defaultUnit: "g",
            nutrients: [
                CustomFoodNutrient(code: "ENERGY_KCAL", amountPer100g: "100", unit: "kcal"),
                CustomFoodNutrient(code: "PROTEIN_G", amountPer100g: "4", unit: "g"),
                CustomFoodNutrient(code: "CARBS_G", amountPer100g: "10", unit: "g"),
                CustomFoodNutrient(code: "FAT_G", amountPer100g: "2", unit: "g"),
            ],
        )
    }
}
