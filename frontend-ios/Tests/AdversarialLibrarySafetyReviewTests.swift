@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class AdversarialLibrarySafetyReviewTests {
    private let accountID = "review-account"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let generation: UInt64 = 42
    private let presentationID = UUID(700)
    private let reviewID = "adversarial-review-1"

    private var reviewContext: RequestContext {
        RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: presentationID,
        )
    }

    private var plateNutrients: [NutrientAmountValue] {
        [
            NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
            NutrientAmountValue(code: "PROTEIN_G", amount: "14", unit: "g"),
            NutrientAmountValue(code: "CARBS_G", amount: "35", unit: "g"),
            NutrientAmountValue(code: "FAT_G", amount: "7", unit: "g"),
        ]
    }

    private func draft() throws -> AssistantReviewedDraft {
        try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "draft",
            draft: AssistantFoodDraftPayload(
                name: "Curry",
                nutrients: [
                    .init(code: "ENERGY_KCAL", amountPer100g: "100"),
                    .init(code: "PROTEIN_G", amountPer100g: "4"),
                    .init(code: "CARBS_G", amountPer100g: "10"),
                    .init(code: "FAT_G", amountPer100g: "2"),
                ],
                servings: [.init(unit: "plate", gramsPerUnit: "350")],
            ),
            suggestedLog: AssistantSuggestedLog(
                amount: "1", unit: "plate", totalWeightGrams: "350",
            ),
            warnings: [],
        )
    }

    /// Seeds the state the load response would produce for the plate draft, so
    /// this test isolates unit projection and review payload shape.
    private func makeStore(
        draft: AssistantReviewedDraft,
    ) -> TestStore<FoodLogCreateAdHoc.State, FoodLogCreateAdHoc.Action> {
        let definitions = LibraryTestFixtures.definitions
        let reviewID = reviewID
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
            definitions: definitions, initial: plateNutrients,
        )
        state.name = "Curry"
        state.brand = ""
        state.amount = "1"
        state.unit = "plate"
        state.portionWeightText = "350"
        state.assistantServingGrams = ["plate": Decimal(350)]
        state.assistantPortionWeightGrams = Decimal(350)
        state.isDirty = true
        return TestStore(initialState: state) {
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
                makeID: { reviewID },
            )
            $0.uuid = .incrementing
        }
    }

    private func expectedSaveAndLogReview() -> AdHocReview {
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Curry", brand: nil),
            date: date,
            mealSlot: .lunch,
            amount: "350",
            unit: "g",
            notes: nil,
            timeZone: "Asia/Kolkata",
            nutrients: [
                NutrientAmountValue(code: "CARBS_G", amount: "35", unit: "g"),
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
                NutrientAmountValue(code: "FAT_G", amount: "7", unit: "g"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "14", unit: "g"),
            ],
        )
        let customFood = CustomFoodWriteRequest(
            name: "Curry",
            brand: nil,
            categories: [],
            defaultQuantity: 350,
            defaultUnit: "g",
            nutrients: [
                CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 100),
                CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 4),
                CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 10),
                CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 2),
            ],
            servings: [],
        )
        let intent = SavedFoodLogIntent(
            date: date,
            mealSlot: .lunch,
            amount: "350",
            unit: "g",
            notes: nil,
            timeZone: "Asia/Kolkata",
        )
        return AdHocReview(
            id: reviewID,
            mode: .saveAndLog,
            name: "Curry",
            amount: "350",
            unit: "g",
            date: date,
            mealSlot: .lunch,
            draft: draft,
            customFood: customFood,
            logIntent: intent,
        )
    }

    @Test func assistantServingUnitIsSelectableAndReviewKeepsCatalogShape() async throws {
        let store = try makeStore(draft: draft())

        #expect(
            store.state.units.contains { $0.code == "plate" },
            "the unit picker must represent the assistant's serving unit",
        )

        await store.send(.unitChanged("g")) {
            $0.unit = "g"
            $0.amount = "350"
            $0.portionWeightText = "350"
            $0.isDirty = true
            $0.formError = nil
        }
        #expect(store.state.nutrientEditor.amount(for: "ENERGY_KCAL") == "350")

        await store.send(.modeChanged(.saveAndLog)) {
            $0.mode = .saveAndLog
            $0.isDirty = true
            $0.formError = nil
        }
        let review = expectedSaveAndLogReview()
        await store.send(.reviewRequested) {
            $0.hasAttemptedReview = true
            $0.formError = nil
            $0.latestIssuedReviewID = review.id
            $0.latestIssuedReview = review
            $0.latestIssuedReviewContext = self.reviewContext
            $0.pendingReview = review
            $0.isReviewAlertPresented = true
        }
    }
}
