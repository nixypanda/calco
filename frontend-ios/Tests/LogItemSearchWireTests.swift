@testable import CalCo
import XCTest

final class LogItemSearchWireTests: XCTestCase {
    private func decodePage(_ json: String) throws -> LogItemSearchPage {
        try JSONDecoder().decode(LogItemSearchPage.self, from: Data(json.utf8))
    }

    func testDecodesProductAndMealItems() throws {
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

        XCTAssertEqual(page.items.count, 2)

        guard case let .meal(meal, mealLastUsed) = page.items[0] else {
            return XCTFail("Expected a meal item, got \(page.items[0])")
        }
        XCTAssertEqual(meal.id, "meal-1")
        XCTAssertEqual(meal.name, "Chicken Rice Bowl")
        XCTAssertEqual(meal.componentCount, 4)
        XCTAssertEqual(meal.totalQuantity, NutritionQuantity(amount: "450", unit: "g"))
        XCTAssertEqual(meal.nutritionSummary?.energyKcal, "610")
        XCTAssertNil(mealLastUsed)

        guard case let .product(product, productLastUsed) = page.items[1] else {
            return XCTFail("Expected a product item, got \(page.items[1])")
        }
        XCTAssertEqual(product.id, "food-1")
        XCTAssertEqual(product.brand, "CalCo")
        XCTAssertEqual(productLastUsed?.date, LocalDiaryDate(year: 2026, month: 12, day: 15))
        XCTAssertEqual(productLastUsed?.quantity, NutritionQuantity(amount: "200", unit: "g"))
        XCTAssertNil(page.nextOffset)
    }

    func testUnknownItemTypeIsSkippedBetweenKnownItems() throws {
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

        XCTAssertEqual(page.items.count, 2)
        guard case let .product(product, _) = page.items[0] else {
            return XCTFail("Expected a product item, got \(page.items[0])")
        }
        XCTAssertEqual(product.id, "food-1")
        guard case let .meal(meal, _) = page.items[1] else {
            return XCTFail("Expected a meal item, got \(page.items[1])")
        }
        XCTAssertEqual(meal.id, "meal-1")
        XCTAssertEqual(page.nextOffset, 25)
    }

    func testDecodesMealWithNullNutritionSummaryAndTotalQuantity() throws {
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
            return XCTFail("Expected a meal item, got \(page.items[0])")
        }
        XCTAssertEqual(meal.id, "meal-2")
        XCTAssertNil(meal.nutritionSummary)
        XCTAssertNil(meal.totalQuantity)
        XCTAssertNil(lastUsed)
    }

    func testDecodesLastUsedOnHistoryItem() throws {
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
            return XCTFail("Expected a meal item, got \(page.items[0])")
        }
        XCTAssertEqual(
            lastUsed,
            LastUsed(
                date: LocalDiaryDate(year: 2026, month: 12, day: 15),
                quantity: NutritionQuantity(amount: "450", unit: "g"),
            ),
        )
    }

    func testDecodesNextOffsetWhenPresent() throws {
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

        XCTAssertEqual(page.nextOffset, 25)
    }

    func testMissingLastUsedAndNextOffsetDecodeAsNil() throws {
        let page = try decodePage("""
        { "items": [] }
        """)

        XCTAssertTrue(page.items.isEmpty)
        XCTAssertNil(page.nextOffset)
    }

    func testSearchScopeOptionRawValues() {
        XCTAssertEqual(SearchScopeOption.all.rawValue, "all")
        XCTAssertEqual(SearchScopeOption.history.rawValue, "history")
        XCTAssertEqual(SearchScopeOption.myFoods.rawValue, "my_foods")
        XCTAssertEqual(SearchScopeOption.myMeals.rawValue, "my_meals")
        XCTAssertEqual(SearchScopeOption.allCases, [.all, .history, .myFoods, .myMeals])
        XCTAssertEqual(SearchScopeOption.allCases.count, 4)
    }

    func testListItemIDsUseKindPrefix() {
        XCTAssertEqual(productItem.listID, "product:food-1")
        XCTAssertEqual(mealItem.listID, "meal:meal-1")
    }
}
