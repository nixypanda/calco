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
            $0.assistantClient = FoodAssistant.Client(
                status: { AssistantStatus(enabled: true, supportsImages: false) },
                requestDraft: { _, _, _ in .needsClarification(assistantMessage: "unused") },
            )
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

    func testForeignGenerationAndPurposePayloadsAreIgnored() async throws {
        let reviewed = try reviewedDraft()
        let store = try await store(accepted: true)

        await store.send(FoodAssistantCreation.Action.assistant(
            .delegate(.acceptedReviewedDraft(
                purpose: .customFood,
                sessionGeneration: generation - 1,
                draft: reviewed,
            )),
        ))
        await store.send(FoodAssistantCreation.Action.assistant(
            .delegate(.acceptedReviewedDraft(
                purpose: .adHocLog,
                sessionGeneration: generation,
                draft: reviewed,
            )),
        ))
        await store.finish()
    }

    func testComposerSendAppendsClarificationAndTrimsUserText() async throws {
        let conversations = LockIsolated<[AssistantConversation]>([])
        let store = TestStore(
            initialState: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: .enabled(AssistantStatus(enabled: true, supportsImages: false)),
            ),
        ) {
            FoodAssistant()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.assistantClient = FoodAssistant.Client(
                status: { AssistantStatus(enabled: true, supportsImages: false) },
                requestDraft: { purpose, conversation, photos in
                    XCTAssertEqual(purpose, .customFood)
                    XCTAssertEqual(photos, [])
                    conversations.withValue { $0.append(conversation) }
                    return .needsClarification(assistantMessage: "Which brand?")
                },
            )
        }
        XCTAssertTrue(store.state.isEnabled)
        XCTAssertFalse(store.state.isSending)
        XCTAssertFalse(store.state.canSend)

        await store.send(.composerChanged("  any brand?  ")) {
            $0.composerText = "  any brand?  "
            $0.composerError = nil
        }
        XCTAssertTrue(store.state.canSend)

        let conversation = try AssistantConversation(turns: [.init(role: .user, text: "any brand?")])
        await store.send(.send) {
            $0.messages = [.init(id: 0, role: .user, text: "any brand?")]
            $0.composerText = ""
            $0.nextMessageID = 1
            $0.request = .sending(
                requestID: UUID(0), conversation: conversation,
                pendingUserMessageID: 0, pendingComposerText: "any brand?",
            )
        }
        XCTAssertTrue(store.state.isSending)
        XCTAssertFalse(store.state.canSend)

        await store.receive(.requestCompleted(
            UUID(0), .success(.needsClarification(assistantMessage: "Which brand?")),
        )) {
            $0.request = .idle
            $0.messages.append(.init(id: 1, role: .assistant, text: "Which brand?"))
            $0.nextMessageID = 2
            $0.draft = .none
        }
        XCTAssertEqual(conversations.value, [conversation])
        XCTAssertEqual(store.state.messages.map(\.text), ["any brand?", "Which brand?"])
        XCTAssertFalse(store.state.isSending)
    }

    func testConversationValidationScalingAndEmptyAssistantTurn() async throws {
        XCTAssertThrowsError(try AssistantConversationTurn(role: .user, text: "   ")) {
            XCTAssertEqual($0 as? AssistantConversationError, .emptyMessage)
        }
        XCTAssertThrowsError(try AssistantConversationTurn(
            role: .user, text: String(repeating: "a", count: 4001),
        )) {
            XCTAssertEqual($0 as? AssistantConversationError, .messageTooLong)
        }
        XCTAssertEqual(try AssistantConversationTurn(role: .user, text: "  hi ").text, "hi")
        XCTAssertThrowsError(try AssistantConversation(turns: [])) {
            XCTAssertEqual($0 as? AssistantConversationError, .empty)
        }
        let manyTurns = try (0 ..< 21).map { _ in try AssistantConversationTurn(role: .user, text: "x") }
        XCTAssertThrowsError(try AssistantConversation(turns: manyTurns)) {
            XCTAssertEqual($0 as? AssistantConversationError, .tooManyTurns)
        }

        let adHocDraft = try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "Review before saving.",
            draft: AssistantFoodDraftPayload(
                name: "Millet",
                nutrients: [
                    .init(code: "ENERGY_KCAL", amountPer100g: "350"),
                    .init(code: "PROTEIN_G", amountPer100g: "10"),
                    .init(code: "CARBS_G", amountPer100g: "70"),
                    .init(code: "FAT_G", amountPer100g: "3"),
                ],
            ),
            suggestedLog: .init(amount: "300", unit: "g", totalWeightGrams: "300"),
            warnings: [],
        )
        XCTAssertEqual(
            adHocDraft.suggestedLogQuantity,
            NutritionQuantity(amount: "300", unit: "g"),
        )
        let unitsByCode = ["ENERGY_KCAL": "kcal", "PROTEIN_G": "g", "CARBS_G": "g", "FAT_G": "g"]
        let scaled = try XCTUnwrap(adHocDraft.scaledNutrientsForSuggestedLog(unitsByCode: unitsByCode))
        XCTAssertEqual(scaled.map(\.amount), ["1050", "30", "210", "9"])
        XCTAssertEqual(scaled.map(\.unit), ["kcal", "g", "g", "g"])
        XCTAssertNil(adHocDraft.scaledNutrientsForSuggestedLog(unitsByCode: [:]))

        let customDraft = try reviewedDraft()
        XCTAssertNil(customDraft.suggestedLogQuantity)
        XCTAssertNil(customDraft.scaledNutrientsForSuggestedLog(unitsByCode: unitsByCode))

        let store = TestStore(
            initialState: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: .enabled(AssistantStatus(enabled: true, supportsImages: false)),
            ),
        ) {
            FoodAssistant()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.assistantClient = FoodAssistant.Client(
                status: { AssistantStatus(enabled: true, supportsImages: false) },
                requestDraft: { _, _, _ in .needsClarification(assistantMessage: "") },
            )
        }

        let longText = String(repeating: "a", count: 4001)
        await store.send(.composerChanged(longText)) { $0.composerText = longText }
        await store.send(.send) {
            $0.composerError = AssistantConversationError.messageTooLong.message
        }
        XCTAssertEqual(store.state.request, .idle)
        XCTAssertTrue(store.state.messages.isEmpty)

        await store.send(.composerChanged("hi")) {
            $0.composerText = "hi"
            $0.composerError = nil
        }
        let conversation = try AssistantConversation(turns: [.init(role: .user, text: "hi")])
        await store.send(.send) {
            $0.messages = [.init(id: 0, role: .user, text: "hi")]
            $0.composerText = ""
            $0.nextMessageID = 1
            $0.request = .sending(
                requestID: UUID(0), conversation: conversation,
                pendingUserMessageID: 0, pendingComposerText: "hi",
            )
        }
        await store.receive(.requestCompleted(
            UUID(0), .success(.needsClarification(assistantMessage: "")),
        )) {
            $0.request = .idle
        }
        XCTAssertEqual(store.state.messages.map(\.text), ["hi"], "Empty assistant text must not append a turn.")
        XCTAssertEqual(store.state.nextMessageID, 1)
        XCTAssertEqual(store.state.draft, .none)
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
}
