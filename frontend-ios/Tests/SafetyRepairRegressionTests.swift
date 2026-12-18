@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class SafetyRepairRegressionTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let generation: UInt64 = 42
    private let accountID = "safety-account"
    private let presentationID = UUID(300)

    private func reviewedDraft() throws -> AssistantReviewedDraft {
        let payload = AssistantFoodDraftPayload(
            name: "Curry",
            nutrients: [
                .init(code: "ENERGY_KCAL", amountPer100g: "100"),
                .init(code: "PROTEIN_G", amountPer100g: "4"),
                .init(code: "CARBS_G", amountPer100g: "10"),
                .init(code: "FAT_G", amountPer100g: "2"),
            ],
            servings: [.init(unit: "plate", gramsPerUnit: "350")],
        )
        return try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "draft",
            draft: payload,
            suggestedLog: AssistantSuggestedLog(
                amount: "1", unit: "plate", totalWeightGrams: "350",
            ),
            warnings: [],
        )
    }

    func testAssistantAmountAndUnitChangesPreservePer100gTruth() async throws {
        let definitions = LibraryTestFixtures.definitions
        let draft = try reviewedDraft()
        var state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
            assistantDraft: draft,
        )
        state.loadPhase = .loaded
        state.definitions = definitions
        state.units = [
            FoodUnit(code: "g", name: "Gram", kind: "mass"),
            FoodUnit(code: "plate", name: "Plate", kind: "serving"),
        ]
        state.nutrientEditor = NutrientEditorState(
            definitions: definitions,
            initial: [
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "14", unit: "g"),
                NutrientAmountValue(code: "CARBS_G", amount: "35", unit: "g"),
                NutrientAmountValue(code: "FAT_G", amount: "7", unit: "g"),
            ],
        )
        state.name = "Curry"
        state.amount = "1"
        state.unit = "plate"
        state.portionWeightText = "350"
        state.assistantServingGrams = ["plate": Decimal(350)]
        state.assistantPortionWeightGrams = Decimal(350)
        state.isDirty = true
        let store = TestStore(initialState: state) {
            FoodLogCreateAdHoc()
        } withDependencies: {
            $0.adHocLogClient = FoodLogCreateAdHoc.Client(
                definitions: { _ in definitions },
                units: { _ in [ProductUnit(code: "g", name: "Gram", kind: "mass")] },
                create: { _, _ in "new-food" },
                log: LibraryLogClient(
                    submit: { _, _, _, completion in completion(.success([])) },
                    isCurrentOwner: { _, _ in true },
                ),
                timeZoneIdentifier: { "Asia/Kolkata" },
                makeID: { "safety-review" },
            )
            $0.uuid = .incrementing
        }

        await store.send(.unitChanged("g")) {
            $0.unit = "g"
            $0.amount = "350"
            $0.portionWeightText = "350"
            $0.isDirty = true
            $0.formError = nil
        }
        await store.send(.amountChanged("700")) {
            $0.amount = "700"
            $0.portionWeightText = "700"
            $0.assistantPortionWeightGrams = Decimal(700)
            $0.nutrientEditor.setAmount("700", for: "ENERGY_KCAL")
            $0.nutrientEditor.setAmount("28", for: "PROTEIN_G")
            $0.nutrientEditor.setAmount("70", for: "CARBS_G")
            $0.nutrientEditor.setAmount("14", for: "FAT_G")
            $0.isDirty = true
            $0.formError = nil
        }
        XCTAssertEqual(store.state.nutrientEditor.amount(for: "ENERGY_KCAL"), "700")

        await store.send(.unitChanged("plate")) {
            $0.unit = "plate"
            $0.amount = "2"
            $0.portionWeightText = "700"
            $0.isDirty = true
            $0.formError = nil
        }
    }

    func testAssistantDraftAndDerivedRecomputesPreserveSixDecimalAmounts() async throws {
        let definitions = LibraryTestFixtures.definitions
        let payload = AssistantFoodDraftPayload(
            name: "Precise Curry",
            nutrients: [
                .init(code: "ENERGY_KCAL", amountPer100g: "100"),
                .init(code: "PROTEIN_G", amountPer100g: "4"),
                .init(code: "CARBS_G", amountPer100g: "10"),
                .init(code: "FAT_G", amountPer100g: "2"),
            ],
            servings: [.init(unit: "plate", gramsPerUnit: "3")],
        )
        let draft = try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "draft",
            draft: payload,
            suggestedLog: AssistantSuggestedLog(
                amount: "33.333333", unit: "g", totalWeightGrams: "33.333333",
            ),
            warnings: [],
        )
        let unitsByCode = Dictionary(
            definitions.map { ($0.code, $0.unit) },
            uniquingKeysWith: { first, _ in first },
        )
        let scaled = try XCTUnwrap(draft.scaledNutrientsForSuggestedLog(unitsByCode: unitsByCode))
        let gram = ProductUnit(code: "g", name: "Gram", kind: "mass")
        let state = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: presentationID,
            assistantDraft: draft,
        )
        let store = TestStore(initialState: state) {
            FoodLogCreateAdHoc()
        } withDependencies: {
            $0.adHocLogClient = FoodLogCreateAdHoc.Client(
                definitions: { _ in definitions },
                units: { _ in [gram] },
                create: { _, _ in "new-food" },
                log: LibraryLogClient(
                    submit: { _, _, _, completion in completion(.success([])) },
                    isCurrentOwner: { _, _ in true },
                ),
                timeZoneIdentifier: { "Asia/Kolkata" },
                makeID: { "precise-review" },
            )
            $0.uuid = .incrementing
        }
        await store.send(.load) {
            $0.loadRequestID = UUID(0)
            $0.loadPhase = .loading
            $0.formError = nil
            $0.assistantServingGrams = [:]
            $0.assistantPortionWeightGrams = nil
            $0.assistantQuantityNeedsReview = false
        }
        await store.receive(.loadCompleted(
            requestID: UUID(0),
            context: store.state.requestContext,
            result: .success(.init(definitions: definitions, units: [gram])),
        )) {
            $0.loadRequestID = nil
            $0.definitions = definitions
            $0.loadedUnits = [FoodUnit(code: "g", name: "Gram", kind: "mass")]
            $0.units = [
                FoodUnit(code: "g", name: "Gram", kind: "mass"),
                FoodUnit(code: "plate", name: "Plate", kind: "serving"),
            ]
            $0.nutrientEditor = NutrientEditorState(definitions: definitions, initial: scaled)
            $0.name = "Precise Curry"
            $0.amount = "33.333333"
            $0.unit = "g"
            $0.portionWeightText = "33.333333"
            $0.categoriesText = ""
            $0.servings = [ServingEditorRow(
                id: UUID(1).uuidString.lowercased(),
                unit: "plate",
                gramsPerUnit: "3",
            )]
            $0.assistantServingGrams = ["plate": Decimal(3)]
            $0.assistantPortionWeightGrams = try XCTUnwrap(
                Decimal(string: "33.333333", locale: Locale(identifier: "en_US_POSIX")),
            )
            $0.assistantQuantityNeedsReview = false
            $0.isDirty = true
            $0.loadPhase = .loaded
            $0.formError = nil
        }
        XCTAssertEqual(store.state.amount, "33.333333")
        XCTAssertEqual(store.state.servings.map(\.unit), ["plate"])
        XCTAssertEqual(store.state.servings.map(\.gramsPerUnit), ["3"])
        XCTAssertEqual(store.state.categoriesText, "")

        await store.send(.unitChanged("plate")) {
            $0.unit = "plate"
            $0.amount = "11.111111"
            $0.portionWeightText = "33.333333"
            $0.isDirty = true
            $0.formError = nil
        }

        await store.send(.portionWeightChanged("99.999999")) {
            $0.portionWeightText = "99.999999"
            $0.amount = "33.333333"
            $0.assistantPortionWeightGrams = try XCTUnwrap(
                Decimal(string: "99.999999", locale: Locale(identifier: "en_US_POSIX")),
            )
            $0.nutrientEditor.setAmount("99.999999", for: "ENERGY_KCAL")
            $0.nutrientEditor.setAmount("3.999999", for: "PROTEIN_G")
            $0.nutrientEditor.setAmount("9.999999", for: "CARBS_G")
            $0.nutrientEditor.setAmount("2.000001", for: "FAT_G")
            $0.isDirty = true
            $0.formError = nil
        }

        let expectedReview = AdHocReview(
            id: "precise-review",
            mode: .logOnly,
            name: "Precise Curry",
            amount: "33.333333",
            unit: "plate",
            date: date,
            mealSlot: .lunch,
            draft: LogSubmissionDraft(
                item: .adHoc(name: "Precise Curry", brand: nil),
                date: date,
                mealSlot: .lunch,
                amount: "33.333333",
                unit: "plate",
                notes: nil,
                timeZone: "Asia/Kolkata",
                nutrients: [
                    NutrientAmountValue(code: "CARBS_G", amount: "9.999999", unit: "g"),
                    NutrientAmountValue(code: "ENERGY_KCAL", amount: "99.999999", unit: "kcal"),
                    NutrientAmountValue(code: "FAT_G", amount: "2.000001", unit: "g"),
                    NutrientAmountValue(code: "PROTEIN_G", amount: "3.999999", unit: "g"),
                ],
            ),
            customFood: nil,
            logIntent: nil,
        )
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.pendingReview = expectedReview
            $0.latestIssuedReview = expectedReview
            $0.latestIssuedReviewID = "precise-review"
            $0.latestIssuedReviewContext = state.requestContext
            $0.isReviewAlertPresented = true
            $0.confirmedReviewID = nil
            $0.cancelledReviewID = nil
        }
        let review = try XCTUnwrap(store.state.pendingReview)
        XCTAssertEqual(review.amount, "33.333333")
        let message = FoodLogCreateAdHoc.Content.reviewMessageText(for: review)
        XCTAssertTrue(message.contains("33.33"), message)
        XCTAssertFalse(message.contains("33.333333"), message)
    }
}
