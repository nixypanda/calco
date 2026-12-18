@testable import CalCo
import XCTest

@MainActor
final class FoodEditorValidationTests: XCTestCase {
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

    func testServingValidatorSkipsBlankRowsTrimsUnitsAndRoundsGrams() throws {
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
                gramsPerUnit: XCTUnwrap(Decimal(string: "25.123456", locale: locale)),
            ),
            CustomFoodServingWrite(
                unit: "cup",
                gramsPerUnit: XCTUnwrap(Decimal(string: "50.125", locale: locale)),
            ),
        ]
        let result = CustomFoodServingValidator.validate(inputs)
        XCTAssertEqual(result, .success(expected))
        guard case let .success(writes) = result else {
            XCTFail("Expected serving validation to succeed.")
            return
        }
        XCTAssertEqual(writes.map(\.unit), ["slice", "cup"])
        XCTAssertEqual(
            writes.map(\.gramsPerUnit),
            try [
                XCTUnwrap(Decimal(string: "25.123456", locale: locale)),
                XCTUnwrap(Decimal(string: "50.125", locale: locale)),
            ],
        )
    }

    func testServingValidatorRequiresUnitWhenGramsArePresent() {
        XCTAssertEqual(
            CustomFoodServingValidator.validate([serving(" ", "50")]),
            .failure(.unitRequired),
        )
        XCTAssertEqual(
            CustomFoodServingValidator.validate([serving("", " 0.5 ")]),
            .failure(.unitRequired),
        )
    }

    func testServingValidatorRejectsDuplicateUnitsAfterTrimming() {
        XCTAssertEqual(
            CustomFoodServingValidator.validate([serving("cup", "50"), serving(" cup ", "60")]),
            .failure(.unitDuplicate(unit: "cup")),
        )
    }

    func testServingValidatorRejectsInvalidAndNonPositiveGrams() {
        for grams in ["abc", "", "0", "0.0", "-1", "1.2.3"] {
            XCTAssertEqual(
                CustomFoodServingValidator.validate([serving("slice", grams)]),
                .failure(.gramsInvalid(unit: "slice")),
                "Expected invalid grams for \(grams)",
            )
        }
    }

    func testServingValidatorAcceptsEmptyAndAllBlankRows() {
        XCTAssertEqual(CustomFoodServingValidator.validate([]), .success([]))
        XCTAssertEqual(
            CustomFoodServingValidator.validate([serving("", ""), serving(" ", " ")]),
            .success([]),
        )
    }

    func testCustomFoodFormValuesValidateMapsSharedServingErrors() {
        let duplicate = customFoodValues(servings: [serving("cup", "50"), serving(" cup ", "60")])
        let duplicateResult = duplicate.validate()
        XCTAssertEqual(duplicateResult, .failure(.servingUnitDuplicate(unit: "cup")))
        XCTAssertEqual(
            duplicate.errorMessage(.servingUnitDuplicate(unit: "cup"), definitions: definitions),
            "The serving unit \"cup\" is already in use.",
        )

        let blankUnit = customFoodValues(servings: [serving(" ", "50")])
        XCTAssertEqual(blankUnit.validate(), .failure(.servingUnitRequired))
        XCTAssertEqual(
            blankUnit.errorMessage(.servingUnitRequired, definitions: definitions),
            "Choose a serving unit.",
        )

        let invalidGrams = customFoodValues(servings: [serving("slice", "abc")])
        XCTAssertEqual(invalidGrams.validate(), .failure(.servingGramsInvalid(unit: "slice")))
        XCTAssertEqual(
            invalidGrams.errorMessage(.servingGramsInvalid(unit: "slice"), definitions: definitions),
            "Enter a valid gram weight for slice.",
        )
    }

    func testAdHocLogFormValuesMakeCustomFoodWriteRequestCategoriesAndServings() {
        // 1. Gram unit with categories, no supplied servings.
        let categories = formValues(name: " Millet ", brand: " ")
        let categoriesResult = categories.makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: " Grain, grain, ,Dairy , GRAIN ",
            servings: [],
        )
        XCTAssertEqual(
            categoriesResult,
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
        XCTAssertEqual(
            derivedResult,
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
            XCTFail("Expected supplied servings to validate: \(suppliedResult)")
            return
        }
        XCTAssertEqual(
            suppliedRequest.servings,
            [
                CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25),
                CustomFoodServingWrite(unit: "cup", gramsPerUnit: 240),
            ],
        )
        XCTAssertEqual(suppliedRequest.categories, [])
        XCTAssertEqual(suppliedRequest.defaultQuantity, 100)
        XCTAssertEqual(suppliedRequest.defaultUnit, "g")
        XCTAssertEqual(
            suppliedRequest.nutrients,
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
            XCTFail("Expected mixed servings to validate: \(mixedResult)")
            return
        }
        XCTAssertEqual(mixedRequest.categories, ["grain"])
        XCTAssertEqual(
            mixedRequest.servings,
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
            XCTFail("Expected supplied logged-unit serving to validate: \(suppliedLoggedResult)")
            return
        }
        XCTAssertEqual(
            suppliedLoggedRequest.servings,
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
            XCTAssertEqual(result, .failure(expectedError))
            XCTAssertEqual(
                expectedError.message(definitions: definitions),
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
        XCTAssertEqual(missingWeightResult, .failure(.portionWeightRequired))
        XCTAssertEqual(
            AdHocLogFormError.portionWeightRequired.message(definitions: definitions),
            "Enter the portion weight for the amount you are saving.",
        )

        // 8. Existing name and unit validation precedence is preserved.
        XCTAssertEqual(
            formValues(name: " ").makeCustomFoodWriteRequest(
                portionWeightText: "", categoriesText: "", servings: [],
            ),
            .failure(.nameRequired),
        )
        XCTAssertEqual(
            formValues(unit: "").makeCustomFoodWriteRequest(
                portionWeightText: "", categoriesText: "", servings: [],
            ),
            .failure(.unitRequired),
        )
    }

    func testAdHocWriteRequestRejectsQuantityThatRoundsToZeroDefault() {
        // `quantity > 0` passes before rounding, but the backend rejects a
        // default quantity of zero.
        let result = formValues(amount: "0.0000001").makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: "",
            servings: [],
        )
        XCTAssertEqual(result, .failure(.quantityInvalid))
    }

    func testAdHocWriteRequestRejectsDerivedPer100gBeyondBackendRange() {
        // A tiny portion weight inflates the per-100 g value past the
        // backend's `Amount::MAX_ABS`.
        let over = formValues(
            unit: "cup",
            amount: "1",
            energy: "1000000000000000000000000000",
        ).makeCustomFoodWriteRequest(
            portionWeightText: "0.001",
            categoriesText: "",
            servings: [],
        )
        XCTAssertEqual(over, .failure(.portionWeightInvalid))

        // The maximum itself is accepted.
        let boundary = formValues(
            energy: "79228162514264337593543950335",
        ).makeCustomFoodWriteRequest(
            portionWeightText: "",
            categoriesText: "",
            servings: [],
        )
        guard case let .success(request) = boundary else {
            XCTFail("The backend's maximum amount must be accepted: \(boundary)")
            return
        }
        XCTAssertEqual(
            request.nutrients.first { $0.code == "ENERGY_KCAL" }?.amountPer100g,
            CatalogDecimal.maximumAmountMagnitude,
        )
    }
}
