@testable import CalCo
import Foundation

let searchDate = LocalDiaryDate(year: 2026, month: 11, day: 17)
let searchNextDate = LocalDiaryDate(year: 2026, month: 11, day: 18)

let productResult = FoodSearchResult(
    id: "food-1", source: "local", name: "Oats", brand: "CalCo", categories: ["Grains"],
)
let mealResult = MealSearchResult(
    id: "meal-1", name: "Chicken Rice Bowl", componentCount: 4,
    totalQuantity: NutritionQuantity(amount: "450", unit: "g"),
    nutritionSummary: NutritionSummary(
        energyKcal: "610", proteinG: "40", carbsG: "70", fatG: "12",
    ),
)
let lastUsedFixture = LastUsed(
    date: LocalDiaryDate(year: 2026, month: 12, day: 15),
    quantity: NutritionQuantity(amount: "200", unit: "g"),
)

let productItem = LogItemSearchResult.product(productResult, lastUsed: nil)
let mealItem = LogItemSearchResult.meal(mealResult, lastUsed: nil)
let historyProductItem = LogItemSearchResult.product(productResult, lastUsed: lastUsedFixture)

func searchPage(
    _ items: [LogItemSearchResult],
    nextOffset: Int? = nil,
) -> LogItemSearchPage {
    LogItemSearchPage(items: items, nextOffset: nextOffset)
}
