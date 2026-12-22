@testable import CalCo
import Foundation
import Testing

final class LogItemSearchWireTests {
    private func decodePage(_ json: String) throws -> LogItemSearchPage {
        try JSONDecoder().decode(LogItemSearchPage.self, from: Data(json.utf8))
    }

    @Test func decodesProductAndMealItems() throws {
        let page = try decodePage("""
        {
          "items": [
            { "type": "meal",
              "meal": { "id": "meal-1", "name": "Chicken Rice Bowl", "component_count": 4,
                        "total_quantity": { "amount": "450", "unit": "g" },
                        "nutrition_summary": { "energy_kcal": "610", "protein_g": "40",
                                               "carbs_g": "70", "fat_g": "12" } },
              "last_used": null },
            { "type": "product",
              "product": { "id": "food-1", "source": "local", "source_id": null, "barcode": null,
                           "name": "Oats", "brand": "CalCo", "categories": ["Grains"],
                           "nutrition_summary": { "per_100g": { "energy_kcal": "380",
                                                                "protein_g": "13",
                                                                "carbs_g": "67",
                                                                "fat_g": "7" } },
                           "created_at": "2026-11-01T10:00:00Z", "updated_at": "2026-11-01T10:00:00Z" },
              "last_used": { "log_date": "2026-12-15", "quantity": { "amount": "200", "unit": "g" } } }
          ],
          "next_offset": null
        }
        """)

        #expect(page.items.count == 2)

        guard case let .meal(meal, mealLastUsed) = page.items[0] else {
            Issue.record("Expected a meal item, got \(page.items[0])")
            return
        }
        #expect(meal.id == "meal-1")
        #expect(meal.name == "Chicken Rice Bowl")
        #expect(meal.componentCount == 4)
        #expect(meal.totalQuantity == NutritionQuantity(amount: "450", unit: "g"))
        #expect(meal.nutritionSummary?.energyKcal == "610")
        #expect(mealLastUsed == nil)

        guard case let .product(product, productLastUsed) = page.items[1] else {
            Issue.record("Expected a product item, got \(page.items[1])")
            return
        }
        #expect(product.id == "food-1")
        #expect(product.brand == "CalCo")
        #expect(productLastUsed?.date == LocalDiaryDate(year: 2026, month: 12, day: 15))
        #expect(productLastUsed?.quantity == NutritionQuantity(amount: "200", unit: "g"))
        #expect(page.nextOffset == nil)
    }

    @Test func unknownItemTypeIsSkippedBetweenKnownItems() throws {
        let page = try decodePage("""
        {
          "items": [
            { "type": "product",
              "product": { "id": "food-1", "source": "local", "source_id": null, "barcode": null,
                           "name": "Oats", "brand": "CalCo", "categories": [],
                           "nutrition_summary": { "per_100g": {} } },
              "last_used": null },
            { "type": "recipe", "recipe": { "id": "recipe-1", "name": "Future Bowl" } },
            { "type": "meal",
              "meal": { "id": "meal-1", "name": "Chicken Rice Bowl", "component_count": 4,
                        "total_quantity": null, "nutrition_summary": null },
              "last_used": null }
          ],
          "next_offset": 25
        }
        """)

        #expect(page.items.count == 2)
        guard case let .product(product, _) = page.items[0] else {
            Issue.record("Expected a product item, got \(page.items[0])")
            return
        }
        #expect(product.id == "food-1")
        guard case let .meal(meal, _) = page.items[1] else {
            Issue.record("Expected a meal item, got \(page.items[1])")
            return
        }
        #expect(meal.id == "meal-1")
        #expect(page.nextOffset == 25)
    }

    @Test func decodesMealWithNullNutritionSummaryAndTotalQuantity() throws {
        let page = try decodePage("""
        { "items": [
            { "type": "meal",
              "meal": { "id": "meal-2", "name": "Mystery Bowl", "component_count": 1,
                        "total_quantity": null, "nutrition_summary": null },
              "last_used": null }
          ],
          "next_offset": null }
        """)

        guard case let .meal(meal, lastUsed) = page.items[0] else {
            Issue.record("Expected a meal item, got \(page.items[0])")
            return
        }
        #expect(meal.id == "meal-2")
        #expect(meal.nutritionSummary == nil)
        #expect(meal.totalQuantity == nil)
        #expect(lastUsed == nil)
    }

    @Test func decodesLastUsedOnHistoryItem() throws {
        let page = try decodePage("""
        { "items": [
            { "type": "meal",
              "meal": { "id": "meal-1", "name": "Chicken Rice Bowl", "component_count": 4,
                        "total_quantity": null, "nutrition_summary": null },
              "last_used": { "log_date": "2026-12-15", "quantity": { "amount": "450", "unit": "g" } } }
          ],
          "next_offset": null }
        """)

        guard case let .meal(_, lastUsed) = page.items[0] else {
            Issue.record("Expected a meal item, got \(page.items[0])")
            return
        }
        #expect(
            lastUsed ==
                LastUsed(
                    date: LocalDiaryDate(year: 2026, month: 12, day: 15),
                    quantity: NutritionQuantity(amount: "450", unit: "g"),
                ),
        )
    }

    @Test func decodesNextOffsetWhenPresent() throws {
        let page = try decodePage("""
        { "items": [
            { "type": "product",
              "product": { "id": "food-1", "source": "local", "source_id": null, "barcode": null,
                           "name": "Oats", "brand": "CalCo", "categories": [],
                           "nutrition_summary": { "per_100g": {} } },
              "last_used": null }
          ],
          "next_offset": 25 }
        """)

        #expect(page.nextOffset == 25)
    }

    @Test func missingLastUsedAndNextOffsetDecodeAsNil() throws {
        let page = try decodePage("""
        { "items": [] }
        """)

        #expect(page.items.isEmpty)
        #expect(page.nextOffset == nil)
    }

    @Test func searchScopeOptionRawValues() {
        #expect(SearchScopeOption.all.rawValue == "all")
        #expect(SearchScopeOption.history.rawValue == "history")
        #expect(SearchScopeOption.myFoods.rawValue == "my_foods")
        #expect(SearchScopeOption.myMeals.rawValue == "my_meals")
        #expect(SearchScopeOption.allCases == [.all, .history, .myFoods, .myMeals])
        #expect(SearchScopeOption.allCases.count == 4)
    }

    @Test func listItemIDsUseKindPrefix() {
        #expect(productItem.listID == "product:food-1")
        #expect(mealItem.listID == "meal:meal-1")
    }
}
