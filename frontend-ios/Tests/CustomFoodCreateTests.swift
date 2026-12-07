@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class CustomFoodCreateTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let generation: UInt64 = 42
    private let accountID = "account-a"

    private func draft(
        purpose: AssistantDraftPurpose = .customFood,
        servings: [AssistantDraftServing] = [],
    ) throws -> AssistantReviewedDraft {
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
                servings: servings,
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

    private func loadEditor(
        _ store: TestStore<CustomFoodCreate.State, CustomFoodCreate.Action>,
        requestID: UUID = UUID(0), servingStart: Int = 1,
    ) async {
        let reviewed = store.state.acceptedDraft
        await store.send(.editor(.load)) { $0.editor?.loadRequestID = requestID }
        await store.receive(.editor(.loadCompleted(
            requestID: requestID, context: store.state.editor!.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: nil)),
        ))) {
            $0.editor?.loadRequestID = nil
            $0.editor?.loadPhase = .loaded
            $0.editor?.nutrientEditor = .init(definitions: LibraryTestFixtures.definitions)
            if let reviewed {
                $0.editor?.hasAppliedInitialAssistantDraft = true
                $0.editor?.name = reviewed.name
                $0.editor?.brand = reviewed.brand ?? ""
                $0.editor?.categoriesText = reviewed.categories.joined(separator: ", ")
                $0.editor?.defaultQuantity = reviewed.defaultQuantity ?? ""
                $0.editor?.defaultUnit = reviewed.defaultUnit ?? ""
                $0.editor?.servings = reviewed.servings.enumerated().map {
                    .init(
                        id: UUID($0.offset + servingStart).uuidString.lowercased(),
                        unit: $0.element.unit,
                        gramsPerUnit: ServingAmountText.normalizedLoaded($0.element.gramsPerUnit),
                    )
                }
                $0.editor?.isDirty = true
                $0.editor?.nutrientEditor = .init(
                    definitions: LibraryTestFixtures.definitions,
                    initial: reviewed.per100gNutrients(unitsByCode: Dictionary(
                        uniqueKeysWithValues: LibraryTestFixtures.definitions.map { ($0.code, $0.unit) },
                    ))!,
                )
            }
        }
    }

    private func acceptAgain(
        _ store: TestStore<CustomFoodCreate.State, CustomFoodCreate.Action>, reviewed: AssistantReviewedDraft,
    ) async {
        await store.send(.assistant(.assistant(.resumeDraftReview))) {
            $0.assistant?.assistant.draft = .ready(reviewed, accepted: false)
        }
        await store.send(.assistant(.assistant(.acceptDraft))) {
            $0.assistant?.assistant.draft = .ready(reviewed, accepted: true)
        }
        await store.receive(.assistant(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: reviewed.purpose, sessionGeneration: generation, draft: reviewed,
        )))))
        await store.receive(.assistant(.delegate(.acceptedReviewedDraft(
            purpose: reviewed.purpose, sessionGeneration: generation, draft: reviewed,
        )))) {
            if reviewed.purpose == .customFood {
                $0.editor = FoodEditor.State(
                    mode: .create, accountID: self.accountID, generation: self.generation,
                    presentationID: store.state.presentationID, assistantDraft: reviewed, isAssistantReview: true,
                )
            } else {
                $0.adHoc = FoodLogCreateAdHoc.State(
                    accountID: self.accountID, generation: self.generation, today: self.date,
                    logContext: store.state.logContext, presentationID: store.state.presentationID,
                    assistantDraft: reviewed, allowsSavingFood: false,
                )
            }
            $0.acceptedDraft = reviewed
            $0.isReviewPresented = true
        }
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
            isAssistantReview: true,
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
        XCTAssertEqual(store.state.editor?.titleKey, "library.editor.review.title")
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

    func testAssistantDraftServingsAreNormalizedWhenTheEditorLoads() async throws {
        let reviewed = try draft(servings: [
            .init(unit: "portion", gramsPerUnit: "12.345"),
            .init(unit: "cup", gramsPerUnit: "50.00"),
        ])
        let store = try makeStore(state: initialState(
            entry: .assistant(purpose: .customFood), accepted: reviewed,
        ))
        await acceptAgain(store, reviewed: reviewed)
        await loadEditor(store)
        XCTAssertEqual(store.state.editor?.servings.map(\.unit), ["portion", "cup"])
        XCTAssertEqual(store.state.editor?.servings.map(\.gramsPerUnit), ["12.35", "50"])
        XCTAssertEqual(store.state.editor?.isDirty, true)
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

    func testDiscardedAssistantReviewCanReacceptSameDraftWithoutKeepingEdits() async throws {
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
            isAssistantReview: true,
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
        await loadEditor(store)
        await store.send(.editor(.nameChanged("My edited millet"))) {
            $0.editor?.isDirty = true
            $0.editor?.submitError = nil
            $0.editor?.name = "My edited millet"
        }
        await store.send(.editor(.discardTapped))
        await store.receive(.editor(.delegate(.discarded))) {
            $0.editor = nil
            $0.acceptedDraft = nil
            $0.isReviewPresented = false
        }
        await acceptAgain(store, reviewed: reviewed)
        await loadEditor(store, requestID: UUID(1))

        XCTAssertTrue(store.state.isReviewPresented)
        XCTAssertEqual(store.state.editor?.name, reviewed.name)
        XCTAssertEqual(store.state.editor?.titleKey, "library.editor.review.title")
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
            nutrients: [
                .init(code: "CARBS_G", amount: "210", unit: "g"),
                .init(code: "ENERGY_KCAL", amount: "1050", unit: "kcal"),
                .init(code: "FAT_G", amount: "9", unit: "g"),
                .init(code: "PROTEIN_G", amount: "30", unit: "g"),
            ],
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

        XCTAssertFalse(
            store.state.isSheetDismissalLocked,
            "Dirty review Back must offer explicit discard before writing.",
        )
        await store.send(.adHoc(.nameChanged("Edited millet"))) { $0.adHoc?.name = "Edited millet" }
        await store.send(.reviewPresentedChanged(false))
        XCTAssertEqual(store.state.adHoc?.name, "Edited millet")
        XCTAssertEqual(store.state.acceptedDraft, reviewed)
        XCTAssertTrue(store.state.isReviewPresented)
        // Alert Cancel sends no discard action, so a subsequent pop must still
        // refuse to remove the draft. Only confirmed discard emits this action.
        await store.send(.reviewPresentedChanged(false))
        await store.send(.adHoc(.discardTapped))
        await store.receive(.adHoc(.delegate(.discarded))) {
            $0.isReviewPresented = false
            $0.adHoc = nil
            $0.acceptedDraft = nil
        }
        await acceptAgain(store, reviewed: reviewed)
        await store.send(.adHoc(.load)) { $0.adHoc?.loadRequestID = UUID(0) }
        await store.receive(.adHoc(.loadCompleted(
            requestID: UUID(0), context: context,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, units: [])),
        ))) {
            $0.adHoc?.loadRequestID = nil
            $0.adHoc?.loadPhase = .loaded
            $0.adHoc?.definitions = LibraryTestFixtures.definitions
            $0.adHoc?.units = [.init(code: "g", name: "Gram")]
            $0.adHoc?.name = reviewed.name
            $0.adHoc?.amount = "300"
            $0.adHoc?.portionWeightText = "300"
            $0.adHoc?.assistantPortionWeightGrams = 300
            $0.adHoc?.isDirty = true
            $0.adHoc?.nutrientEditor = NutrientEditorState(
                definitions: LibraryTestFixtures.definitions,
                initial: reviewed.scaledNutrientsForSuggestedLog(
                    unitsByCode: Dictionary(uniqueKeysWithValues: LibraryTestFixtures.definitions.map { (
                        $0.code,
                        $0.unit,
                    ) }),
                )!,
            )
        }
        store.dependencies.adHocLogClient.makeID = { "ai-ad-hoc" }
        store.dependencies.adHocLogClient.timeZoneIdentifier = { "UTC" }
        await store.send(.adHoc(.reviewRequested)) {
            $0.adHoc?.hasAttemptedReview = true
            $0.adHoc?.latestIssuedReviewID = review.id
            $0.adHoc?.latestIssuedReview = review
            $0.adHoc?.latestIssuedReviewContext = context
            $0.adHoc?.pendingReview = review
            $0.adHoc?.isReviewAlertPresented = true
        }
        await store.send(.adHoc(.reviewConfirmed(review: review, context: context))) {
            $0.adHoc?.pendingReview = nil
            $0.adHoc?.isReviewAlertPresented = false
            $0.adHoc?.confirmedReviewID = review.id
            $0.adHoc?.activeWriteRequestID = UUID(1)
            $0.adHoc?.activeWriteGeneration = generation
            $0.adHoc?.activeWriteAccountID = accountID
            $0.adHoc?.submissionState = .submitting
        }
        XCTAssertTrue(store.state.isSheetDismissalLocked, "The presenting stack must refuse a swipe during the write.")
        await store.send(.adHoc(.discardTapped))
        await store.send(.reviewPresentedChanged(false))
        XCTAssertTrue(store.state.isReviewPresented, "Back must not close the review during the write.")

        release.yield(())
        await store.receive(.adHoc(.adHocCompleted(
            requestID: UUID(1), context: context, generation: generation, intentID: review.id,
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

    func testDirtyAssistantAdHocRequiresConfirmedDiscardBeforeSameDraftReentry() async throws {
        let reviewed = try draft(purpose: .adHocLog)
        let store = try makeStore(state: initialState(entry: .assistant(purpose: .adHocLog), accepted: reviewed))
        let writes = LockIsolated(0)
        store.dependencies.adHocLogClient.create = { _, _ in writes.withValue { $0 += 1 }; return "unexpected" }
        store.dependencies.adHocLogClient.log.submit = { _, _, _, completion in
            writes.withValue { $0 += 1 }
            completion(.success([]))
        }
        for requestID in [UUID(0), UUID(1)] {
            await acceptAgain(store, reviewed: reviewed)
            await store.send(.adHoc(.load)) { $0.adHoc?.loadRequestID = requestID }
            try await store.receive(.adHoc(.loadCompleted(
                requestID: requestID, context: XCTUnwrap(store.state.adHoc?.requestContext),
                result: .success(.init(definitions: LibraryTestFixtures.definitions, units: [])),
            ))) {
                $0.adHoc?.loadRequestID = nil
                $0.adHoc?.loadPhase = .loaded
                $0.adHoc?.definitions = LibraryTestFixtures.definitions
                $0.adHoc?.units = [.init(code: "g", name: "Gram")]
                $0.adHoc?.name = reviewed.name
                $0.adHoc?.amount = "300"
                $0.adHoc?.portionWeightText = "300"
                $0.adHoc?.assistantPortionWeightGrams = 300
                $0.adHoc?.isDirty = true
                $0.adHoc?.nutrientEditor = .init(
                    definitions: LibraryTestFixtures.definitions,
                    initial: reviewed.scaledNutrientsForSuggestedLog(unitsByCode: Dictionary(
                        uniqueKeysWithValues: LibraryTestFixtures.definitions.map { ($0.code, $0.unit) },
                    ))!,
                )
            }
            XCTAssertEqual(store.state.adHoc?.name, reviewed.name)
            XCTAssertEqual(store.state.adHoc?.amount, "300")
            XCTAssertEqual(store.state.adHoc?.nutrientEditor.amount(for: "ENERGY_KCAL"), "1050")
            XCTAssertEqual(writes.value, 0)
            if requestID == UUID(0) {
                await store.send(.adHoc(.nameChanged("Discarded edit"))) { $0.adHoc?.name = "Discarded edit" }
                await store.send(.adHoc(.nutrientAmountChanged(code: "ENERGY_KCAL", amount: "999"))) {
                    $0.adHoc?.nutrientEditor.setAmount("999", for: "ENERGY_KCAL")
                }
                let edited = store.state.adHoc
                await store.send(.reviewPresentedChanged(false))
                XCTAssertEqual(store.state.adHoc, edited)
                XCTAssertTrue(store.state.isReviewPresented)
                XCTAssertEqual(store.state.acceptedDraft, reviewed)
                // Canceling the view-local alert emits nothing; draft stays.
                await store.send(.reviewPresentedChanged(false))
                XCTAssertEqual(store.state.adHoc, edited)
                await store.send(.adHoc(.discardTapped))
                await store.receive(.adHoc(.delegate(.discarded))) {
                    $0.adHoc = nil
                    $0.acceptedDraft = nil
                    $0.isReviewPresented = false
                }
                XCTAssertEqual(store.state.assistant?.assistant.reviewedDraft, reviewed)
                XCTAssertEqual(writes.value, 0)
            }
        }
        await store.finish()
        XCTAssertEqual(writes.value, 0)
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

    private func fillManualEditor(_ store: TestStore<CustomFoodCreate.State, CustomFoodCreate.Action>) async {
        await store.send(.editor(.nameChanged("Manual"))) {
            $0.editor?.name = "Manual"
            $0.editor?.isDirty = true
        }
        for (code, value) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"), ("CARBS_G", "10"), ("FAT_G", "2")] {
            await store.send(.editor(.nutrientAmountChanged(code: code, amount: value))) {
                $0.editor?.nutrientEditor.setAmount(value, for: code)
            }
        }
    }

    func testManualEditorDirtyAndSavingLockSheetAndDiscardFinishes() async throws {
        let store = try makeStore(state: initialState(entry: .editor))
        await loadEditor(store)
        XCTAssertEqual(store.state.editor?.titleKey, "library.editor.create.title")
        XCTAssertFalse(store.state.isSheetDismissalLocked)
        await fillManualEditor(store)
        XCTAssertTrue(store.state.isSheetDismissalLocked)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let writes = LockIsolated(0)
        store.dependencies.customFoodEditorClient.create = { _, _ in
            writes.withValue { $0 += 1 }
            for await _ in gate {
                break
            }
            return "food-1"
        }
        await store.send(.editor(.submit)) {
            $0.editor?.hasAttemptedSubmit = true
            $0.editor?.isSaving = true
            $0.editor?.saveRequestID = UUID(1)
        }
        XCTAssertFalse(try XCTUnwrap(store.state.editor?.hasUnsavedChanges))
        XCTAssertTrue(store.state.isSheetDismissalLocked)
        await store.send(.editor(.discardTapped))
        release.finish()
        try await store.receive(.editor(.saveCompleted(
            requestID: UUID(1), context: XCTUnwrap(store.state.editor?.requestContext),
            generation: generation, result: .success("food-1"),
        ))) {
            $0.editor?.saveRequestID = nil
            $0.editor?.isSaving = false
            $0.editor?.savedFoodID = "food-1"
            $0.editor?.isDirty = false
        }
        await store.receive(.editor(.delegate(.saved(
            id: "food-1", generation: generation, presentationID: store.state.presentationID,
        ))))
        await store.receive(.delegate(.foodSaved(
            id: "food-1", generation: generation, presentationID: store.state.presentationID,
        )))
        await store.receive(.delegate(.finished(generation: generation, presentationID: store.state.presentationID)))
        XCTAssertEqual(writes.value, 1)

        let discarded = try makeStore(state: initialState(entry: .editor))
        discarded.dependencies.customFoodEditorClient.create = { _, _ in XCTFail("No POST"); return "wrong" }
        await loadEditor(discarded)
        await fillManualEditor(discarded)
        await discarded.send(.editor(.discardTapped))
        await discarded.receive(.editor(.delegate(.discarded)))
        await discarded.receive(.delegate(.finished(
            generation: generation, presentationID: discarded.state.presentationID,
        )))
    }

    func testAssistantReviewDiscardPopsReviewWithoutFinishingTask() async throws {
        let reviewed = try draft()
        let store = try makeStore(state: initialState(entry: .assistant(purpose: .customFood), accepted: reviewed))
        store.dependencies.customFoodEditorClient.create = { _, _ in XCTFail("No POST"); return "wrong" }
        await acceptAgain(store, reviewed: reviewed)
        await loadEditor(store)
        XCTAssertEqual(store.state.editor?.titleKey, "library.editor.review.title")
        await store.send(.editor(.nameChanged("Discard me"))) { $0.editor?.name = "Discard me" }
        await store.send(.editor(.discardTapped))
        await store.receive(.editor(.delegate(.discarded))) {
            $0.editor = nil
            $0.acceptedDraft = nil
            $0.isReviewPresented = false
        }
        XCTAssertEqual(store.state.assistant?.assistant.reviewedDraft, reviewed)
        await acceptAgain(store, reviewed: reviewed)
        await loadEditor(store, requestID: UUID(1))
        XCTAssertEqual(store.state.editor?.name, reviewed.name)
        XCTAssertEqual(store.state.editor?.titleKey, "library.editor.review.title")
        await store.finish()
    }

    func testSavingAssistantEditorCannotPopReviewBeforeCompletion() async throws {
        let reviewed = try draft()
        let setup = try makeStore(state: initialState(entry: .assistant(purpose: .customFood), accepted: reviewed))
        await acceptAgain(setup, reviewed: reviewed)
        await loadEditor(setup)
        await setup.finish()
        let state = setup.state
        let mailbox = LockIsolated<CustomFoodCreate.Action?>(nil)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let writes = LockIsolated(0)
        let store = TestStore(initialState: state) {
            DeliveryMailbox(feature: CustomFoodCreate(), mailbox: mailbox) {
                if case .editor(.delegate(.saved)) = $0 {
                    true
                } else {
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.customFoodEditorClient.create = { _, _ in
                writes.withValue { $0 += 1 }
                for await _ in gate {
                    break
                }
                return "food-1"
            }
        }
        await store.send(.feature(.editor(.submit))) {
            $0.editor?.hasAttemptedSubmit = true
            $0.editor?.isSaving = true
            $0.editor?.saveRequestID = UUID(0)
        }
        XCTAssertTrue(store.state.isSheetDismissalLocked)
        await store.send(.feature(.reviewPresentedChanged(false)))
        await store.send(.feature(.editor(.discardTapped)))
        release.finish()
        try await store.receive(\.feature, .editor(.saveCompleted(
            requestID: UUID(0), context: XCTUnwrap(state.editor?.requestContext),
            generation: generation, result: .success("food-1"),
        ))) {
            $0.editor?.saveRequestID = nil
            $0.editor?.isSaving = false
            $0.editor?.savedFoodID = "food-1"
            $0.editor?.isDirty = false
        }
        await store.receive(\.mailbox)
        XCTAssertTrue(try XCTUnwrap(store.state.editor?.isLeaveGuarded))
        await store.send(.feature(.reviewPresentedChanged(false)))
        await store.send(.feature(.editor(.discardTapped)))
        await store.send(.feature(.editor(.nameChanged("late"))))
        await store.send(.feature(.editor(.submit)))
        await store.send(.replay)
        await store.receive(\.feature, .delegate(.foodSaved(
            id: "food-1", generation: generation, presentationID: state.presentationID,
        )))
        await store.receive(\.feature, .delegate(.finished(
            generation: generation, presentationID: state.presentationID,
        )))
        XCTAssertEqual(writes.value, 1)
    }

    func testCleanAssistantReviewPopClearsDraftForFoodAndAdHocReentry() async throws {
        for purpose in [AssistantDraftPurpose.customFood, .adHocLog] {
            let reviewed = try draft(purpose: purpose)
            let store = try makeStore(state: initialState(entry: .assistant(purpose: purpose), accepted: reviewed))
            await acceptAgain(store, reviewed: reviewed)
            let (gate, release) = AsyncStream<Void>.makeStream()
            store.dependencies.customFoodEditorClient.definitions = { _ in
                for await _ in gate {
                    break
                }
                return LibraryTestFixtures.definitions
            }
            store.dependencies.adHocLogClient.definitions = { _ in
                for await _ in gate {
                    break
                }
                return LibraryTestFixtures.definitions
            }
            let task: TestStoreTask = if purpose == .customFood {
                await store.send(.editor(.load)) { $0.editor?.loadRequestID = UUID(0) }
            } else {
                await store.send(.adHoc(.load)) { $0.adHoc?.loadRequestID = UUID(0) }
            }
            await store.send(.reviewPresentedChanged(false)) {
                $0.editor = nil
                $0.adHoc = nil
                $0.acceptedDraft = nil
                $0.isReviewPresented = false
            }
            release.finish()
            await task.finish()
            await acceptAgain(store, reviewed: reviewed)
            XCTAssertEqual(store.state.assistant?.assistant.reviewedDraft, reviewed)
            XCTAssertTrue(store.state.isReviewPresented)
            XCTAssertNil(store.state.editor?.loadRequestID)
            XCTAssertNil(store.state.adHoc?.loadRequestID)
            if purpose == .customFood {
                await loadEditor(store, requestID: UUID(1))
                XCTAssertEqual(store.state.editor?.name, reviewed.name)
            } else {
                await store.send(.adHoc(.load)) { $0.adHoc?.loadRequestID = UUID(1) }
                try await store.receive(.adHoc(.loadCompleted(
                    requestID: UUID(1), context: XCTUnwrap(store.state.adHoc?.requestContext),
                    result: .success(.init(definitions: LibraryTestFixtures.definitions, units: [])),
                ))) {
                    $0.adHoc?.loadRequestID = nil
                    $0.adHoc?.loadPhase = .loaded
                    $0.adHoc?.definitions = LibraryTestFixtures.definitions
                    $0.adHoc?.units = [.init(code: "g", name: "Gram")]
                    $0.adHoc?.name = reviewed.name
                    $0.adHoc?.amount = "300"
                    $0.adHoc?.portionWeightText = "300"
                    $0.adHoc?.assistantPortionWeightGrams = 300
                    $0.adHoc?.isDirty = true
                    $0.adHoc?.nutrientEditor = .init(
                        definitions: LibraryTestFixtures.definitions,
                        initial: reviewed.scaledNutrientsForSuggestedLog(unitsByCode: Dictionary(
                            uniqueKeysWithValues: LibraryTestFixtures.definitions.map { ($0.code, $0.unit) },
                        ))!,
                    )
                }
                XCTAssertEqual(store.state.adHoc?.name, reviewed.name)
                await store.finish()
                try await assertAdHocDeliveryGuard(state: store.state)
            }
        }
    }

    private func assertAdHocDeliveryGuard(state: CustomFoodCreate.State) async throws {
        let mailbox = LockIsolated<CustomFoodCreate.Action?>(nil)
        let log = FoodLog(
            id: "delivered-log", logDate: date, mealSlot: .lunch,
            item: .adHoc(.init(name: "Millet")), quantity: .init(amount: "300", unit: "g"),
        )
        let store = TestStore(initialState: state) {
            DeliveryMailbox(feature: CustomFoodCreate(), mailbox: mailbox) {
                if case .adHoc(.delegate(.logged)) = $0 {
                    true
                } else {
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.adHocLogClient.timeZoneIdentifier = { "UTC" }
            $0.adHocLogClient.makeID = { "delivery-review" }
            $0.adHocLogClient.log = LibraryLogClient(
                submit: { _, _, _, completion in completion(.success([log])) },
                isCurrentOwner: { _, _ in true },
            )
        }
        let draft = try state.adHoc!.formValues().validate(timeZone: "UTC").get()
        let context = state.adHoc!.requestContext
        let review = AdHocReview(
            id: "delivery-review", mode: .logOnly, name: "Millet", amount: "300", unit: "g",
            date: date, mealSlot: .lunch, draft: draft, customFood: nil, logIntent: nil,
        )
        await store.send(.feature(.adHoc(.reviewRequested))) {
            $0.adHoc?.hasAttemptedReview = true
            $0.adHoc?.latestIssuedReviewID = review.id
            $0.adHoc?.latestIssuedReview = review
            $0.adHoc?.latestIssuedReviewContext = context
            $0.adHoc?.pendingReview = review
            $0.adHoc?.isReviewAlertPresented = true
        }
        await store.send(.feature(.adHoc(.reviewConfirmed(review: review, context: context)))) {
            $0.adHoc?.pendingReview = nil
            $0.adHoc?.isReviewAlertPresented = false
            $0.adHoc?.confirmedReviewID = review.id
            $0.adHoc?.activeWriteRequestID = UUID(0)
            $0.adHoc?.activeWriteGeneration = self.generation
            $0.adHoc?.activeWriteAccountID = self.accountID
            $0.adHoc?.submissionState = .submitting
        }
        await store.receive(\.feature, .adHoc(.adHocCompleted(
            requestID: UUID(0), context: context, generation: generation, intentID: review.id,
            date: date, slot: .lunch, drafts: [draft], result: .success([log]),
        ))) {
            $0.adHoc?.activeWriteRequestID = nil
            $0.adHoc?.isDirty = false
            $0.adHoc?.submissionState = .completed(logID: log.id)
        }
        await store.receive(\.mailbox)
        await store.send(.feature(.adHoc(.discardTapped)))
        await store.send(.feature(.reviewPresentedChanged(false)))
        XCTAssertTrue(store.state.isReviewPresented)
        XCTAssertNotNil(store.state.adHoc)
        await store.send(.replay)
        let event = LibraryLoggedEvent(
            intentID: review.id, drafts: [draft], logs: [log], accountID: accountID,
            generation: generation, date: date, slot: .lunch, presentationID: state.presentationID,
        )
        await store.receive(\.feature, .delegate(.logged(event: event)))
        await store.receive(\.feature, .delegate(.finished(
            generation: generation, presentationID: state.presentationID,
        )))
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
