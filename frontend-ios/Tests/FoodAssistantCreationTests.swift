@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class FoodAssistantCreationTests: XCTestCase {
    private let generation: UInt64 = 42

    private func corePayload() -> AssistantFoodDraftPayload {
        AssistantFoodDraftPayload(
            name: "Test Food",
            nutrients: [
                AssistantDraftNutrient(code: NutrientCodes.energyKcal, amountPer100g: "100"),
                AssistantDraftNutrient(code: NutrientCodes.proteinG, amountPer100g: "10"),
                AssistantDraftNutrient(code: NutrientCodes.carbsG, amountPer100g: "20"),
                AssistantDraftNutrient(code: NutrientCodes.fatG, amountPer100g: "5"),
            ],
            servings: [AssistantDraftServing(unit: "g", gramsPerUnit: "1")],
        )
    }

    private func reviewedDraft() throws -> AssistantReviewedDraft {
        try AssistantReviewedDraft(
            purpose: .customFood,
            assistantMessage: "Draft ready",
            draft: corePayload(),
            suggestedLog: nil,
            warnings: [],
        )
    }

    private func assistantClient() -> FoodAssistant.Client {
        FoodAssistant.Client(
            status: { AssistantStatus(enabled: true, supportsImages: false) },
            requestDraft: { _, _ in .needsClarification(assistantMessage: "unused") },
        )
    }

    private func store(
        purpose: AssistantDraftPurpose = .customFood,
        accepted: Bool = false,
    ) async throws -> TestStore<FoodAssistantCreation.State, FoodAssistantCreation.Action> {
        let reviewed = try reviewedDraft()
        return TestStore(
            initialState: FoodAssistantCreation.State(
                assistant: FoodAssistant.State(
                    purpose: purpose,
                    sessionGeneration: generation,
                    draft: .ready(reviewed, accepted: accepted),
                ),
            ),
        ) {
            FoodAssistantCreation()
        } withDependencies: {
            $0.assistantClient = assistantClient()
        }
    }

    func testActualChildAcceptForwardsReviewedDraftExactlyOnce() async throws {
        let reviewed = try reviewedDraft()
        let store = try await store(accepted: false)

        await store.send(FoodAssistantCreation.Action.assistant(.acceptDraft)) {
            $0.assistant.draft = .ready(reviewed, accepted: true)
        }
        await store.receive(FoodAssistantCreation.Action.assistant(
            .delegate(.acceptedReviewedDraft(
                purpose: .customFood,
                sessionGeneration: generation,
                draft: reviewed,
            )),
        ))
        await store.receive(FoodAssistantCreation.Action.delegate(
            .acceptedReviewedDraft(
                purpose: .customFood,
                sessionGeneration: generation,
                draft: reviewed,
            ),
        ))

        await store.send(FoodAssistantCreation.Action.assistant(.acceptDraft))
        await store.finish()
    }

    func testStaleGenerationPayloadIsIgnored() async throws {
        let reviewed = try reviewedDraft()
        let store = try await store(accepted: true)

        await store.send(FoodAssistantCreation.Action.assistant(
            .delegate(.acceptedReviewedDraft(
                purpose: .customFood,
                sessionGeneration: generation - 1,
                draft: reviewed,
            )),
        ))
        await store.finish()
    }

    func testMatchingGenerationExpiryForwardsTypedDelegateOnce() async throws {
        let store = try await store(accepted: false)

        await store.send(FoodAssistantCreation.Action.assistant(
            .delegate(.sessionExpired(generation: generation - 1)),
        ))
        await store.send(FoodAssistantCreation.Action.assistant(
            .delegate(.sessionExpired(generation: generation)),
        ))
        await store.receive(FoodAssistantCreation.Action.delegate(
            .sessionExpired(generation: generation),
        ))
        await store.finish()
    }

    func testWrongPurposePayloadIsIgnored() async throws {
        let reviewed = try reviewedDraft()
        let store = try await store(accepted: true)

        await store.send(FoodAssistantCreation.Action.assistant(
            .delegate(.acceptedReviewedDraft(
                purpose: .adHocLog,
                sessionGeneration: generation,
                draft: reviewed,
            )),
        ))
        await store.finish()
    }
}
