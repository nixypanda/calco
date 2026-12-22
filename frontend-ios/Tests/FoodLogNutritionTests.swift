@testable import CalCo
import ComposableArchitecture
import XCTest

final class FoodLogNutritionTests: XCTestCase {
    private let saved = (
        quantity: NutritionQuantity(amount: "150", unit: "g"),
        nutrients: [NutrientAmountValue(code: "ENERGY_KCAL", amount: "300", unit: "kcal")],
    )
    /// Edited since the log was saved: 200 kcal per 100 g then, 100 now.
    private let food = FoodDetail(
        id: "food-1", name: "Oats",
        nutrients: [FoodNutrient(code: "ENERGY_KCAL", amountPer100g: "100", unit: "kcal")],
        servings: [FoodServing(unit: "bowl", gramsPerUnit: "50")],
    )

    private func energy(food: FoodDetail?, amount: String, unit: String) -> Double? {
        makeEditedLogNutrition(
            saved: saved, food: food, amount: amount, unit: unit,
            isEdited: amount != saved.quantity.amount || unit != saved.quantity.unit,
        )?.first.flatMap { Double($0.amount) }
    }

    func testEditedLogNutritionFollowsTheQuantity() {
        let cases: [(name: String, food: FoodDetail?, amount: String, unit: String, expected: Double?)] = [
            ("untouched keeps the saved figures", food, "150", "g", 300),
            ("changed amount uses the current food", food, "200", "g", 200),
            ("serving unit uses its weight", food, "3", "bowl", 150),
            ("kilograms convert", food, "1", "kg", 1000),
            ("a decimal comma is a decimal", food, "1,5", "bowl", 75),
            ("without the food the saved figures scale", nil, "75", "g", 150),
            ("without the food another mass unit converts", nil, "0.3", "kg", 600),
            ("without the food another unit is unknown", nil, "3", "bowl", nil),
            ("a unit the food has no weight for is unknown", food, "3", "ml", nil),
            ("zero is not a portion", food, "0", "g", nil),
            ("unfinished input is not a portion", food, "", "g", nil),
        ]
        for item in cases {
            let actual = energy(food: item.food, amount: item.amount, unit: item.unit)
            if let expected = item.expected {
                XCTAssertEqual(actual ?? -1, expected, accuracy: 0.0001, item.name)
            } else {
                XCTAssertNil(actual, item.name)
            }
        }
    }

    @MainActor
    func testEditorPreviewUsesTheLoadedFoodOnceTheAmountChanges() async {
        let food = food
        let state = FoodLogEntry.State(
            log: DiaryLog(
                id: "log-1", title: "Oats", quantity: saved.quantity,
                itemReference: ItemReference(itemType: .product, id: food.id),
                nutrients: saved.nutrients,
            ),
            date: LocalDiaryDate(year: 2026, month: 11, day: 17), accountID: "acct-1",
            sessionGeneration: 1,
        )
        let store = TestStore(initialState: state) { FoodLogEntry() } withDependencies: {
            $0.logEditorClient = .init(
                fetchUnits: { _ in [] },
                updateLog: { _, _, _ in throw DiaryServiceError.unknown },
                deleteLog: { _, _ in },
                fetchFood: { _, _ in food },
            )
        }
        await store.send(.task)
        await store.receive(.foodLoaded(context: state.requestContext, food: food)) { $0.food = food }
        XCTAssertEqual(store.state.nutritionPreview?.first?.amount, "300.0")
        await store.send(.notesChanged("Late")) { $0.notes = "Late" }
        XCTAssertEqual(store.state.nutritionPreview?.first?.amount, "150.0")
        await store.send(.notesChanged("")) { $0.notes = "" }
        await store.send(.amountChanged("50")) { $0.amount = "50" }
        XCTAssertEqual(store.state.nutritionPreview?.first?.amount, "50.0")
        await store.send(.amountChanged("abc")) { $0.amount = "abc" }
        XCTAssertNil(store.state.nutritionPreview)
    }

    func testDecimalCommaIsSentAsAPoint() {
        let request = LogCreateLineRequest(draft: LogSubmissionDraft(
            item: .product(id: "food-1"),
            date: LocalDiaryDate(year: 2026, month: 12, day: 22),
            mealSlot: .lunch, amount: "1,5", unit: "bowl", notes: nil, timeZone: "UTC",
        ))
        XCTAssertEqual(request.quantity.amount, "1.5")
    }

    func testNutrientCodesReadAsNames() {
        XCTAssertEqual(logNutritionLabel(for: "VITAMIN_B12_UG"), "Vitamin B12")
        XCTAssertEqual(logNutritionLabel(for: "VITAMIN_C_MG"), "Vitamin C")
        XCTAssertEqual(logNutritionLabel(for: "SATURATED_FAT_G"), "Saturated fat")
        XCTAssertEqual(logNutritionLabel(for: "SODIUM_MG"), "Sodium")
    }
}
