import ComposableArchitecture
import Foundation
import SwiftUI
import UIKit

@Reducer
public struct FoodLogCreateAdHoc {
    public struct LoadPayload: Equatable, Sendable {
        public let definitions: [NutrientDefinition]
        public let units: [ProductUnit]
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let accountID: String
        public let sessionGeneration: UInt64
        public let today: LocalDiaryDate
        public let logContext: LibraryLogContext
        public let presentationID: UUID
        public let allowsSavingFood: Bool
        public let initialAssistantDraft: AssistantReviewedDraft?

        public var loadPhase: LibraryLoadState = .loading
        public var definitions: [NutrientDefinition] = []
        public var units: [FoodUnit] = []
        /// Server units as loaded, before per-row serving units are merged in.
        public var loadedUnits: [FoodUnit] = []
        public var submissionState: LibrarySubmissionState = .idle
        public var savedFoodLogState: SavedFoodLogState = .none
        public var isSavingFood = false
        public var formError: String?
        public var savedFoodID: String?
        public var savedFoodName: String?
        public var savedLogIntent: SavedFoodLogIntent?
        public var savedFoodIntentID: String?
        public var isDirty = false
        public var pendingReview: AdHocReview?
        /// Alert presentation is separate from confirmation authority: SwiftUI
        /// may clear the binding before (or after) the captured confirm action.
        public var isReviewAlertPresented = false
        public var hasAttemptedReview = false
        public var loadRequestID: UUID?

        public var name = ""
        public var brand = ""
        public var date: LocalDiaryDate
        public var mealSlot: MealSlot?
        public var amount = "100"
        public var unit = "g"
        public var notes = ""
        public var portionWeightText = ""
        public var categoriesText = ""
        public var servings: [ServingEditorRow] = []
        public var mode: AdHocSaveMode = .logOnly
        public var nutrientEditor = NutrientEditorState(definitions: [])

        public var assistantServingGrams: [String: Decimal] = [:]
        public var assistantPortionWeightGrams: Decimal?
        public var assistantQuantityNeedsReview = false
        public var latestIssuedReviewID: String?
        public var latestIssuedReview: AdHocReview?
        public var latestIssuedReviewContext: RequestContext?
        /// Accepted confirmations are single-use even if the same captured
        /// action is delivered again after a failure or completion.
        public var confirmedReviewID: String?
        /// An explicit Cancel permanently revokes the captured review, so a
        /// confirm action already in flight cannot revive it.
        public var cancelledReviewID: String?

        public var activeWriteRequestID: UUID?
        public var activeWriteGeneration: UInt64?
        public var activeWriteAccountID: String?
        var isAwaitingSessionExpiryDelivery = false

        public init(
            accountID: String,
            generation: UInt64,
            today: LocalDiaryDate,
            logContext: LibraryLogContext,
            presentationID: UUID = UUID(),
            assistantDraft: AssistantReviewedDraft? = nil,
            allowsSavingFood: Bool = true,
        ) {
            self.accountID = accountID
            sessionGeneration = generation
            self.today = today
            self.logContext = logContext
            self.presentationID = presentationID
            initialAssistantDraft = assistantDraft
            self.allowsSavingFood = allowsSavingFood
            date = min(logContext.date, today)
            mealSlot = logContext.mealSlot
        }

        public var isBusy: Bool {
            isSavingFood
                || submissionState == .submitting
                || savedFoodLogState == .logging
        }

        public var isSubmissionCompleted: Bool {
            if case .completed = submissionState {
                true
            } else {
                false
            }
        }

        var isWriteDeliveryLocked: Bool {
            isBusy || isSubmissionCompleted || isAwaitingSessionExpiryDelivery
        }

        public var isFormDisabled: Bool {
            isBusy || isSubmissionCompleted || savedFoodID != nil
        }

        public var hasUnsavedChanges: Bool {
            isDirty && savedFoodID == nil && !isBusy
        }

        public var canReview: Bool {
            guard case .loaded = loadPhase else { return false }
            return !isBusy && !isSubmissionCompleted && savedFoodID == nil
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                presentationID: presentationID,
            )
        }

        public func formValues() -> AdHocLogFormValues {
            AdHocLogFormValues(
                name: name,
                brand: brand,
                date: date,
                mealSlot: mealSlot,
                amount: amount,
                unit: unit,
                notes: notes,
                nutrientEditor: nutrientEditor,
            )
        }
    }

    public enum Action: Equatable, Sendable {
        case load
        case loadCompleted(requestID: UUID, context: RequestContext, result: Result<LoadPayload, LibraryFailure>)
        case nameChanged(String)
        case brandChanged(String)
        case amountChanged(String)
        case unitChanged(String)
        case notesChanged(String)
        case mealSlotChanged(MealSlot?)
        case dateChanged(LocalDiaryDate)
        case modeChanged(AdHocSaveMode)
        case portionWeightChanged(String)
        case categoriesChanged(String)
        case servingAdded
        case servingUpdated(id: String, unit: String?, gramsPerUnit: String?)
        case servingRemoved(id: String)
        case nutrientAmountChanged(code: String, amount: String)
        case nutrientAdded(code: String)
        case nutrientRemoved(code: String)
        case reviewRequested
        case discardTapped
        case reviewBindingCleared
        case reviewCancelled
        case reviewConfirmed(review: AdHocReview, context: RequestContext)
        case adHocCompleted(
            requestID: UUID,
            context: RequestContext,
            generation: UInt64,
            intentID: String,
            date: LocalDiaryDate,
            slot: MealSlot?,
            drafts: [LogSubmissionDraft],
            result: LogSubmissionServiceResult,
        )
        case foodCreated(
            requestID: UUID,
            context: RequestContext,
            generation: UInt64,
            intentID: String,
            name: String,
            intent: SavedFoodLogIntent,
            result: Result<String, LibraryFailure>,
        )
        case savedLogCompleted(
            requestID: UUID,
            context: RequestContext,
            generation: UInt64,
            intentID: String,
            intent: SavedFoodLogIntent,
            drafts: [LogSubmissionDraft],
            result: LogSubmissionServiceResult,
        )
        case retrySavedFoodLog
        case clearFormError
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case discarded
        case logged(event: LibraryLoggedEvent)
        case sessionExpired(generation: UInt64)
    }

    public struct Client: Sendable {
        public var definitions: @Sendable (RequestContext) async throws -> [NutrientDefinition]
        public var units: @Sendable (RequestContext) async throws -> [ProductUnit]
        public var create: @Sendable (RequestContext, CustomFoodWriteRequest) async throws -> String
        public var log: LibraryLogClient
        public var timeZoneIdentifier: @Sendable () -> String
        public var makeID: @Sendable () -> String

        public init(
            definitions: @escaping @Sendable (RequestContext) async throws -> [NutrientDefinition],
            units: @escaping @Sendable (RequestContext) async throws -> [ProductUnit],
            create: @escaping @Sendable (RequestContext, CustomFoodWriteRequest) async throws -> String,
            log: LibraryLogClient,
            timeZoneIdentifier: @escaping @Sendable () -> String = { TimeZone.current.identifier },
            makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
        ) {
            self.definitions = definitions
            self.units = units
            self.create = create
            self.log = log
            self.timeZoneIdentifier = timeZoneIdentifier
            self.makeID = makeID
        }

        public static func live(
            service: any LibraryServicing,
            log: LibraryLogClient,
            isCurrent: @escaping RequestContextGuard,
        ) -> Self {
            @Sendable func guardContext(_ context: RequestContext) async throws {
                guard await isCurrent(context) else { throw RequestContextError.stale }
            }
            return Self(
                definitions: { context in
                    try await guardContext(context)
                    return try await service.nutrientDefinitions()
                },
                units: { context in
                    try await guardContext(context)
                    return try await service.units()
                },
                create: { context, request in
                    try await guardContext(context)
                    return try await service.createCustomFood(request)
                },
                log: log,
            )
        }
    }

    @Dependency(\.adHocLogClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .load:
                let requestID = uuid()
                state.loadRequestID = requestID
                state.loadPhase = .loading
                state.formError = nil
                state.assistantServingGrams = [:]
                state.assistantPortionWeightGrams = nil
                state.assistantQuantityNeedsReview = false
                let context = state.requestContext
                let client = client
                return .run { send in
                    do {
                        async let definitionsTask = client.definitions(context)
                        async let unitsTask = client.units(context)
                        let payload = try await (definitionsTask, unitsTask)
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .success(LoadPayload(
                                definitions: payload.0, units: payload.1,
                            )),
                        ))
                    } catch {
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .failure(LibraryFailure.map(error)),
                        ))
                    }
                }
            case let .loadCompleted(requestID, context, result):
                guard state.loadRequestID == requestID,
                      context == state.requestContext else { return .none }
                state.loadRequestID = nil
                switch result {
                case let .success(payload):
                    state.definitions = payload.definitions
                    var foodUnits = payload.units.map {
                        FoodUnit(code: $0.code, name: $0.name, kind: $0.kind)
                    }
                    if !foodUnits.contains(where: { $0.code == "g" }) {
                        foodUnits.insert(FoodUnit(code: "g", name: "Gram"), at: 0)
                    }
                    state.loadedUnits = foodUnits
                    state.units = foodUnits
                    state.nutrientEditor = NutrientEditorState(
                        definitions: payload.definitions,
                    )
                    if !state.units.contains(where: { $0.code == state.unit }) {
                        state.unit = "g"
                    }
                    state.isDirty = false
                    state.loadPhase = .loaded
                    if let draft = state.initialAssistantDraft,
                       draft.purpose == .adHocLog,
                       !applyAssistantDraft(draft, state: &state)
                    {
                        state.formError = String(localized: "library.assistant.prefillFailed")
                    }
                case let .failure(failure):
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                    state.loadPhase = .failed(failure.message, pose: .from(failure))
                }
                return .none
            case let .nameChanged(value):
                markDirty(&state)
                state.name = value
            case let .brandChanged(value):
                markDirty(&state)
                state.brand = value
            case let .amountChanged(value):
                guard value != state.amount else { return .none }
                state.isDirty = true
                state.formError = nil
                state.amount = value
                assistantAmountDidChange(&state)
            case let .unitChanged(value):
                guard value != state.unit else { return .none }
                state.isDirty = true
                state.formError = nil
                state.unit = value
                assistantUnitDidChange(&state)
            case let .notesChanged(value):
                markDirty(&state)
                state.notes = value
            case let .mealSlotChanged(slot):
                markDirty(&state)
                state.mealSlot = slot
            case let .dateChanged(date):
                guard date != state.date else { return .none }
                markDirty(&state)
                state.date = min(date, state.today)
            case let .modeChanged(mode):
                guard state.allowsSavingFood || mode == .logOnly else { return .none }
                markDirty(&state)
                state.mode = mode
            case let .portionWeightChanged(value):
                guard value != state.portionWeightText else { return .none }
                state.isDirty = true
                state.formError = nil
                state.portionWeightText = value
                assistantPortionWeightDidChange(&state)
            case let .categoriesChanged(value):
                guard state.canReview else { return .none }
                markDirty(&state)
                state.categoriesText = value
            case .servingAdded:
                guard state.canReview else { return .none }
                state.servings.append(ServingEditorRow(id: uuid().uuidString.lowercased()))
                markDirty(&state)
                rebuildUnits(&state)
                resolveDisappearedUnit(&state)
            case let .servingUpdated(id, unit, gramsPerUnit):
                guard state.canReview,
                      let index = state.servings.firstIndex(where: { $0.id == id })
                else { return .none }
                var didChange = false
                var changedGrams: Decimal?
                if let unit, unit != state.servings[index].unit {
                    state.servings[index].unit = unit
                    didChange = true
                }
                if let gramsPerUnit,
                   let sanitized = ServingAmountText.sanitizedInput(gramsPerUnit),
                   sanitized != state.servings[index].gramsPerUnit
                {
                    state.servings[index].gramsPerUnit = sanitized
                    didChange = true
                    if let grams = CatalogDecimal.parseNonNegative(sanitized), grams > 0 {
                        changedGrams = grams
                    }
                }
                guard didChange else { return .none }
                markDirty(&state)
                rebuildUnits(&state)
                if let changedGrams {
                    servingGramsChanged(changedGrams, rowIndex: index, state: &state)
                }
                resolveDisappearedUnit(&state)
            case let .servingRemoved(id):
                guard state.canReview else { return .none }
                state.servings.removeAll { $0.id == id }
                markDirty(&state)
                rebuildUnits(&state)
                resolveDisappearedUnit(&state)
            case let .nutrientAmountChanged(code, amount):
                guard state.canReview else { return .none }
                state.nutrientEditor.setAmount(amount, for: code)
                markDirty(&state)
            case let .nutrientAdded(code):
                guard state.canReview else { return .none }
                state.nutrientEditor.addOptional(code: code)
                markDirty(&state)
            case let .nutrientRemoved(code):
                guard state.canReview else { return .none }
                state.nutrientEditor.remove(code: code)
                markDirty(&state)
            case .discardTapped:
                guard !state.isWriteDeliveryLocked else { return .none }
                return .send(.delegate(.discarded))
            case .reviewRequested:
                return requestReview(&state)
            case .reviewBindingCleared:
                // Hiding the alert never changes the confirmation decision.
                // `pendingReview` stays authoritative until Confirm or Cancel
                // settles it, so binding/callback order cannot matter.
                state.isReviewAlertPresented = false
                return .none
            case .reviewCancelled:
                if let review = state.pendingReview {
                    state.cancelledReviewID = review.id
                }
                state.pendingReview = nil
                state.isReviewAlertPresented = false
                state.latestIssuedReviewID = nil
                state.latestIssuedReview = nil
                state.latestIssuedReviewContext = nil
                return .none
            case let .reviewConfirmed(review, context):
                guard state.allowsSavingFood || review.mode == .logOnly,
                      !state.isBusy,
                      !state.isSubmissionCompleted,
                      state.savedFoodID == nil,
                      review.id == state.latestIssuedReviewID,
                      state.latestIssuedReview.map({ $0 == review }) == true,
                      state.latestIssuedReviewContext.map({ $0 == context }) == true,
                      context == state.requestContext,
                      state.confirmedReviewID != review.id,
                      state.pendingReview == review,
                      state.cancelledReviewID != review.id else { return .none }

                let customFood: CustomFoodWriteRequest?
                let logIntent: SavedFoodLogIntent?
                switch review.mode {
                case .logOnly:
                    customFood = nil
                    logIntent = nil
                case .saveAndLog:
                    guard let food = review.customFood,
                          let intent = review.logIntent
                    else {
                        state.formError = String(localized: "library.adHoc.error.saveSetup")
                        return .none
                    }
                    customFood = food
                    logIntent = intent
                }

                state.pendingReview = nil
                state.isReviewAlertPresented = false
                state.formError = nil
                state.confirmedReviewID = review.id
                let requestID = uuid()
                state.activeWriteRequestID = requestID
                state.activeWriteGeneration = state.sessionGeneration
                state.activeWriteAccountID = state.accountID
                switch review.mode {
                case .logOnly:
                    state.submissionState = .submitting
                    return submitAdHoc(
                        requestID: requestID,
                        intentID: review.id,
                        draft: review.draft,
                        context: context,
                    )
                case .saveAndLog:
                    guard let customFood, let logIntent else { return .none }
                    state.isSavingFood = true
                    let client = client
                    let name = review.name
                    let generation = context.generation
                    return .run { send in
                        do {
                            let foodID = try await client.create(context, customFood)
                            await send(.foodCreated(
                                requestID: requestID,
                                context: context,
                                generation: generation,
                                intentID: review.id,
                                name: name,
                                intent: logIntent,
                                result: .success(foodID),
                            ))
                        } catch {
                            await send(.foodCreated(
                                requestID: requestID,
                                context: context,
                                generation: generation,
                                intentID: review.id,
                                name: name,
                                intent: logIntent,
                                result: .failure(LibraryFailure.map(error)),
                            ))
                        }
                    }
                }
            case let .adHocCompleted(requestID, context, generation, intentID, date, slot, drafts, result):
                guard Self.isCurrentWrite(requestID, context: context, generation: generation, state: state) else {
                    return .none
                }
                state.activeWriteRequestID = nil
                state.submissionState = handle(result)
                if case let .success(logs) = result {
                    state.isDirty = false
                    state.submissionState = .completed(logID: logs.first?.id)
                    return .send(.delegate(.logged(event: Self.event(
                        intentID: intentID,
                        drafts: drafts,
                        logs: logs,
                        date: date,
                        slot: slot,
                        state: state,
                    ))))
                }
                if case .failure(.unauthorized) = result {
                    state.isAwaitingSessionExpiryDelivery = true
                    return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                }
                return .none
            case let .foodCreated(requestID, context, generation, intentID, name, intent, result):
                guard Self.isCurrentWrite(requestID, context: context, generation: generation, state: state) else {
                    return .none
                }
                state.activeWriteRequestID = nil
                state.isSavingFood = false
                switch result {
                case let .success(foodID):
                    state.savedFoodID = foodID
                    state.savedFoodName = name
                    state.savedLogIntent = intent
                    state.savedFoodIntentID = intentID
                    state.isDirty = false
                    state.savedFoodLogState = .logging
                    let logRequestID = uuid()
                    state.activeWriteRequestID = logRequestID
                    state.activeWriteGeneration = state.sessionGeneration
                    state.activeWriteAccountID = state.accountID
                    return submitSavedFoodLog(
                        requestID: logRequestID,
                        intentID: intentID,
                        foodID: foodID,
                        intent: intent,
                        state: &state,
                    )
                case let .failure(failure):
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                    if case .uncertain = failure {
                        state.formError = String(
                            localized: "library.editor.create.uncertain",
                            defaultValue: """
                            CalCo couldn't confirm whether this food was saved. \
                            Check the library before trying again.
                            """,
                        )
                    } else {
                        state.formError = failure.message
                    }
                }
                return .none
            case let .savedLogCompleted(requestID, context, generation, intentID, intent, drafts, result):
                guard Self.isCurrentWrite(requestID, context: context, generation: generation, state: state) else {
                    return .none
                }
                state.activeWriteRequestID = nil
                switch result {
                case let .success(logs):
                    let logID = logs.first?.id
                    state.savedFoodLogState = .logged(logID: logID)
                    state.submissionState = .completed(logID: logID)
                    state.isDirty = false
                    return .send(.delegate(.logged(event: Self.event(
                        intentID: intentID,
                        drafts: drafts,
                        logs: logs,
                        date: intent.date,
                        slot: intent.mealSlot,
                        state: state,
                    ))))
                case let .failure(failure):
                    state.savedFoodLogState = .failed(message: Self.logFailureMessage(failure))
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                }
                return .none
            case .retrySavedFoodLog:
                guard let foodID = state.savedFoodID,
                      let intent = state.savedLogIntent,
                      let intentID = state.savedFoodIntentID,
                      case .failed = state.savedFoodLogState else { return .none }
                state.savedFoodLogState = .logging
                let requestID = uuid()
                state.activeWriteRequestID = requestID
                state.activeWriteGeneration = state.sessionGeneration
                state.activeWriteAccountID = state.accountID
                return submitSavedFoodLog(
                    requestID: requestID,
                    intentID: intentID,
                    foodID: foodID,
                    intent: intent,
                    state: &state,
                )
            case .clearFormError:
                state.formError = nil
                state.assistantQuantityNeedsReview = false
            case .delegate:
                return .none
            }
            return .none
        }
    }

    private func requestReview(_ state: inout State) -> Effect<Action> {
        guard state.canReview else { return .none }
        state.hasAttemptedReview = true
        state.formError = nil
        if state.assistantQuantityNeedsReview {
            state.formError = String(localized: "library.adHoc.error.unitConversion")
            return .none
        }
        let values = state.formValues()
        let draft: LogSubmissionDraft
        switch values.validate(timeZone: client.timeZoneIdentifier()) {
        case let .failure(error):
            state.formError = error.message(definitions: state.definitions)
            return .none
        case let .success(validated):
            draft = validated
        }

        var customFood: CustomFoodWriteRequest?
        var logIntent: SavedFoodLogIntent?
        let mode: AdHocSaveMode = state.allowsSavingFood ? state.mode : .logOnly
        if mode == .saveAndLog {
            switch values.makeCustomFoodWriteRequest(
                portionWeightText: state.portionWeightText,
                categoriesText: state.categoriesText,
                servings: state.servings.map {
                    CustomFoodServingInput(unit: $0.unit, gramsPerUnit: $0.gramsPerUnit)
                },
            ) {
            case let .failure(error):
                state.formError = error.message(definitions: state.definitions)
                return .none
            case let .success(request):
                customFood = request
            }
            switch values.savedFoodLogIntent(timeZone: client.timeZoneIdentifier()) {
            case let .failure(error):
                state.formError = error.message(definitions: state.definitions)
                return .none
            case let .success(intent):
                logIntent = intent
            }
        }

        let review = AdHocReview(
            id: client.makeID(),
            mode: mode,
            name: values.name.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: draft.amount,
            unit: draft.unit,
            date: draft.date,
            mealSlot: draft.mealSlot,
            draft: draft,
            customFood: customFood,
            logIntent: logIntent,
        )
        state.latestIssuedReviewID = review.id
        state.latestIssuedReview = review
        state.latestIssuedReviewContext = state.requestContext
        state.pendingReview = review
        state.isReviewAlertPresented = true
        state.confirmedReviewID = nil
        state.cancelledReviewID = nil
        return .none
    }

    private func submitAdHoc(
        requestID: UUID,
        intentID: String,
        draft: LogSubmissionDraft,
        context: RequestContext,
    ) -> Effect<Action> {
        let log = client.log
        let generation = context.generation
        let accountID = context.accountID
        let date = draft.date
        let slot = draft.mealSlot
        let drafts = [draft]
        return .run { send in
            let result = await log.submitAsync(
                drafts: drafts,
                accountID: accountID, generation: generation,
            )
            await send(.adHocCompleted(
                requestID: requestID,
                context: context,
                generation: generation,
                intentID: intentID,
                date: date,
                slot: slot,
                drafts: drafts,
                result: result,
            ))
        }
    }

    private func submitSavedFoodLog(
        requestID: UUID,
        intentID: String,
        foodID: String,
        intent: SavedFoodLogIntent,
        state: inout State,
    ) -> Effect<Action> {
        let log = client.log
        let generation = state.sessionGeneration
        let accountID = state.accountID
        let context = state.requestContext
        let draft = intent.logSubmissionDraft(productID: foodID)
        let drafts = [draft]
        return .run { send in
            let result = await log.submitAsync(
                drafts: drafts,
                accountID: accountID, generation: generation,
            )
            await send(.savedLogCompleted(
                requestID: requestID,
                context: context,
                generation: generation,
                intentID: intentID,
                intent: intent,
                drafts: drafts,
                result: result,
            ))
        }
    }

    private static func isCurrentWrite(
        _ requestID: UUID,
        context: RequestContext,
        generation: UInt64,
        state: State,
    ) -> Bool {
        state.activeWriteRequestID == requestID
            && context == state.requestContext
            && state.activeWriteGeneration == generation
            && state.activeWriteAccountID == state.accountID
            && generation == state.sessionGeneration
    }

    private static func event(
        intentID: String,
        drafts: [LogSubmissionDraft],
        logs: [FoodLog],
        date: LocalDiaryDate,
        slot: MealSlot?,
        state: State,
    ) -> LibraryLoggedEvent {
        LibraryLoggedEvent(
            intentID: intentID,
            drafts: drafts,
            logs: logs,
            accountID: state.accountID,
            generation: state.sessionGeneration,
            date: date,
            slot: slot,
            presentationID: state.presentationID,
        )
    }

    private func handle(
        _ result: LogSubmissionServiceResult,
    ) -> LibrarySubmissionState {
        switch result {
        case let .success(logs):
            return .completed(logID: logs.first?.id)
        case let .failure(failure):
            if case .unauthorized = failure {
                return .failed(message: String(localized: "foodDetail.error.sessionExpired"))
            }
            return .failed(message: Self.logFailureMessage(failure))
        }
    }

    private static func logFailureMessage(_ failure: LogSubmissionServiceFailure) -> String {
        switch failure {
        case .unauthorized:
            String(localized: "foodDetail.error.sessionExpired")
        case .uncertain:
            String(
                localized: "library.log.uncertain",
                defaultValue: "CalCo couldn't confirm this log. Check the library and diary before retrying.",
            )
        case let .failed(message):
            message
        }
    }

    @discardableResult
    private func applyAssistantDraft(
        _ draft: AssistantReviewedDraft,
        state: inout State,
    ) -> Bool {
        guard draft.purpose == .adHocLog,
              case .loaded = state.loadPhase,
              !state.isBusy,
              state.savedFoodID == nil else { return false }
        let unitsByCode = Dictionary(
            state.nutrientEditor.definitions.map { ($0.code, $0.unit) },
            uniquingKeysWith: { first, _ in first },
        )
        guard let quantity = draft.suggestedLogQuantity,
              let nutrients = draft.scaledNutrientsForSuggestedLog(
                  unitsByCode: unitsByCode,
              ) else { return false }
        var servingGrams: [String: Decimal] = [:]
        var rows: [ServingEditorRow] = []
        for serving in draft.servings {
            let unit = serving.unit.trimmingCharacters(in: .whitespacesAndNewlines)
            if let grams = CatalogDecimal.parseNonNegative(serving.gramsPerUnit), grams > 0 {
                servingGrams[unit] = grams
            }
            rows.append(ServingEditorRow(
                id: uuid().uuidString.lowercased(),
                unit: unit,
                gramsPerUnit: ServingAmountText.preservedLoaded(serving.gramsPerUnit),
            ))
        }
        state.assistantServingGrams = servingGrams
        state.assistantPortionWeightGrams = draft.suggestedLog.flatMap {
            CatalogDecimal.parseNonNegative($0.totalWeightGrams)
        }
        state.name = draft.name
        state.brand = draft.brand ?? ""
        state.amount = quantity.amount
        state.unit = quantity.unit
        state.portionWeightText = draft.suggestedLog?.totalWeightGrams ?? ""
        state.categoriesText = draft.categories.joined(separator: ", ")
        state.servings = rows
        rebuildUnits(&state)
        state.nutrientEditor = NutrientEditorState(
            definitions: state.nutrientEditor.definitions,
            initial: nutrients,
        )
        state.assistantQuantityNeedsReview = false
        state.isDirty = true
        return true
    }

    private func gramsPerUnit(_ unit: String, state: State) -> Decimal? {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "g" {
            return 1
        }
        if let row = state.servings.first(where: {
            $0.unit.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }), let grams = CatalogDecimal.parseNonNegative(row.gramsPerUnit), grams > 0 {
            return grams
        }
        return state.assistantServingGrams[trimmed]
    }

    /// Rebuilds the unit picker from the loaded server units plus one serving
    /// unit per non-empty row, and drops assistant draft grams for units the
    /// user renamed or removed (rows are the single source of truth).
    private func rebuildUnits(_ state: inout State) {
        var units = state.loadedUnits
        for row in state.servings {
            let trimmed = row.unit.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !units.contains(where: { $0.code == trimmed })
            else { continue }
            units.append(FoodUnit(code: trimmed, name: trimmed.capitalized, kind: "serving"))
        }
        state.units = units
        let rowUnits = Set(state.servings.map {
            $0.unit.trimmingCharacters(in: .whitespacesAndNewlines)
        })
        state.assistantServingGrams = state.assistantServingGrams.filter {
            rowUnits.contains($0.key.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// A selected logged unit that lost its row is no longer offered; fall back
    /// to grams, deriving the quantity from a positive portion weight when one
    /// is known, or requiring review when no conversion is possible.
    private func resolveDisappearedUnit(_ state: inout State) {
        let selected = state.unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !state.units.contains(where: { $0.code == selected }) else { return }
        state.unit = "g"
        if let weight = positivePortionWeight(state) {
            state.amount = CatalogDecimal.canonical(weight)
            state.assistantQuantityNeedsReview = false
        } else {
            state.assistantQuantityNeedsReview = true
            state.formError = String(localized: "library.adHoc.error.unitConversion")
        }
    }

    private func positivePortionWeight(_ state: State) -> Decimal? {
        if let text = CatalogDecimal.parseNonNegative(
            state.portionWeightText.trimmingCharacters(in: .whitespacesAndNewlines),
        ), text > 0 {
            return text
        }
        if let assistant = state.assistantPortionWeightGrams, assistant > 0 {
            return assistant
        }
        return nil
    }

    /// Editing the grams of the row matching the logged unit updates the
    /// portion weight for the unchanged quantity and nutrient totals, keeping
    /// the saved custom food, its serving and the log intent consistent.
    private func servingGramsChanged(
        _ grams: Decimal,
        rowIndex: Int,
        state: inout State,
    ) {
        let rowUnit = state.servings[rowIndex].unit
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = state.unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rowUnit == selected,
              selected != "g",
              let amountValue = CatalogDecimal.parseNonNegative(
                  state.amount.trimmingCharacters(in: .whitespacesAndNewlines),
              ),
              amountValue > 0 else { return }
        let newWeight = CatalogDecimal.round(amountValue * grams)
        guard newWeight > 0 else { return }
        state.portionWeightText = CatalogDecimal.canonical(newWeight)
        if state.assistantPortionWeightGrams != nil {
            state.assistantPortionWeightGrams = newWeight
        }
    }

    private func assistantAmountDidChange(_ state: inout State) {
        guard let oldWeight = state.assistantPortionWeightGrams,
              oldWeight > 0,
              let amountValue = CatalogDecimal.parseNonNegative(
                  state.amount.trimmingCharacters(in: .whitespacesAndNewlines),
              ),
              amountValue > 0,
              let factor = gramsPerUnit(state.unit, state: state) else { return }
        let newWeight = CatalogDecimal.round(amountValue * factor)
        guard newWeight > 0 else { return }
        rescaleNutrients(from: oldWeight, to: newWeight, state: &state)
        state.assistantPortionWeightGrams = newWeight
        state.portionWeightText = CatalogDecimal.canonical(newWeight)
        state.assistantQuantityNeedsReview = false
    }

    private func assistantUnitDidChange(_ state: inout State) {
        guard let weight = state.assistantPortionWeightGrams, weight > 0 else { return }
        guard let factor = gramsPerUnit(state.unit, state: state), factor > 0 else {
            state.assistantQuantityNeedsReview = true
            state.formError = String(localized: "library.adHoc.error.unitConversion")
            return
        }
        let newAmount = CatalogDecimal.round(weight / factor)
        guard newAmount > 0 else {
            state.assistantQuantityNeedsReview = true
            state.formError = String(localized: "library.adHoc.error.unitConversion")
            return
        }
        state.amount = CatalogDecimal.canonical(newAmount)
        state.portionWeightText = CatalogDecimal.canonical(weight)
        state.assistantQuantityNeedsReview = false
    }

    private func assistantPortionWeightDidChange(_ state: inout State) {
        guard let oldWeight = state.assistantPortionWeightGrams,
              oldWeight > 0,
              let newWeight = CatalogDecimal.parseNonNegative(
                  state.portionWeightText.trimmingCharacters(in: .whitespacesAndNewlines),
              ),
              newWeight > 0 else { return }
        guard let factor = gramsPerUnit(state.unit, state: state), factor > 0 else {
            state.assistantQuantityNeedsReview = true
            state.formError = String(localized: "library.adHoc.error.unitConversion")
            return
        }
        rescaleNutrients(from: oldWeight, to: newWeight, state: &state)
        state.assistantPortionWeightGrams = newWeight
        let newAmount = CatalogDecimal.round(newWeight / factor)
        guard newAmount > 0 else {
            state.assistantQuantityNeedsReview = true
            state.formError = String(localized: "library.adHoc.error.unitConversion")
            return
        }
        state.amount = CatalogDecimal.canonical(newAmount)
        state.assistantQuantityNeedsReview = false
    }

    private func rescaleNutrients(from oldWeight: Decimal, to newWeight: Decimal, state: inout State) {
        guard oldWeight > 0, newWeight > 0, oldWeight != newWeight else { return }
        let ratio = newWeight / oldWeight
        for row in state.nutrientEditor.rows {
            guard let value = CatalogDecimal.parseNonNegative(row.amount) else { continue }
            state.nutrientEditor.setAmount(
                CatalogDecimal.canonical(CatalogDecimal.round(value * ratio)),
                for: row.code,
            )
        }
    }

    private func markDirty(_ state: inout State) {
        state.isDirty = true
        state.formError = nil
    }
}

public extension DependencyValues {
    var adHocLogClient: FoodLogCreateAdHoc.Client {
        get { self[AdHocLogClientKey.self] }
        set { self[AdHocLogClientKey.self] = newValue }
    }
}

private enum AdHocLogClientKey: DependencyKey {
    static let liveValue: FoodLogCreateAdHoc.Client = .init(
        definitions: { _ in [] },
        units: { _ in [] },
        create: { _, _ in throw CustomFoodServiceError.failed("unimplemented") },
        log: LibraryLogClient(
            submit: { _, _, _, completion in
                completion(.failure(.failed(String(localized: "library.submission.unavailable"))))
            },
            isCurrentOwner: { _, _ in false },
        ),
    )
    static let testValue = liveValue
}

public extension FoodLogCreateAdHoc {
    struct Content: View {
        @Bindable public var store: StoreOf<FoodLogCreateAdHoc>
        @Environment(\.dismiss) private var dismiss
        @SwiftUI.State private var isDiscardPresented = false
        @FocusState private var isAmountFocused: Bool
        @FocusState private var isPortionWeightFocused: Bool
        @FocusState private var focusedServingID: String?
        private let presentation: EditorPresentation

        public init(store: StoreOf<FoodLogCreateAdHoc>, presentation: EditorPresentation = .page) {
            self.store = store
            self.presentation = presentation
        }

        public var body: some View {
            Form {
                Group {
                    switch store.loadPhase {
                    case .loading:
                        ContentState(
                            kind: .loading(message: String(localized: "library.adHoc.loading")),
                            placement: .row,
                        )
                    case let .failed(message, pose):
                        ContentState.loadFailure(
                            message: message,
                            pose: pose,
                            retry: UiAction(String(localized: "foodDetail.retry")) { store.send(.load) },
                            messageIdentifier: "library.adHoc.error",
                        )
                    case .loaded:
                        formContent
                    }
                }
                .listRowBackground(FamilyPalette.card)
            }
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
            // On the Form itself, so it doesn't override the pinned Review id.
            .accessibilityIdentifier("library.adHoc")
            .navigationTitle(String(localized: "library.adHoc.title"))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PinnedActionBar {
                    Button { store.send(.reviewRequested) } label: {
                        PinnedActionLabel(title: String(localized: "library.adHoc.review"))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canReview)
                    .accessibilityIdentifier("library.adHoc.review")
                }
            }
            .onAppear { store.send(.load) }
            .alert(String(localized: "library.adHoc.review.title"), isPresented: .init(
                get: { store.isReviewAlertPresented },
                set: {
                    if !$0 {
                        store.send(.reviewBindingCleared)
                    }
                },
            )) {
                if let review = store.pendingReview,
                   let context = store.latestIssuedReviewContext,
                   store.latestIssuedReviewID == review.id
                {
                    let capturedReview = review
                    let capturedContext = context
                    Button(String(localized: "library.adHoc.review.confirm")) {
                        store.send(.reviewConfirmed(review: capturedReview, context: capturedContext))
                    }
                    .accessibilityIdentifier("library.adHoc.review.confirm")
                    Button(String(localized: "diary.common.cancel"), role: .cancel) {
                        store.send(.reviewCancelled)
                    }
                }
            } message: {
                if let review = store.pendingReview {
                    Text(Self.reviewMessageText(for: review))
                }
            }
            .navigationBarBackButtonHidden(store.hasUnsavedChanges || store.isWriteDeliveryLocked)
            .toolbar {
                // Decimal pads have no return key; give every field one way out.
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(String(localized: "library.common.done")) {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil, from: nil, for: nil,
                        )
                    }
                    .accessibilityIdentifier("library.adHoc.keyboard.done")
                }
                // Only a sheet root dismisses directly; pages discard via the store.
                if presentation == .sheet {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) {
                            guard !store.isWriteDeliveryLocked else { return }
                            if store.hasUnsavedChanges {
                                isDiscardPresented = true
                            } else {
                                dismiss()
                            }
                        }
                        .disabled(store.isWriteDeliveryLocked)
                        .accessibilityIdentifier("library.adHoc.cancel")
                    }
                } else if store.hasUnsavedChanges || store.isWriteDeliveryLocked {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { isDiscardPresented = true } label: {
                            Label(String(localized: "library.common.back"), systemImage: "chevron.left")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(store.isWriteDeliveryLocked)
                        .accessibilityIdentifier("library.adHoc.back")
                    }
                }
            }
            .alert(String(localized: "diary.editor.discard.title"), isPresented: $isDiscardPresented) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    if !store.isWriteDeliveryLocked {
                        if presentation == .sheet {
                            dismiss()
                        } else {
                            store.send(.discardTapped)
                        }
                    }
                }
                Button(String(localized: "diary.common.cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "editor.discard.message"))
            }
        }

        @ViewBuilder
        private var formContent: some View {
            Section {
                TextField(String(localized: "library.adHoc.name"), text: Binding(
                    get: { store.name },
                    set: { store.send(.nameChanged($0)) },
                ))
                .disabled(store.isFormDisabled)
                TextField(String(localized: "library.adHoc.brand"), text: Binding(
                    get: { store.brand },
                    set: { store.send(.brandChanged($0)) },
                ))
                .disabled(store.isFormDisabled)
            }

            if store.allowsSavingFood {
                Section {
                    Toggle(String(localized: "library.adHoc.saveToFoods"), isOn: Binding(
                        get: { store.mode == .saveAndLog },
                        set: { store.send(.modeChanged($0 ? .saveAndLog : .logOnly)) },
                    ))
                    .disabled(store.isFormDisabled)
                    .accessibilityIdentifier("library.adHoc.saveToFoods")
                    if store.mode == .saveAndLog {
                        TextField(String(localized: "library.editor.categories"), text: Binding(
                            get: { store.categoriesText },
                            set: { store.send(.categoriesChanged($0)) },
                        ))
                        .disabled(store.isFormDisabled)
                        .accessibilityIdentifier("library.adHoc.categories")
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "library.adHoc.saveToFoods.description"))
                        if store.mode == .saveAndLog {
                            Text(String(localized: "library.adHoc.categories.hint"))
                        }
                    }
                }
            }

            if store.allowsSavingFood, store.mode == .saveAndLog {
                Section {
                    ForEach(store.servings) { row in
                        ServingRowEditor(
                            row: row,
                            isEditable: !store.isFormDisabled,
                            focusedServingID: $focusedServingID,
                            onUnitChange: {
                                store.send(.servingUpdated(id: row.id, unit: $0, gramsPerUnit: nil))
                            },
                            onGramsChange: {
                                store.send(.servingUpdated(id: row.id, unit: nil, gramsPerUnit: $0))
                            },
                            onRemove: { store.send(.servingRemoved(id: row.id)) },
                        )
                        .disabled(store.isFormDisabled)
                    }
                    Button(String(localized: "library.editor.serving.add")) {
                        store.send(.servingAdded)
                    }
                    .disabled(store.isFormDisabled)
                    .accessibilityIdentifier("library.adHoc.serving.add")
                } header: {
                    Text(String(localized: "library.editor.servings"))
                }
            }

            Section {
                DatePicker(
                    String(localized: "library.adHoc.date"),
                    selection: Binding(
                        get: { DiaryDateConversion.date(from: store.date) ?? Date() },
                        set: { store.send(.dateChanged(fromDate($0))) },
                    ),
                    displayedComponents: .date,
                )
                .disabled(store.isFormDisabled)
                Picker(String(localized: "library.adHoc.slot"), selection: Binding(
                    get: { store.mealSlot },
                    set: { store.send(.mealSlotChanged($0)) },
                )) {
                    Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
                    ForEach([MealSlot.breakfast, .lunch, .dinner, .snack, .lateNightSnack], id: \.self) { slot in
                        Text(DiaryLabels.mealSlotName(slot)).tag(MealSlot?.some(slot))
                    }
                }
                .disabled(store.isFormDisabled)
            }

            Section {
                TextField(String(localized: "library.adHoc.amount"), text: Binding(
                    get: {
                        FocusAwareAmountText.display(store.amount, isFocused: isAmountFocused)
                    },
                    set: {
                        if FocusAwareAmountText.shouldStore(
                            incoming: $0, current: store.amount, isFocused: isAmountFocused,
                        ) {
                            store.send(.amountChanged($0))
                        }
                    },
                ))
                .focused($isAmountFocused)
                .accessibilityIdentifier("library.adHoc.amount")
                .keyboardType(.decimalPad)
                .disabled(store.isFormDisabled)
                Picker(String(localized: "library.adHoc.unit"), selection: Binding(
                    get: { store.unit },
                    set: { store.send(.unitChanged($0)) },
                )) {
                    ForEach(store.units) { unit in
                        Text(unit.name).tag(unit.code)
                    }
                }
                .disabled(store.isFormDisabled)
                TextField(String(localized: "library.adHoc.portionWeight"), text: Binding(
                    get: {
                        FocusAwareAmountText.display(
                            store.portionWeightText,
                            isFocused: isPortionWeightFocused,
                        )
                    },
                    set: {
                        if FocusAwareAmountText.shouldStore(
                            incoming: $0, current: store.portionWeightText,
                            isFocused: isPortionWeightFocused,
                        ) {
                            store.send(.portionWeightChanged($0))
                        }
                    },
                ))
                .focused($isPortionWeightFocused)
                .accessibilityIdentifier("library.adHoc.portionWeight")
                .keyboardType(.decimalPad)
                .disabled(store.isFormDisabled)
                TextField(String(localized: "library.adHoc.notes"), text: Binding(
                    get: { store.notes },
                    set: { store.send(.notesChanged($0)) },
                ))
                .disabled(store.isFormDisabled)
            }

            NutrientEditor(
                title: String(localized: "library.adHoc.nutrients"),
                state: store.nutrientEditor,
                isDisabled: store.isFormDisabled,
                onAmountChange: { amount, code in
                    store.send(.nutrientAmountChanged(code: code, amount: amount))
                },
                onAddOptional: { store.send(.nutrientAdded(code: $0)) },
                onRemove: { store.send(.nutrientRemoved(code: $0)) },
            )

            Section {
                if let error = store.formError {
                    Notice(
                        message: error,
                        tone: .error,
                        font: .body,
                        messageIdentifier: "library.adHoc.formError",
                    )
                }
                if store.savedFoodID != nil {
                    Text(Self.savedFoodText(for: store.state))
                }
                if case let .failed(message) = store.savedFoodLogState {
                    Notice(message: message, tone: .warning, font: .body)
                    Button(String(localized: "library.adHoc.retry")) {
                        store.send(.retrySavedFoodLog)
                    }
                    .accessibilityIdentifier("library.adHoc.retry")
                }
                if case let .completed(logID) = store.submissionState {
                    Text(String(format: String(localized: "library.adHoc.logged"), logID ?? ""))
                        .accessibilityIdentifier("library.adHoc.logged")
                }
            }
        }

        /// Review-alert copy shows the amount at display precision (2dp);
        /// the pending review itself keeps the raw wire amount for submit.
        static func reviewMessageText(for review: AdHocReview) -> String {
            let message = String(
                format: String(localized: "library.adHoc.review.message"),
                review.name,
                DisplayNumberFormat.decimal(review.amount),
                review.unit,
            )
            if review.mode == .saveAndLog {
                return message + "\n" + String(localized: "library.adHoc.review.saveNote")
            }
            return message
        }

        static func savedFoodText(for state: FoodLogCreateAdHoc.State) -> String {
            String(
                format: String(localized: "library.adHoc.savedFood"),
                state.savedFoodName ?? "",
            )
        }

        private func fromDate(_ date: Date) -> LocalDiaryDate {
            DiaryDateConversion.day(from: date) ?? store.date
        }
    }
}
