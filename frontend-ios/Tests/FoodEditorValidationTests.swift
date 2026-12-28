@testable import CalCo
import Foundation
import Testing

@MainActor
final class FoodEditorValidationTests {
    private let definitions = LibraryTestFixtures.definitions
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 19)

    private func serving(_ unit: String, _ grams: String) -> CustomFoodServingInput {
        CustomFoodServingInput(unit: unit, gramsPerUnit: grams)
    }

    private func formValues(
        name: String = "Millet",
        brand: String = "",
        unit: String = "g",
        amount: String = "100",
        energy: String = "350",
        protein: String = "10",
        carbs: String = "70",
        fat: String = "3",
    ) -> AdHocLogFormValues {
        AdHocLogFormValues(
            name: name,
            brand: brand,
            date: date,
            mealSlot: .lunch,
            amount: amount,
            unit: unit,
            notes: "",
            nutrientEditor: NutrientEditorState(
                definitions: definitions,
                initial: [
                    NutrientAmountValue(code: "ENERGY_KCAL", amount: energy, unit: "kcal"),
                    NutrientAmountValue(code: "PROTEIN_G", amount: protein, unit: "g"),
                    NutrientAmountValue(code: "CARBS_G", amount: carbs, unit: "g"),
                    NutrientAmountValue(code: "FAT_G", amount: fat, unit: "g"),
                ],
            ),
        )
    }

    private func customFoodValues(
        servings: [CustomFoodServingInput],
    ) -> CustomFoodFormValues {
        CustomFoodFormValues(
            name: "Millet",
            brand: "",
            categoriesText: "",
            defaultQuantity: "",
            defaultUnit: "",
            servings: servings,
            nutrientEditor: NutrientEditorState(
                definitions: definitions,
                initial: [
                    NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
                    NutrientAmountValue(code: "PROTEIN_G", amount: "10", unit: "g"),
                    NutrientAmountValue(code: "CARBS_G", amount: "70", unit: "g"),
                    NutrientAmountValue(code: "FAT_G", amount: "3", unit: "g"),
                ],
            ),
        )
    }

    @Test func servingValidatorSkipsBlankRowsTrimsUnitsAndRoundsGrams() throws {
        let inputs = [
            serving(" ", " "),
            serving("", ""),
            serving(" slice ", " 25.1234564 "),
            serving("cup", "50,125"),
        ]
        let locale = Locale(identifier: "en_US_POSIX")
        let expected = try [
            CustomFoodServingWrite(
                unit: "slice",
                gramsPerUnit: #require(Decimal(string: "25.123456", locale: locale)),
            ),
            CustomFoodServingWrite(
                unit: "cup",
                gramsPerUnit: #require(Decimal(string: "50.125", locale: locale)),
            ),
        ]
        let result = CustomFoodServingValidator.validate(inputs)
        #expect(result == .success(expected))
        guard case let .success(writes) = result else {
            Issue.record("Expected serving validation to succeed.")
            return
        }
        #expect(writes.map(\.unit) == ["slice", "cup"])
        #expect(
            try writes.map(\.gramsPerUnit) ==
                [
                    #require(Decimal(string: "25.123456", locale: locale)),
                    #require(Decimal(string: "50.125", locale: locale)),
                ],
        )
    }

    @Test func servingValidatorRequiresUnitWhenGramsArePresent() {
        #expect(
            CustomFoodServingValidator.validate([serving(" ", "50")]) ==
                .failure(.unitRequired),
        )
        #expect(
            CustomFoodServingValidator.validate([serving("", " 0.5 ")]) ==
                .failure(.unitRequired),
        )
    }

    @Test func servingValidatorRejectsDuplicateUnitsAfterTrimming() {
        #expect(
            CustomFoodServingValidator.validate([serving("cup", "50"), serving(" cup ", "60")]) ==
                .failure(.unitDuplicate(unit: "cup")),
        )
    }

    @Test func servingValidatorRejectsInvalidAndNonPositiveGrams() {
        for grams in ["abc", "", "0", "0.0", "-1", "1.2.3"] {
            #expect(
                CustomFoodServingValidator.validate([serving("slice", grams)]) ==
                    .failure(.gramsInvalid(unit: "slice")),
                "Expected invalid grams for \(grams)",
            )
        }
    }

    @Test func servingValidatorAcceptsEmptyAndAllBlankRows() {
        #expect(CustomFoodServingValidator.validate([]) == .success([]))
        #expect(
            CustomFoodServingValidator.validate([serving("", ""), serving(" ", " ")]) ==
                .success([]),
        )
    }

    @Test func customFoodFormValuesValidateMapsSharedServingErrors() {
        let duplicate = customFoodValues(servings: [serving("cup", "50"), serving(" cup ", "60")])
        let duplicateResult = duplicate.validate()
        #expect(duplicateResult == .failure(.servingUnitDuplicate(unit: "cup")))
        #expect(
            duplicate.errorMessage(.servingUnitDuplicate(unit: "cup"), definitions: definitions) ==
                "The serving unit \"cup\" is already in use.",
        )

        let blankUnit = customFoodValues(servings: [serving(" ", "50")])
        #expect(blankUnit.validate() == .failure(.servingUnitRequired))
        #expect(
            blankUnit.errorMessage(.servingUnitRequired, definitions: definitions) ==
                "Choose a serving unit.",
        )

        let invalidGrams = customFoodValues(servings: [serving("slice", "abc")])
        #expect(invalidGrams.validate() == .failure(.servingGramsInvalid(unit: "slice")))
        #expect(
            invalidGrams.errorMessage(.servingGramsInvalid(unit: "slice"), definitions: definitions) ==
                "Enter a valid gram weight for slice.",
        )
    }

    @Test func adHocLogFormValuesMakeCustomFoodWriteRequestCategoriesAndServings() {
        // 1. Gram unit with categories, no supplied servings.
        let categories = formValues(name: " Millet ", brand: " ")
        let categoriesResult = categories.makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: " Grain, grain, ,Dairy , GRAIN ",
            servings: [],
        )
        #expect(
            categoriesResult ==
                .success(CustomFoodWriteRequest(
                    name: "Millet",
                    brand: nil,
                    categories: ["grain", "dairy"],
                    defaultQuantity: 100,
                    defaultUnit: "g",
                    nutrients: [
                        CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 350),
                        CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 10),
                        CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 70),
                        CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 3),
                    ],
                    servings: [],
                )),
        )

        // 2. Non-gram unit with no supplied servings derives one serving.
        let derived = formValues(
            unit: "cup", amount: "2", energy: "300", protein: "30", carbs: "60", fat: "6",
        )
        let derivedResult = derived.makeCustomFoodWriteRequest(
            portionWeightText: "300",
            categoriesText: "",
            servings: [],
        )
        #expect(
            derivedResult ==
                .success(CustomFoodWriteRequest(
                    name: "Millet",
                    brand: nil,
                    categories: [],
                    defaultQuantity: 2,
                    defaultUnit: "cup",
                    nutrients: [
                        CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 100),
                        CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 10),
                        CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 20),
                        CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 2),
                    ],
                    servings: [CustomFoodServingWrite(unit: "cup", gramsPerUnit: 150)],
                )),
        )

        // 3. Supplied servings skip blank rows on a gram log.
        let supplied = formValues()
        let suppliedResult = supplied.makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: "",
            servings: [serving("slice", "25"), serving("", ""), serving("cup", "240")],
        )
        guard case let .success(suppliedRequest) = suppliedResult else {
            Issue.record("Expected supplied servings to validate: \(suppliedResult)")
            return
        }
        #expect(
            suppliedRequest.servings ==
                [
                    CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25),
                    CustomFoodServingWrite(unit: "cup", gramsPerUnit: 240),
                ],
        )
        #expect(suppliedRequest.categories == [])
        #expect(suppliedRequest.defaultQuantity == 100)
        #expect(suppliedRequest.defaultUnit == "g")
        #expect(
            suppliedRequest.nutrients ==
                [
                    CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 350),
                    CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 10),
                    CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 70),
                    CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 3),
                ],
        )

        // 4. Non-gram unit appends its derived serving after supplied ones.
        let mixed = formValues(
            unit: "cup", amount: "2", energy: "300", protein: "30", carbs: "60", fat: "6",
        )
        let mixedResult = mixed.makeCustomFoodWriteRequest(
            portionWeightText: "300",
            categoriesText: "Grain",
            servings: [serving("slice", "25")],
        )
        guard case let .success(mixedRequest) = mixedResult else {
            Issue.record("Expected mixed servings to validate: \(mixedResult)")
            return
        }
        #expect(mixedRequest.categories == ["grain"])
        #expect(
            mixedRequest.servings ==
                [
                    CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25),
                    CustomFoodServingWrite(unit: "cup", gramsPerUnit: 150),
                ],
        )

        // 5. A supplied serving for the logged unit wins over the derived one.
        let suppliedLoggedUnit = formValues(
            unit: "cup", amount: "2", energy: "300", protein: "30", carbs: "60", fat: "6",
        )
        let suppliedLoggedResult = suppliedLoggedUnit.makeCustomFoodWriteRequest(
            portionWeightText: "300",
            categoriesText: "Grain",
            servings: [serving("cup", "120")],
        )
        guard case let .success(suppliedLoggedRequest) = suppliedLoggedResult else {
            Issue.record("Expected supplied logged-unit serving to validate: \(suppliedLoggedResult)")
            return
        }
        #expect(
            suppliedLoggedRequest.servings ==
                [CustomFoodServingWrite(unit: "cup", gramsPerUnit: 120)],
        )

        // 6. Serving validation errors and messages.
        let errorCases: [([CustomFoodServingInput], AdHocLogFormError, String)] = [
            ([serving(" ", "50")], .servingUnitRequired, "Choose a serving unit."),
            (
                [serving("cup", "50"), serving(" cup ", "60")],
                .servingUnitDuplicate(unit: "cup"),
                "The serving unit \"cup\" is already in use.",
            ),
            (
                [serving("slice", "abc")],
                .servingGramsInvalid(unit: "slice"),
                "Enter a valid gram weight for slice.",
            ),
            (
                [serving("slice", "")],
                .servingGramsInvalid(unit: "slice"),
                "Enter a valid gram weight for slice.",
            ),
            (
                [serving("slice", "0")],
                .servingGramsInvalid(unit: "slice"),
                "Enter a valid gram weight for slice.",
            ),
            (
                [serving("slice", "-1")],
                .servingGramsInvalid(unit: "slice"),
                "Enter a valid gram weight for slice.",
            ),
        ]
        for (inputs, expectedError, expectedMessage) in errorCases {
            let result = formValues().makeCustomFoodWriteRequest(
                portionWeightText: "",
                categoriesText: "",
                servings: inputs,
            )
            #expect(result == .failure(expectedError))
            #expect(
                expectedError.message(definitions: definitions) ==
                    expectedMessage,
            )
        }

        // 7. Non-gram unit without a portion weight keeps the existing error.
        let missingWeight = formValues(unit: "cup", amount: "2")
        let missingWeightResult = missingWeight.makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: "",
            servings: [],
        )
        #expect(missingWeightResult == .failure(.portionWeightRequired))
        #expect(
            AdHocLogFormError.portionWeightRequired.message(definitions: definitions) ==
                "Enter the portion weight for the amount you are saving.",
        )

        // 8. Existing name and unit validation precedence is preserved.
        #expect(
            formValues(name: " ").makeCustomFoodWriteRequest(
                portionWeightText: "", categoriesText: "", servings: [],
            ) ==
                .failure(.nameRequired),
        )
        #expect(
            formValues(unit: "").makeCustomFoodWriteRequest(
                portionWeightText: "", categoriesText: "", servings: [],
            ) ==
                .failure(.unitRequired),
        )
    }

    @Test func adHocWriteRequestRejectsQuantityThatRoundsToZeroDefault() {
        // `quantity > 0` passes before rounding, but the backend rejects a
        // default quantity of zero.
        let result = formValues(amount: "0.0000001").makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: "",
            servings: [],
        )
        #expect(result == .failure(.quantityInvalid))
    }

    @Test func adHocWriteRequestRejectsDerivedPer100gAboveTheLimit() {
        // A tiny portion weight inflates the per-100 g value past the limit.
        let over = formValues(unit: "cup", amount: "1", energy: "100000").makeCustomFoodWriteRequest(
            portionWeightText: "0.001", categoriesText: "", servings: [],
        )
        #expect(over == .failure(.nutrients(.amountTooLarge(code: "ENERGY_KCAL"))))
        // One cup would weigh 2,000,000 g.
        let heavyCup = formValues(unit: "cup", amount: "0.5").makeCustomFoodWriteRequest(
            portionWeightText: "1000000", categoriesText: "", servings: [],
        )
        #expect(heavyCup == .failure(.portionWeightTooLarge))
    }

    @Test func formsAcceptAmountsAtTheLimitAndRejectThemAboveIt() {
        func adHocError(_ values: AdHocLogFormValues) -> AdHocLogFormError? {
            guard case let .failure(error) = values.validate(timeZone: "UTC") else { return nil }
            return error
        }
        #expect(adHocError(formValues(amount: "1000000", energy: "1000000000")) == nil)
        #expect(adHocError(formValues(amount: "1000001")) == .quantityTooLarge)
        #expect(adHocError(formValues(energy: "1000000001")) == .nutrients(.amountTooLarge(code: "ENERGY_KCAL")))

        func foodError(quantity: String, grams: String) -> CustomFoodFormError? {
            var values = CustomFoodFormValues(nutrientEditor: formValues().nutrientEditor)
            values.name = "Millet"
            values.defaultQuantity = quantity
            values.defaultUnit = "g"
            values.servings = [serving("cup", grams)]
            guard case let .failure(error) = values.validate() else { return nil }
            return error
        }
        #expect(foodError(quantity: "1000000", grams: "1000000") == nil)
        #expect(foodError(quantity: "1000001", grams: "1") == .defaultAmountTooLarge)
        #expect(foodError(quantity: "1", grams: "1000001") == .servingGramsTooLarge(unit: "cup"))
    }

    @Test func aFoodSavedAboveTheLimitsKeepsItsAmountsUntilTheyChange() {
        var saved = CustomFoodFormValues(nutrientEditor: formValues(energy: "2000000000").nutrientEditor)
        saved.name = "Millet"
        saved.defaultQuantity = "2000000"
        saved.defaultUnit = "g"
        saved.servings = [serving("cup", "2000000")]
        func error(_ change: (inout CustomFoodFormValues) -> Void) -> CustomFoodFormError? {
            var values = saved
            change(&values)
            guard case let .failure(error) = values.validate(saved: saved) else { return nil }
            return error
        }
        #expect(error { $0.name = "Renamed" } == nil)
        #expect(error { $0.nutrientEditor.setAmount("2000000001", for: "ENERGY_KCAL") }
            == .nutrients(.amountTooLarge(code: "ENERGY_KCAL")))
        #expect(error { $0.servings = [self.serving("cup", "2000001")] } == .servingGramsTooLarge(unit: "cup"))
        #expect(error { $0.defaultQuantity = "2000001" } == .defaultAmountTooLarge)
    }
}
