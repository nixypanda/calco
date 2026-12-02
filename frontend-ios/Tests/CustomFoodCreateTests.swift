@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class CustomFoodCreateTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let generation: UInt64 = 42
    private let accountID = "account-a"

    private func draft(purpose: AssistantDraftPurpose = .customFood) throws -> AssistantReviewedDraft {
        try AssistantReviewedDraft(
            purpose: purpose,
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
            suggestedLog: purpose == .adHocLog
                ? AssistantSuggestedLog(amount: "300", unit: "g", totalWeightGrams: "300")
                : nil,
            warnings: [],
        )
    }

    private func makeStore(
        state: CustomFoodCreate.State,
    ) -> TestStore<CustomFoodCreate.State, CustomFoodCreate.Action> {
        TestStore(initialState: state) {
            CustomFoodCreate()
        } withDependencies: {
            $0.assistantClient = FoodAssistant.Client(
                status: { AssistantStatus(enabled: true, supportsImages: false) },
                requestDraft: { _, _ in
                    XCTFail("assistant network must not run in this suite")
                    throw AssistantServiceError.disabled
                },
            )
            $0.customFoodEditorClient = FoodEditor.Client(
                definitions: { _ in LibraryTestFixtures.definitions },
                customFood: { _, _ in LibraryTestFixtures.food(id: "food-1") },
                create: { _, _ in "food-1" },
                update: { _, id, _ in id },
            )
            $0.adHocLogClient = FoodLogCreateAdHoc.Client(
                definitions: { _ in LibraryTestFixtures.definitions },
                units: { _ in [] },
                create: { _, _ in "food-1" },
                log: LibraryLogClient(
                    submit: { _, _, _, completion in
                        completion(.failure(.failed("unused")))
                    },
                    isCurrentOwner: { _, _ in false },
                ),
            )
            $0.uuid = .incrementing
        }
    }

    private func initialState(
        entry: FoodCreationEntry,
        accepted: AssistantReviewedDraft? = nil,
    ) throws -> CustomFoodCreate.State {
        var state = CustomFoodCreate.State(
            entry: entry,
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
        )
        if let accepted {
            state.assistant = FoodAssistantCreation.State(
                assistant: FoodAssistant.State(
                    purpose: accepted.purpose,
                    sessionGeneration: generation,
                    draft: .ready(accepted, accepted: true),
                ),
            )
        }
        return state
    }

    func testAcceptedAssistantDraftOpensEditorAndCompletionFinishesWholeTask() async throws {
        let reviewed = try draft()
        let store = try makeStore(state: initialState(
            entry: .assistant(purpose: .customFood), accepted: reviewed,
        ))

        let expectedEditor = FoodEditor.State(
            mode: .create,
            accountID: accountID,
            generation: generation,
            presentationID: store.state.presentationID,
            assistantDraft: reviewed,
        )
        await store.send(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: .customFood,
            sessionGeneration: generation,
            draft: reviewed,
        )))) {
            $0.editor = expectedEditor
            $0.acceptedDraft = reviewed
            $0.isReviewPresented = true
        }.finish()

        XCTAssertNotNil(store.state.editor)
        XCTAssertTrue(store.state.isReviewPresented)
        XCTAssertEqual(store.state.acceptedDraft, reviewed)

        await store.send(.editor(.delegate(.saved(
            id: "food-1", generation: generation,
            presentationID: store.state.presentationID,
        ))))
        await store.receive(.delegate(.foodSaved(
            id: "food-1", generation: generation,
            presentationID: store.state.presentationID,
        )))
        await store.receive(.delegate(.finished(
            generation: generation, presentationID: store.state.presentationID,
        )))
    }

    func testBarcodeManualEntryLogsAdHocWithoutCatalogCreate() async throws {
        var state = try initialState(entry: .adHocLog)
        state.adHoc?.loadPhase = .loaded
        let date = date
        let generation = generation
        let accountID = accountID
        let log = FoodLog(
            id: "server-log", logDate: date, mealSlot: .lunch,
            item: .adHoc(AdHocLogItemSnapshot(name: "Millet")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [.init(code: NutrientCodes.energyKcal, amount: "350", unit: "kcal")],
        )
        let submissions = LockIsolated<[LogSubmissionDraft]>([])
        let store = makeStore(state: state)
        store.dependencies.customFoodEditorClient.create = { _, _ in
            XCTFail("Cannot save a barcode recovery to the catalog")
            return "unexpected"
        }
        store.dependencies.adHocLogClient = FoodLogCreateAdHoc.Client(
            definitions: { _ in [] }, units: { _ in [] },
            create: { _, _ in XCTFail("Barcode recovery must remain one-off"); return "unexpected" },
            log: LibraryLogClient(
                submit: { drafts, account, actualGeneration, completion in
                    XCTAssertEqual(account, accountID)
                    XCTAssertEqual(actualGeneration, generation)
                    submissions.withValue { $0 += drafts }
                    completion(.success([log]))
                },
                isCurrentOwner: { _, _ in true },
            ),
            timeZoneIdentifier: { "UTC" }, makeID: { "intent-1" },
        )
        XCTAssertNil(store.state.assistant)
        XCTAssertNil(store.state.editor)
        XCTAssertFalse(store.state.isSheetDismissalLocked)
        await store.send(.adHoc(.modeChanged(.saveAndLog)))
        await store.send(.adHoc(.nameChanged("Millet"))) {
            $0.adHoc?.name = "Millet"
            $0.adHoc?.isDirty = true
        }
        XCTAssertTrue(store.state.isSheetDismissalLocked, "The manual root must confirm discard when dirty.")
        for (code, amount) in [
            (NutrientCodes.energyKcal, "350"), (NutrientCodes.proteinG, "10"),
            (NutrientCodes.carbsG, "70"), (NutrientCodes.fatG, "3"),
        ] {
            await store.send(.adHoc(.nutrientAmountChanged(code: code, amount: amount))) {
                $0.adHoc?.nutrientEditor.setAmount(amount, for: code)
            }
        }
        let context = try XCTUnwrap(store.state.adHoc).requestContext
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil), date: date, mealSlot: .lunch,
            amount: "100", unit: "g", notes: nil, timeZone: "UTC",
            nutrients: [
                .init(code: NutrientCodes.carbsG, amount: "70", unit: "g"),
                .init(code: NutrientCodes.energyKcal, amount: "350", unit: "kcal"),
                .init(code: NutrientCodes.fatG, amount: "3", unit: "g"),
                .init(code: NutrientCodes.proteinG, amount: "10", unit: "g"),
            ],
        )
        let review = AdHocReview(
            id: "intent-1", mode: .logOnly, name: "Millet", amount: "100", unit: "g",
            date: date, mealSlot: .lunch, draft: draft, customFood: nil, logIntent: nil,
        )
        await store.send(.adHoc(.reviewRequested)) {
            $0.adHoc?.hasAttemptedReview = true
            $0.adHoc?.latestIssuedReviewID = review.id
            $0.adHoc?.latestIssuedReview = review
            $0.adHoc?.latestIssuedReviewContext = context
            $0.adHoc?.pendingReview = review
            $0.adHoc?.isReviewAlertPresented = true
        }
        XCTAssertTrue(submissions.value.isEmpty)
        await store.send(.adHoc(.reviewConfirmed(review: review, context: context))) {
            $0.adHoc?.pendingReview = nil
            $0.adHoc?.isReviewAlertPresented = false
            $0.adHoc?.confirmedReviewID = review.id
            $0.adHoc?.activeWriteRequestID = UUID(0)
            $0.adHoc?.activeWriteGeneration = generation
            $0.adHoc?.activeWriteAccountID = accountID
            $0.adHoc?.submissionState = .submitting
        }
        await store.receive(.adHoc(.adHocCompleted(
            requestID: UUID(0), context: context, generation: generation, intentID: review.id,
            date: date, slot: .lunch, drafts: [draft], result: .success([log]),
        ))) {
            $0.adHoc?.activeWriteRequestID = nil
            $0.adHoc?.isDirty = false
            $0.adHoc?.submissionState = .completed(logID: log.id)
        }
        let event = LibraryLoggedEvent(
            intentID: review.id, drafts: [draft], logs: [log], accountID: accountID,
            generation: generation, date: date, slot: .lunch, presentationID: state.presentationID,
        )
        await store.receive(.adHoc(.delegate(.logged(event: event))))
        await store.receive(.delegate(.logged(event: event)))
        await store.receive(.delegate(.finished(generation: generation, presentationID: state.presentationID)))
        XCTAssertEqual(submissions.value, [draft])
    }

    func testBarcodeAIUsesAdHocPurposeWithoutSavingFood() async throws {
        var state = try initialState(entry: .assistant(purpose: .adHocLog))
        let status = AssistantStatus(enabled: true, supportsImages: false)
        state.assistant?.assistant.status = .enabled(status)
        let reviewed = try draft(purpose: .adHocLog)
        let payload = AssistantFoodDraftPayload(
            name: "Millet",
            nutrients: [
                .init(code: "ENERGY_KCAL", amountPer100g: "350"),
                .init(code: "PROTEIN_G", amountPer100g: "10"),
                .init(code: "CARBS_G", amountPer100g: "70"),
                .init(code: "FAT_G", amountPer100g: "3"),
            ],
        )
        let turn = AssistantDraftTurn.draftReady(
            assistantMessage: "Review before saving.", draft: payload,
            suggestedLog: .init(amount: "300", unit: "g", totalWeightGrams: "300"), warnings: [],
        )
        let purposeCalls = LockIsolated<[AssistantDraftPurpose]>([])
        let store = makeStore(state: state)
        let prompt = "I ate cooked millet."
        store.dependencies.assistantClient.requestDraft = { purpose, conversation in
            purposeCalls.withValue { $0.append(purpose) }
            XCTAssertEqual(conversation.turns.map(\.text), [prompt])
            return turn
        }
        store.dependencies.customFoodEditorClient.create = { _, _ in XCTFail("Must not save food"); return "unused" }
        store.dependencies.adHocLogClient.create = { _, _ in XCTFail("Must not save food"); return "unused" }
        store.dependencies.adHocLogClient.log.submit = { _, _, _, completion in
            XCTFail("Accepting an assistant draft must not write a log")
            completion(.failure(.failed("unexpected")))
        }
        await store
            .send(.assistant(.assistant(.composerChanged(prompt)))) { $0.assistant?.assistant.composerText = prompt }
        let conversation = try AssistantConversation(turns: [.init(role: .user, text: prompt)])
        await store.send(.assistant(.assistant(.send))) {
            $0.assistant?.assistant.composerText = ""
            $0.assistant?.assistant.messages = [.init(id: 0, role: .user, text: prompt)]
            $0.assistant?.assistant.nextMessageID = 1
            $0.assistant?.assistant.request = .sending(
                requestID: UUID(0), conversation: conversation, pendingUserMessageID: 0, pendingComposerText: prompt,
            )
        }
        await store.receive(.assistant(.assistant(.requestCompleted(UUID(0), .success(turn))))) {
            $0.assistant?.assistant.request = .idle
            $0.assistant?.assistant.messages.append(.init(id: 1, role: .assistant, text: "Review before saving."))
            $0.assistant?.assistant.nextMessageID = 2
            $0.assistant?.assistant.draft = .ready(reviewed, accepted: false)
        }
        await store.send(.assistant(.assistant(.acceptDraft))) {
            $0.assistant?.assistant.draft = .ready(reviewed, accepted: true)
        }
        await store.receive(.assistant(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: .adHocLog, sessionGeneration: generation, draft: reviewed,
        )))))
        await store.receive(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: .adHocLog, sessionGeneration: generation, draft: reviewed,
        )))) {
            $0.adHoc = FoodLogCreateAdHoc.State(
                accountID: self.accountID, generation: self.generation, today: self.date,
                logContext: state.logContext, presentationID: state.presentationID, assistantDraft: reviewed,
                allowsSavingFood: false,
            )
            $0.acceptedDraft = reviewed
            $0.isReviewPresented = true
        }
        XCTAssertEqual(purposeCalls.value, [.adHocLog])
        XCTAssertNil(store.state.editor)
    }

    func testBackFromReviewRetainsTheEditedDraft() async throws {
        let reviewed = try draft()
        let store = try makeStore(state: initialState(
            entry: .assistant(purpose: .customFood), accepted: reviewed,
        ))
        let expectedEditor = FoodEditor.State(
            mode: .create,
            accountID: accountID,
            generation: generation,
            presentationID: store.state.presentationID,
            assistantDraft: reviewed,
        )
        await store.send(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: .customFood,
            sessionGeneration: generation,
            draft: reviewed,
        )))) {
            $0.editor = expectedEditor
            $0.acceptedDraft = reviewed
            $0.isReviewPresented = true
        }.finish()
        await store.send(.reviewPresentedChanged(false)) {
            $0.isReviewPresented = false
        }
        await store.send(.editor(.nameChanged("My edited millet"))) {
            $0.editor?.isDirty = true
            $0.editor?.submitError = nil
            $0.editor?.name = "My edited millet"
        }
        await store.send(.reviewPresentedChanged(true)) {
            $0.isReviewPresented = true
        }

        XCTAssertTrue(store.state.isReviewPresented)
        XCTAssertEqual(store.state.editor?.name, "My edited millet")
        XCTAssertEqual(store.state.assistant?.assistant.messages, [])
    }

    func testAdHocAssistantReviewRefusesDismissalUntilDelayedLogIsDelivered() async throws {
        let reviewed = try draft(purpose: .adHocLog)
        var state = try initialState(entry: .assistant(purpose: .adHocLog), accepted: reviewed)
        let accountID = accountID
        let generation = generation
        let date = date
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil), date: date, mealSlot: .lunch,
            amount: "300", unit: "g", notes: nil, timeZone: "UTC",
        )
        let review = AdHocReview(
            id: "ai-ad-hoc", mode: .logOnly, name: "Millet", amount: "300", unit: "g",
            date: date, mealSlot: .lunch, draft: draft, customFood: nil, logIntent: nil,
        )
        var adHoc = FoodLogCreateAdHoc.State(
            accountID: accountID, generation: generation, today: date, logContext: state.logContext,
            presentationID: state.presentationID, assistantDraft: reviewed, allowsSavingFood: false,
        )
        let context = adHoc.requestContext
        adHoc.loadPhase = .loaded
        adHoc.isDirty = true
        adHoc.latestIssuedReviewID = review.id
        adHoc.latestIssuedReview = review
        adHoc.latestIssuedReviewContext = context
        adHoc.pendingReview = review
        adHoc.isReviewAlertPresented = true
        state.adHoc = adHoc
        state.acceptedDraft = reviewed
        state.isReviewPresented = true
        let log = FoodLog(
            id: "delayed-server-log", logDate: date, mealSlot: .lunch,
            item: .adHoc(AdHocLogItemSnapshot(name: "Millet")),
            quantity: NutritionQuantity(amount: "300", unit: "g"),
        )
        let event = LibraryLoggedEvent(
            intentID: review.id, drafts: [draft], logs: [log], accountID: accountID,
            generation: generation, date: date, slot: .lunch, presentationID: state.presentationID,
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let store = makeStore(state: state)
        store.dependencies.adHocLogClient.log = LibraryLogClient(
            submit: { _, _, _, completion in
                Task { @MainActor in
                    for await _ in gate {
                        completion(.success([log]))
                        break
                    }
                }
            },
            isCurrentOwner: { _, _ in true },
        )

        XCTAssertFalse(store.state.isSheetDismissalLocked, "A dirty AI review must still allow Back before writing.")
        await store.send(.reviewPresentedChanged(false)) { $0.isReviewPresented = false }
        await store.send(.reviewPresentedChanged(true)) { $0.isReviewPresented = true }
        await store.send(.adHoc(.reviewConfirmed(review: review, context: context))) {
            $0.adHoc?.pendingReview = nil
            $0.adHoc?.isReviewAlertPresented = false
            $0.adHoc?.confirmedReviewID = review.id
            $0.adHoc?.activeWriteRequestID = UUID(0)
            $0.adHoc?.activeWriteGeneration = generation
            $0.adHoc?.activeWriteAccountID = accountID
            $0.adHoc?.submissionState = .submitting
        }
        XCTAssertTrue(store.state.isSheetDismissalLocked, "The presenting stack must refuse a swipe during the write.")
        await store.send(.reviewPresentedChanged(false))
        XCTAssertTrue(store.state.isReviewPresented, "Back must not close the review during the write.")

        release.yield(())
        await store.receive(.adHoc(.adHocCompleted(
            requestID: UUID(0), context: context, generation: generation, intentID: review.id,
            date: date, slot: .lunch, drafts: [draft], result: .success([log]),
        ))) {
            $0.adHoc?.activeWriteRequestID = nil
            $0.adHoc?.isDirty = false
            $0.adHoc?.submissionState = .completed(logID: log.id)
        }
        XCTAssertTrue(store.state.isSheetDismissalLocked, "Completion is not yet delivery to the host.")
        await store.receive(.adHoc(.delegate(.logged(event: event))))
        await store.receive(.delegate(.logged(event: event)))
        await store.receive(.delegate(.finished(generation: generation, presentationID: state.presentationID)))
    }

    func testStaleGenerationAcceptCannotOpenAReview() async throws {
        let reviewed = try draft()
        let store = try makeStore(state: initialState(
            entry: .assistant(purpose: .customFood), accepted: reviewed,
        ))
        await store.send(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: .customFood,
            sessionGeneration: generation + 1,
            draft: reviewed,
        )))).finish()
        XCTAssertNil(store.state.editor)
        XCTAssertFalse(store.state.isReviewPresented)
    }

    func testAdHocLoggedEventIsForwardedWithAuthoritativeRows() async throws {
        let reviewed = try draft(purpose: .adHocLog)
        let state = try initialState(entry: .assistant(purpose: .adHocLog), accepted: reviewed)
        let store = makeStore(state: state)
        let expectedAdHoc = FoodLogCreateAdHoc.State(
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: store.state.presentationID,
            assistantDraft: reviewed,
            allowsSavingFood: false,
        )
        await store.send(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: .adHocLog,
            sessionGeneration: generation,
            draft: reviewed,
        )))) {
            $0.adHoc = expectedAdHoc
            $0.acceptedDraft = reviewed
            $0.isReviewPresented = true
        }.finish()
        XCTAssertNotNil(store.state.adHoc)

        let event = LibraryLoggedEvent(
            intentID: "intent-1",
            drafts: [],
            logs: [FoodLog(
                id: "log-1", logDate: date, mealSlot: .lunch,
                item: .adHoc(AdHocLogItemSnapshot(name: "Millet")),
                quantity: NutritionQuantity(amount: "100", unit: "g"),
            )],
            accountID: accountID,
            generation: generation,
            date: date,
            slot: .lunch,
            presentationID: state.presentationID,
        )
        await store.send(.adHoc(.delegate(.logged(event: event))))
        await store.receive(.delegate(.logged(event: event)))
        await store.receive(.delegate(.finished(
            generation: generation, presentationID: state.presentationID,
        )))
    }
}
