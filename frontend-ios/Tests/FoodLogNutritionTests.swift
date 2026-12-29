@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@Suite(.isolatedDependencies)
final class FoodLogNutritionTests {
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
        )?.first.flatMap { Double($0.amount) }
    }

    @Test func editedLogNutritionFollowsTheQuantity() {
        let cases: [(name: String, food: FoodDetail?, amount: String, unit: String, expected: Double?)] = [
            ("untouched keeps the saved figures", food, "150", "g", 300),
            ("the same amount spelled differently keeps them", food, "150.0", "g", 300),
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
                #expect(abs((actual ?? -1) - expected) <= 0.0001, Comment(rawValue: item.name))
            } else {
                #expect(actual == nil, Comment(rawValue: item.name))
            }
        }
    }

    @Test func aLogSavedAboveTheLimitStaysEditableUntilItsAmountChanges() {
        var state = FoodLogEntry.State(
            log: DiaryLog(
                id: "log-1", title: "Oats", calories: 5.2e22,
                quantity: NutritionQuantity(amount: "10000000000000000000000", unit: "g"),
            ),
            date: LocalDiaryDate(year: 2026, month: 9, day: 14),
            accountID: "account", sessionGeneration: 1,
        )
        state.notes = "typo"
        #expect(state.canSave)
        state.amount = "2000000"
        #expect(!state.canSave)
        #expect(state.validationMessage == LogFormValidationError.amountTooLarge.message)
    }

    @Test func quickAmountsOfferTheTwoUsualPortionsOrTheFoodsOwn() {
        func quantity(_ amount: String, _ unit: String) -> NutritionQuantity {
            NutritionQuantity(amount: amount, unit: unit)
        }
        let food = FoodDetail(
            id: "food-1", name: "Oats", nutrients: [],
            servings: [FoodServing(unit: "bowl", gramsPerUnit: "50")],
            allowedUnits: [FoodUnit(code: "g", name: "Gram"), FoodUnit(code: "bowl", name: "Bowl")],
        )
        let cases: [(name: String, history: [NutritionQuantity], expected: [NutritionQuantity])] = [
            ("keeps the ranking and stops at two",
             [quantity("80", "g"), quantity("1", "bowl"), quantity("50", "g")],
             [quantity("80", "g"), quantity("1", "bowl")]),
            ("skips a unit the food no longer has",
             [quantity("1", "cup"), quantity("80", "g")], [quantity("80", "g")]),
            ("shows equal portions once",
             [quantity("80", "g"), quantity("80.0", "g")], [quantity("80", "g")]),
            ("falls back to a serving", [], [quantity("1", "bowl")]),
        ]
        for item in cases {
            #expect(quickAmounts(food: food, history: item.history) == item.expected, Comment(rawValue: item.name))
        }
        #expect(quickAmounts(food: nil, history: [quantity("80", "g")]).isEmpty)
    }

    @Test @MainActor
    func editorPreviewUsesTheLoadedFoodOnceTheAmountChanges() async {
        let food = food
        let usual = NutritionQuantity(amount: "2", unit: "bowl")
        let (historyReady, releaseHistory) = AsyncStream<Void>.makeStream()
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
                lastUsed: { _, _, _, _ in
                    for await _ in historyReady {}
                    return RecentLogItem(
                        item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
                        lastUsedDate: LocalDiaryDate(year: 2026, month: 11, day: 16), mealSlot: nil,
                        quantity: usual, topQuantities: [QuantityLogUsage(quantity: usual, logCount: 3)],
                    )
                },
            )
        }
        await store.send(.task)
        await store.receive(.foodLoaded(context: state.requestContext, food: food)) { $0.food = food }
        releaseHistory.finish()
        await store.receive(.historyLoaded(context: state.requestContext, quantities: [usual])) {
            $0.history = [usual]
        }
        #expect(store.state.amount == "150")
        #expect(store.state.nutritionPreview?.first?.amount == "300.0")
        await store.send(.notesChanged("Late")) { $0.notes = "Late" }
        #expect(store.state.nutritionPreview?.first?.amount == "300.0")
        await store.send(.notesChanged("")) { $0.notes = "" }
        await store.send(.amountChanged("50")) { $0.amount = "50" }
        #expect(store.state.nutritionPreview?.first?.amount == "50.0")
        await store.send(.amountChanged("abc")) { $0.amount = "abc" }
        #expect(store.state.nutritionPreview == nil)
        await store.send(.quickAmountSelected(usual)) {
            $0.amount = "2"
            $0.unit = "bowl"
        }
        #expect(store.state.nutritionPreview?.first?.amount == "100.0")
    }

    @Test func decimalCommaIsSentAsAPoint() {
        let request = LogCreateLineRequest(draft: LogSubmissionDraft(
            item: .product(id: "food-1"),
            date: LocalDiaryDate(year: 2026, month: 12, day: 22),
            mealSlot: .lunch, amount: "1,5", unit: "bowl", notes: nil, timeZone: "UTC",
        ))
        #expect(request.quantity.amount == "1.5")
    }

    @Test func nutrientCodesReadAsNames() {
        #expect(logNutritionLabel(for: "VITAMIN_B12_UG") == "Vitamin B12")
        #expect(logNutritionLabel(for: "VITAMIN_C_MG") == "Vitamin C")
        #expect(logNutritionLabel(for: "SATURATED_FAT_G") == "Saturated fat")
        #expect(logNutritionLabel(for: "SODIUM_MG") == "Sodium")
    }
}
