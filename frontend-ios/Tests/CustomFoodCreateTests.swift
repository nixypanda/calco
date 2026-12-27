@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class CustomFoodCreateTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let generation: UInt64 = 42
    private let accountID = "account-a"

    private func makeStore(
        state: CustomFoodCreate.State,
    ) -> TestStore<CustomFoodCreate.State, CustomFoodCreate.Action> {
        TestStore(initialState: state) {
            CustomFoodCreate()
        } withDependencies: {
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
    ) throws -> CustomFoodCreate.State {
        CustomFoodCreate.State(
            entry: entry,
            accountID: accountID,
            generation: generation,
            today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
        )
    }

    private func loadEditor(
        _ store: TestStore<CustomFoodCreate.State, CustomFoodCreate.Action>,
        requestID: UUID = UUID(0), servingStart _: Int = 1,
    ) async {
        await store.send(.editor(.load)) { $0.editor?.loadRequestID = requestID }
        await store.receive(.editor(.loadCompleted(
            requestID: requestID, context: store.state.editor!.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: nil)),
        ))) {
            $0.editor?.loadRequestID = nil
            $0.editor?.loadPhase = .loaded
            $0.editor?.nutrientEditor = .init(definitions: LibraryTestFixtures.definitions)
        }
    }

    @Test func barcodeManualEntryLogOnlyLogsAdHocWithoutCatalogCreate() async throws {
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
        #expect(try #require(store.state.adHoc).allowsSavingFood)
        #expect(store.state.adHoc?.mode == .logOnly)
        store.dependencies.customFoodEditorClient.create = { _, _ in
            Issue.record("Cannot save a barcode recovery to the catalog")
            return "unexpected"
        }
        store.dependencies.adHocLogClient = FoodLogCreateAdHoc.Client(
            definitions: { _ in [] }, units: { _ in [] },
            create: { _, _ in Issue.record("Barcode recovery must remain one-off"); return "unexpected" },
            log: LibraryLogClient(
                submit: { drafts, account, actualGeneration, completion in
                    #expect(account == accountID)
                    #expect(actualGeneration == generation)
                    submissions.withValue { $0 += drafts }
                    completion(.success([log]))
                },
                isCurrentOwner: { _, _ in true },
            ),
            timeZoneIdentifier: { "UTC" }, makeID: { "intent-1" },
        )
        #expect(store.state.editor == nil)
        #expect(!store.state.isSheetDismissalLocked)
        await store.send(.adHoc(.nameChanged("Millet"))) {
            $0.adHoc?.name = "Millet"
            $0.adHoc?.isDirty = true
        }
        #expect(store.state.isSheetDismissalLocked, "The manual root must confirm discard when dirty.")
        for (code, amount) in [
            (NutrientCodes.energyKcal, "350"), (NutrientCodes.proteinG, "10"),
            (NutrientCodes.carbsG, "70"), (NutrientCodes.fatG, "3"),
        ] {
            await store.send(.adHoc(.nutrientAmountChanged(code: code, amount: amount))) {
                $0.adHoc?.nutrientEditor.setAmount(amount, for: code)
            }
        }
        let context = try #require(store.state.adHoc).requestContext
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
        #expect(submissions.value.isEmpty)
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
        #expect(submissions.value == [draft])
    }

    @Test func adHocReviewRefusesDismissalUntilDelivered() async throws {
        let generation = generation
        let accountID = accountID
        var state = try initialState(entry: .adHocLog)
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
            presentationID: state.presentationID, allowsSavingFood: true,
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
        #expect(try #require(store.state.adHoc).allowsSavingFood)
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

        await store.send(.adHoc(.reviewConfirmed(review: review, context: context))) {
            $0.adHoc?.pendingReview = nil
            $0.adHoc?.isReviewAlertPresented = false
            $0.adHoc?.confirmedReviewID = review.id
            $0.adHoc?.activeWriteRequestID = UUID(0)
            $0.adHoc?.activeWriteGeneration = generation
            $0.adHoc?.activeWriteAccountID = accountID
            $0.adHoc?.submissionState = .submitting
        }
        #expect(store.state.isLeaveLocked)
        await store.send(.adHoc(.discardTapped))

        release.yield(())
        await store.receive(.adHoc(.adHocCompleted(
            requestID: UUID(0), context: context, generation: generation, intentID: review.id,
            date: date, slot: .lunch, drafts: [draft], result: .success([log]),
        ))) {
            $0.adHoc?.activeWriteRequestID = nil
            $0.adHoc?.isDirty = false
            $0.adHoc?.submissionState = .completed(logID: log.id)
        }
        #expect(store.state.isSheetDismissalLocked, "Completion is not yet delivery to the host.")
        await store.receive(.adHoc(.delegate(.logged(event: event))))
        await store.receive(.delegate(.logged(event: event)))
        await store.receive(.delegate(.finished(generation: generation, presentationID: state.presentationID)))
    }

    @Test func barcodeManualEntrySaveAndLogRoutesLoggedAndFinished() async throws {
        let definitions = LibraryTestFixtures.definitions
        let log = FoodLog(
            id: "saved-food-log", logDate: date, mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Millet")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        var state = try initialState(entry: .adHocLog)
        var adHoc = FoodLogCreateAdHoc.State(
            accountID: accountID, generation: generation, today: date,
            logContext: LibraryLogContext(date: date, mealSlot: .lunch),
            presentationID: state.presentationID,
        )
        adHoc.loadPhase = .loaded
        adHoc.definitions = definitions
        adHoc.units = [FoodUnit(code: "g", name: "Gram", kind: "mass")]
        adHoc.name = "Millet"
        adHoc.amount = "100"
        adHoc.unit = "g"
        adHoc.mode = .saveAndLog
        adHoc.categoriesText = "Grain"
        adHoc.servings = [ServingEditorRow(id: "row-1", unit: "slice", gramsPerUnit: "25")]
        adHoc.isDirty = true
        adHoc.nutrientEditor = NutrientEditorState(
            definitions: definitions,
            initial: [
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "10", unit: "g"),
                NutrientAmountValue(code: "CARBS_G", amount: "70", unit: "g"),
                NutrientAmountValue(code: "FAT_G", amount: "3", unit: "g"),
            ],
        )
        state.adHoc = adHoc
        let createRequests = LockIsolated<[CustomFoodWriteRequest]>([])
        let logSubmissions = LockIsolated<[[LogSubmissionDraft]]>([])
        let store = makeStore(state: state)
        store.dependencies.adHocLogClient = FoodLogCreateAdHoc.Client(
            definitions: { _ in LibraryTestFixtures.definitions },
            units: { _ in [] },
            create: { _, request in
                createRequests.withValue { $0.append(request) }
                return "food-1"
            },
            log: LibraryLogClient(
                submit: { drafts, _, _, completion in
                    logSubmissions.withValue { $0.append(drafts) }
                    completion(.success([log]))
                },
                isCurrentOwner: { _, _ in true },
            ),
            timeZoneIdentifier: { "Asia/Kolkata" },
            makeID: { "review-1" },
        )
        let context = try #require(store.state.adHoc).requestContext
        let expectedCustomFood = CustomFoodWriteRequest(
            name: "Millet",
            brand: nil,
            categories: ["grain"],
            defaultQuantity: 100,
            defaultUnit: "g",
            nutrients: [
                CustomFoodNutrientWrite(code: "ENERGY_KCAL", amountPer100g: 350),
                CustomFoodNutrientWrite(code: "PROTEIN_G", amountPer100g: 10),
                CustomFoodNutrientWrite(code: "CARBS_G", amountPer100g: 70),
                CustomFoodNutrientWrite(code: "FAT_G", amountPer100g: 3),
            ],
            servings: [CustomFoodServingWrite(unit: "slice", gramsPerUnit: 25)],
        )
        let expectedIntent = SavedFoodLogIntent(
            date: date, mealSlot: .lunch, amount: "100", unit: "g",
            notes: nil, timeZone: "Asia/Kolkata",
        )
        let draft = LogSubmissionDraft(
            item: .adHoc(name: "Millet", brand: nil), date: date, mealSlot: .lunch,
            amount: "100", unit: "g", notes: nil, timeZone: "Asia/Kolkata",
            nutrients: [
                NutrientAmountValue(code: "CARBS_G", amount: "70", unit: "g"),
                NutrientAmountValue(code: "ENERGY_KCAL", amount: "350", unit: "kcal"),
                NutrientAmountValue(code: "FAT_G", amount: "3", unit: "g"),
                NutrientAmountValue(code: "PROTEIN_G", amount: "10", unit: "g"),
            ],
        )
        let expectedReview = AdHocReview(
            id: "review-1", mode: .saveAndLog, name: "Millet", amount: "100", unit: "g",
            date: date, mealSlot: .lunch, draft: draft,
            customFood: expectedCustomFood, logIntent: expectedIntent,
        )
        await store.send(.adHoc(.reviewRequested)) {
            $0.adHoc?.hasAttemptedReview = true
            $0.adHoc?.formError = nil
            $0.adHoc?.pendingReview = expectedReview
            $0.adHoc?.latestIssuedReview = expectedReview
            $0.adHoc?.latestIssuedReviewID = "review-1"
            $0.adHoc?.latestIssuedReviewContext = context
            $0.adHoc?.isReviewAlertPresented = true
            $0.adHoc?.confirmedReviewID = nil
            $0.adHoc?.cancelledReviewID = nil
        }
        await store.send(.adHoc(.reviewConfirmed(review: expectedReview, context: context))) {
            $0.adHoc?.pendingReview = nil
            $0.adHoc?.isReviewAlertPresented = false
            $0.adHoc?.formError = nil
            $0.adHoc?.confirmedReviewID = "review-1"
            $0.adHoc?.activeWriteRequestID = UUID(0)
            $0.adHoc?.activeWriteGeneration = self.generation
            $0.adHoc?.activeWriteAccountID = self.accountID
            $0.adHoc?.isSavingFood = true
        }
        await store.receive(.adHoc(.foodCreated(
            requestID: UUID(0), context: context, generation: generation,
            intentID: "review-1", name: "Millet", intent: expectedIntent,
            result: .success("food-1"),
        ))) {
            $0.adHoc?.activeWriteRequestID = UUID(1)
            $0.adHoc?.isSavingFood = false
            $0.adHoc?.savedFoodID = "food-1"
            $0.adHoc?.savedFoodName = "Millet"
            $0.adHoc?.savedLogIntent = expectedIntent
            $0.adHoc?.savedFoodIntentID = "review-1"
            $0.adHoc?.savedFoodLogState = .logging
            $0.adHoc?.isDirty = false
            $0.adHoc?.activeWriteGeneration = self.generation
            $0.adHoc?.activeWriteAccountID = self.accountID
        }
        let productDraft = expectedIntent.logSubmissionDraft(productID: "food-1")
        await store.receive(.adHoc(.savedLogCompleted(
            requestID: UUID(1), context: context, generation: generation,
            intentID: "review-1", intent: expectedIntent, drafts: [productDraft],
            result: .success([log]),
        ))) {
            $0.adHoc?.activeWriteRequestID = nil
            $0.adHoc?.savedFoodLogState = .logged(logID: "saved-food-log")
            $0.adHoc?.submissionState = .completed(logID: "saved-food-log")
            $0.adHoc?.isDirty = false
        }
        let event = LibraryLoggedEvent(
            intentID: "review-1", drafts: [productDraft], logs: [log],
            accountID: accountID, generation: generation, date: date, slot: .lunch,
            presentationID: state.presentationID,
        )
        await store.receive(.adHoc(.delegate(.logged(event: event))))
        await store.receive(.delegate(.logged(event: event)))
        await store.receive(.delegate(.finished(
            generation: generation, presentationID: state.presentationID,
        )))
        #expect(createRequests.value == [expectedCustomFood])
        #expect(logSubmissions.value == [[productDraft]])
        await store.finish()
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

    @Test func manualEditorDiscardFinishesTheTask() async throws {
        let store = try makeStore(state: initialState(entry: .editor))
        await loadEditor(store)
        #expect(store.state.editor?.titleKey == "library.editor.create.title")
        await fillManualEditor(store)
        #expect(store.state.isSheetDismissalLocked)
        await store.send(.editor(.discardTapped))
        await store.receive(.editor(.delegate(.discarded)))
        await store.receive(.delegate(.finished(
            generation: generation, presentationID: store.state.presentationID,
        )))
    }

    @Test func savingEditorCannotBeLeftBeforeCompletion() async throws {
        let setup = try makeStore(state: initialState(entry: .editor))
        await loadEditor(setup)
        await fillManualEditor(setup)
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
        #expect(store.state.isSheetDismissalLocked)
        await store.send(.feature(.editor(.discardTapped)))
        release.finish()
        try await store.receive(\.feature, .editor(.saveCompleted(
            requestID: UUID(0), context: #require(state.editor?.requestContext),
            generation: generation, result: .success("food-1"),
        ))) {
            $0.editor?.saveRequestID = nil
            $0.editor?.isSaving = false
            $0.editor?.savedFoodID = "food-1"
            $0.editor?.isDirty = false
        }
        await store.receive(\.mailbox)
        #expect(store.state.editor?.isLeaveGuarded == true)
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
        #expect(writes.value == 1)
    }
}
