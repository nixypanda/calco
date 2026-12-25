import ComposableArchitecture
import Foundation
import SwiftUI

public enum FoodDetailLoadFailure: Error, Equatable, Sendable {
    case unauthorized
    case stale
    case message(String, pose: RingoFailurePose? = nil)
}

public struct FoodDetailSettlement: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case succeeded(created: CreatedFoodLog)
        case failed(failure: FoodDetailSubmitFailure)
    }

    public let requestID: UUID
    public let generation: UInt64
    public let context: RequestContext
    public let outcome: Outcome
}

public enum FoodDetailSubmitFailure: Equatable, Sendable {
    case unauthorized
    case stale
    case failed(String)
}

@Reducer
public struct FoodLogCreate {
    @ObservableState
    public struct State: Equatable, Sendable {
        public let foodID: String
        public let originDate: LocalDiaryDate
        public let originMealSlot: MealSlot?
        public let accountID: String
        public let sessionGeneration: UInt64
        public let presentationID: UUID
        public let baseURL: URL?
        public let foodName: String?
        public let initialQuantity: NutritionQuantity?
        public var history: [NutritionQuantity]
        public let lookupNote: String?

        public var load: FoodDetailLoadState = .loading
        /// Ringo's face for a failed load. Kept beside the phase because the
        /// phase itself only retains the message.
        var loadFailureMascot: RingoPose?
        public var loadedFood: FoodDetail?
        public var units: [FoodUnit] = []
        public var amount = ""
        public var unit = ""
        public var mealSlot: MealSlot?
        public var notes = ""
        public var submit: FoodDetailSubmitState = .idle
        public var lastUsedNotice: String?
        public var lastSubmissionSuccess: FoodLogSubmissionSuccess?
        /// Ephemeral, non-durable: latched when a successful terminal outcome
        /// queues its single `.logged` delegate, cleared when that delegate
        /// action is processed. Keeps dismissal blocked across the queued
        /// delivery so the parent fanout cannot be lost. Not journal state.
        public var hasPendingMutationDelivery = false

        public var quantityWasEdited = false
        public var formWasEdited = false
        public var hasAttemptedSubmission = false
        public var activeWriteRequestID: UUID?
        public var idempotencyKey: String?
        public var loadRequestID: UUID?
        public var lastUsedRequestID: UUID?

        public init(
            foodID: String,
            date: LocalDiaryDate,
            slot: MealSlot? = nil,
            generation: UInt64,
            accountID: String,
            presentationID: UUID = UUID(),
            baseURL: URL? = nil,
            foodName: String? = nil,
            initialQuantity: NutritionQuantity? = nil,
            shortcuts: [NutritionQuantity] = [],
            lookupNote: String? = nil,
        ) {
            self.foodID = foodID
            originDate = date
            originMealSlot = slot
            sessionGeneration = generation
            self.accountID = accountID
            self.presentationID = presentationID
            self.baseURL = baseURL
            self.foodName = foodName
            self.initialQuantity = initialQuantity
            history = shortcuts
            self.lookupNote = lookupNote
            mealSlot = slot
        }

        public var food: FoodDetail? {
            loadedFood
        }

        public var availableUnits: [FoodUnit] {
            sourceUnits(food: food, units: units)
        }

        var quickAmounts: [NutritionQuantity] {
            CalCo.quickAmounts(food: food, history: history)
        }

        public var amountValidationMessage: String? {
            validateLogAmount(amount)?.message
        }

        public var submitErrorMessage: String? {
            if case let .failed(message) = submit {
                message
            } else {
                nil
            }
        }

        public var isSubmitting: Bool {
            if case .submitting = submit {
                true
            } else {
                false
            }
        }

        public var isBusy: Bool {
            isSubmitting || hasPendingMutationDelivery
        }

        public var didSubmitSuccessfully: Bool {
            if case .succeeded = submit {
                true
            } else {
                false
            }
        }

        public var isFormEditable: Bool {
            !isBusy && !didSubmitSuccessfully
        }

        /// The pinned Log control is mounted from the first frame, so it must
        /// stay disabled until the detail payload arrives as well as while a
        /// write is in flight or already succeeded.
        public var canSubmit: Bool {
            guard case .loaded = load else { return false }
            return isFormEditable
        }

        public var nutritionPreview: [NutrientAmount]? {
            guard let food else { return nil }
            return makeNutritionPreview(for: food, amount: amount, unit: unit)
        }

        public var displayName: String {
            food?.name ?? foodName ?? foodID
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                presentationID: presentationID,
            )
        }
    }

    public struct LoadPayload: Equatable, Sendable {
        public let food: FoodDetail
        public let units: [FoodUnit]
    }

    public enum Action: Equatable, Sendable {
        case load
        case loadCompleted(requestID: UUID, context: RequestContext, result: Result<LoadPayload, FoodDetailLoadFailure>)
        case lastUsedCompleted(
            requestID: UUID,
            context: RequestContext,
            result: Result<RecentLogItem?, FoodDetailLoadFailure>,
        )
        case amountChanged(String)
        case unitChanged(String)
        case shortcutSelected(NutritionQuantity)
        case mealSlotChanged(MealSlot?)
        case notesChanged(String)
        case dismissLastUsedNotice
        case submit
        case settled(settlement: FoodDetailSettlement)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case logged(
            date: LocalDiaryDate,
            slot: MealSlot?,
            generation: UInt64,
            submission: FoodLogSubmissionSuccess,
        )
        case sessionExpired(generation: UInt64)
    }

    public struct Client: Sendable {
        public var fetchFood: @Sendable (RequestContext, String) async throws -> FoodDetail
        public var fetchUnits: @Sendable (RequestContext) async throws -> [FoodUnit]
        public var lastUsed: @Sendable (RequestContext, LogSubmissionItem, LocalDiaryDate, MealSlot?) async throws
            -> RecentLogItem?
        public var createLog: @Sendable (RequestContext, FoodLogCreateRequest) async throws -> CreatedFoodLog
        public var makeID: @Sendable () -> String
        public var timeZoneIdentifier: @Sendable () -> String

        public init(
            fetchFood: @escaping @Sendable (RequestContext, String) async throws -> FoodDetail,
            fetchUnits: @escaping @Sendable (RequestContext) async throws -> [FoodUnit],
            lastUsed: @escaping @Sendable (RequestContext, LogSubmissionItem, LocalDiaryDate, MealSlot?) async throws
                -> RecentLogItem?,
            createLog: @escaping @Sendable (RequestContext, FoodLogCreateRequest) async throws -> CreatedFoodLog,
            makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
            timeZoneIdentifier: @escaping @Sendable () -> String = { TimeZone.current.identifier },
        ) {
            self.fetchFood = fetchFood
            self.fetchUnits = fetchUnits
            self.lastUsed = lastUsed
            self.createLog = createLog
            self.makeID = makeID
            self.timeZoneIdentifier = timeZoneIdentifier
        }

        public static func live(
            service: any FoodDetailServicing,
            isCurrent: @escaping RequestContextGuard,
        ) -> Self {
            @Sendable func guardContext(_ context: RequestContext) async throws {
                guard await isCurrent(context) else { throw RequestContextError.stale }
            }
            return Self(
                fetchFood: { context, id in
                    try await guardContext(context)
                    return try await service.fetchFoodDetail(id: id)
                },
                fetchUnits: { context in
                    try await guardContext(context)
                    return try await service.fetchUnits()
                },
                lastUsed: { context, item, date, slot in
                    try await guardContext(context)
                    return try await service.lastUsed(for: item, date: date, mealSlot: slot)
                },
                createLog: { context, request in
                    try await guardContext(context)
                    return try await service.createLog(request)
                },
            )
        }
    }

    private enum CancelID {
        case lastUsed
    }

    @Dependency(\.foodLogCreateClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce<State, Action> { (state: inout State, action: Action) -> Effect<Action> in
            switch action {
            case .load:
                guard !state.isBusy, !state.didSubmitSuccessfully else { return .none }
                state.load = .loading
                state.loadFailureMascot = nil
                state.loadedFood = nil
                state.lastUsedNotice = nil
                state.quantityWasEdited = false
                state.formWasEdited = false
                state.lastUsedRequestID = nil
                state.hasAttemptedSubmission = false
                state.submit = .idle
                state.idempotencyKey = nil
                let requestID = uuid()
                state.loadRequestID = requestID
                let foodID = state.foodID
                let context = state.requestContext
                let client = client
                return .run { send in
                    do {
                        async let food = client.fetchFood(context, foodID)
                        async let units = client.fetchUnits(context)
                        let payload = try await (food, units)
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .success(LoadPayload(food: payload.0, units: payload.1)),
                        ))
                    } catch {
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .failure(Self.mapLoadError(error)),
                        ))
                    }
                }

            case let .loadCompleted(requestID, context, result):
                guard state.loadRequestID == requestID,
                      context == state.requestContext else { return .none }
                switch result {
                case let .success(payload):
                    state.units = payload.units
                    let defaults = payload.food.defaultLogQuantity
                    let quantity = state.initialQuantity ?? NutritionQuantity(
                        amount: defaults.amount,
                        unit: defaults.unit,
                    )
                    state.amount = quantity.amount
                    state.unit = quantity.unit
                    if state.mealSlot == nil {
                        state.mealSlot = state.originMealSlot
                    }
                    state.loadedFood = payload.food
                    state.load = .loaded
                    state.loadFailureMascot = nil
                    guard state.initialQuantity == nil else { return .none }
                    let lastUsedID = uuid()
                    state.lastUsedRequestID = lastUsedID
                    let lastUsedFoodID = payload.food.id
                    let lastUsedDate = state.originDate
                    let lastUsedSlot = state.originMealSlot
                    let client = client
                    return .run { send in
                        do {
                            let lastUsed = try await client.lastUsed(
                                context,
                                .product(id: lastUsedFoodID),
                                lastUsedDate,
                                lastUsedSlot,
                            )
                            await send(.lastUsedCompleted(
                                requestID: lastUsedID,
                                context: context,
                                result: .success(lastUsed),
                            ))
                        } catch {
                            await send(.lastUsedCompleted(
                                requestID: lastUsedID,
                                context: context,
                                result: .failure(Self.mapLoadError(error)),
                            ))
                        }
                    }
                    .cancellable(id: CancelID.lastUsed, cancelInFlight: true)

                case let .failure(failure):
                    state.loadFailureMascot = failure.ringoPose
                    switch failure {
                    case .unauthorized:
                        state.load = .failed(String(localized: "foodDetail.error.sessionExpired"))
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    case .stale:
                        break
                    case let .message(message, _):
                        state.load = .failed(message)
                    }
                }
                return .none

            case let .lastUsedCompleted(requestID, context, result):
                guard state.lastUsedRequestID == requestID,
                      context == state.requestContext else { return .none }
                switch result {
                case let .success(lastUsed):
                    state.history = lastUsed?.topQuantities.map(\.quantity) ?? []
                    applyLastUsed(lastUsed, to: &state)
                case let .failure(failure):
                    switch failure {
                    case .unauthorized:
                        return .send(.delegate(.sessionExpired(
                            generation: state.sessionGeneration,
                        )))
                    case .stale, .message:
                        break
                    }
                }
                return .none

            case let .amountChanged(value):
                state.quantityWasEdited = true
                formDidChange(&state)
                state.amount = value
                return .none

            case let .unitChanged(value):
                state.quantityWasEdited = true
                formDidChange(&state)
                state.unit = value
                return .none

            case let .shortcutSelected(quantity):
                guard state.isFormEditable else { return .none }
                state.quantityWasEdited = true
                formDidChange(&state)
                state.amount = quantity.amount
                state.unit = quantity.unit
                return .none

            case let .mealSlotChanged(slot):
                formDidChange(&state)
                state.mealSlot = slot
                return .none

            case let .notesChanged(notes):
                formDidChange(&state)
                state.notes = notes
                return .none

            case .dismissLastUsedNotice:
                state.lastUsedNotice = nil
                return .none

            case .submit:
                return submit(&state)

            case let .settled(settlement):
                guard settlement.requestID == state.activeWriteRequestID,
                      !state.didSubmitSuccessfully else { return .none }
                state.activeWriteRequestID = nil
                guard settlement.context == state.requestContext,
                      settlement.generation == state.sessionGeneration else { return .none }
                switch settlement.outcome {
                case let .succeeded(created):
                    state.submit = .succeeded
                    let success = FoodLogSubmissionSuccess(
                        log: created.log,
                        submissionID: state.idempotencyKey ?? UUID().uuidString,
                        accountID: state.accountID,
                        foodID: state.foodID,
                        foodName: state.displayName,
                        date: state.originDate,
                        mealSlot: state.mealSlot,
                        logID: created.id,
                        replayed: created.replayed,
                    )
                    state.lastSubmissionSuccess = success
                    state.hasPendingMutationDelivery = true
                    state.idempotencyKey = nil
                    return .send(.delegate(.logged(
                        date: success.date,
                        slot: success.mealSlot,
                        generation: state.sessionGeneration,
                        submission: success,
                    )))
                case let .failed(failure):
                    switch failure {
                    case .unauthorized:
                        let message = String(localized: "foodDetail.error.sessionExpired")
                        state.submit = .failed(message)
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    default:
                        let message: String = switch failure {
                        case .stale:
                            String(localized: "foodDetail.error.saveFailed")
                        case let .failed(messageValue):
                            messageValue
                        case .unauthorized:
                            String(localized: "foodDetail.error.sessionExpired")
                        }
                        state.submit = .failed(message)
                        return .none
                    }
                }

            case let .delegate(delegate):
                if case .logged = delegate {
                    state.hasPendingMutationDelivery = false
                }
                return .none
            }
        }
    }

    private func submit(_ state: inout State) -> Effect<Action> {
        guard !state.isBusy, !state.didSubmitSuccessfully,
              case .loaded = state.load else { return .none }
        if let message = state.amountValidationMessage {
            state.submit = .failed(message)
            return .none
        }
        let timeZone = client.timeZoneIdentifier()
        let key = state.idempotencyKey ?? client.makeID()
        state.idempotencyKey = key
        let prepared: (draft: LogSubmissionDraft, request: FoodLogCreateRequest, body: Data)
        do {
            prepared = try LogCreateRequestBuilder.prepare(
                foodID: state.foodID,
                foodName: state.displayName,
                date: state.originDate,
                mealSlot: state.mealSlot,
                amount: state.amount,
                unit: state.unit,
                notes: state.notes,
                timeZoneIdentifier: timeZone,
                baseURL: state.baseURL,
                idempotencyKey: key,
            )
        } catch let error as LogCreateRequestBuilderError {
            state.submit = .failed(Self.builderFailureMessage(error))
            return .none
        } catch {
            state.submit = .failed(String(localized: "foodDetail.error.saveFailed"))
            return .none
        }
        state.hasAttemptedSubmission = true
        state.submit = .submitting
        let request = prepared.request
        let context = state.requestContext
        let generation = state.sessionGeneration
        let requestID = uuid()
        state.activeWriteRequestID = requestID
        let client = client
        return .run { send in
            do {
                let created = try await client.createLog(context, request)
                guard !Task.isCancelled else { return }
                await send(.settled(settlement: FoodDetailSettlement(
                    requestID: requestID,
                    generation: generation,
                    context: context,
                    outcome: .succeeded(created: created),
                )))
            } catch {
                guard !Task.isCancelled else { return }
                let failure = Self.mapSubmitError(error)
                await send(.settled(settlement: FoodDetailSettlement(
                    requestID: requestID,
                    generation: generation,
                    context: context,
                    outcome: .failed(failure: failure),
                )))
            }
        }
    }

    private func applyLastUsed(_ lastUsed: RecentLogItem?, to state: inout State) {
        guard !state.formWasEdited,
              !state.hasAttemptedSubmission,
              state.idempotencyKey == nil,
              let quantity = lastUsed?.quantity,
              !state.quantityWasEdited,
              positiveAmount(quantity.amount) != nil,
              let food = state.food else { return }
        let allowed = sourceUnits(food: food, units: state.units)
        guard allowed.isEmpty || allowed.contains(where: { $0.code == quantity.unit }) else {
            state.lastUsedNotice = String(localized: "foodDetail.lastUsed.unavailableUnit")
            return
        }
        state.amount = quantity.amount
        state.unit = quantity.unit
    }

    private func formDidChange(_ state: inout State) {
        guard !state.didSubmitSuccessfully else { return }
        state.formWasEdited = true
        state.idempotencyKey = nil
        switch state.submit {
        case .failed:
            state.submit = .idle
        case .idle, .submitting, .succeeded:
            break
        }
    }

    private static func mapLoadError(_ error: Error) -> FoodDetailLoadFailure {
        if error is RequestContextError {
            return .stale
        }
        if isUnauthorizedFoodDetailError(error) {
            return .unauthorized
        }
        return .message(foodDetailErrorMessage(error), pose: .from(error))
    }

    private static func mapSubmitError(_ error: Error) -> FoodDetailSubmitFailure {
        if error is RequestContextError {
            return .stale
        }
        if isUnauthorizedFoodDetailError(error) {
            return .unauthorized
        }
        guard let serviceError = error as? FoodDetailServiceError else {
            return .failed(error.localizedDescription + " " + String(localized: "foodDetail.error.uncertainRetry"))
        }
        switch serviceError {
        case .unauthorized:
            return .unauthorized
        case let .failed(message):
            return .failed(message)
        case let .uncertain(message):
            return .failed(message + " " + String(localized: "foodDetail.error.uncertainRetry"))
        case let .conflict(message):
            return .failed(message)
        case let .rateLimited(retryAfter):
            _ = retryAfter
            return .failed(String(localized: "foodDetail.error.rateLimited"))
        case .unreachable:
            return .failed(foodDetailErrorMessage(serviceError))
        }
    }

    private static func builderFailureMessage(_ error: LogCreateRequestBuilderError) -> String {
        switch error {
        case .bodyTooLarge: String(localized: "foodDetail.error.notesTooLong")
        case .invalidKey, .invalidItem, .encoding: String(localized: "foodDetail.error.saveFailed")
        }
    }
}

public extension DependencyValues {
    var foodLogCreateClient: FoodLogCreate.Client {
        get { self[FoodLogCreateClientKey.self] }
        set { self[FoodLogCreateClientKey.self] = newValue }
    }
}

private enum FoodLogCreateClientKey: DependencyKey {
    static let liveValue: FoodLogCreate.Client = .init(
        fetchFood: { _, _ in throw FoodDetailServiceError.failed(String(localized: "foodDetail.error.saveFailed")) },
        fetchUnits: { _ in [] },
        lastUsed: { _, _, _, _ in nil },
        createLog: { _, _ in throw FoodDetailServiceError.failed(String(localized: "foodDetail.error.saveFailed")) },
    )
    static let testValue = liveValue
}

public extension FoodLogCreate {
    struct Content: View {
        @Bindable public var store: StoreOf<FoodLogCreate>
        @Environment(\.dismiss) private var dismiss
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @FocusState private var focusedField: LogFormField?
        /// Set when hosted in a pane rather than a sheet, where `dismiss` is a no-op.
        private let onCancel: (() -> Void)?

        public init(store: StoreOf<FoodLogCreate>, onCancel: (() -> Void)? = nil) {
            self.store = store
            self.onCancel = onCancel
        }

        public var body: some View {
            NavigationStack {
                Form {
                    Group {
                        switch store.load {
                        case .loading:
                            ContentState(
                                kind: .loading(message: String(localized: "foodDetail.loading")),
                                placement: .row,
                            )
                            .accessibilityIdentifier("foodDetail.loading")
                            .listRowBackground(FamilyPalette.card)
                        case let .failed(message):
                            Section {
                                let mascot = store.loadFailureMascot ?? .serverError
                                ContentState(kind: .failed(
                                    message: message,
                                    retry: UiAction(
                                        String(localized: "foodDetail.retry"),
                                        identifier: "foodDetail.retry",
                                    ) { store.send(.load) },
                                    mascot: mascot,
                                    title: mascot.ringoErrorTitle,
                                ))
                            }
                            .listRowBackground(FamilyPalette.card)
                        case .loaded:
                            loadedContent
                        }
                    }
                }
                .listSectionSpacing(Spacing.s)
                .contentMargins(.top, 0, for: .scrollContent)
                .keepsCompositionVisible(
                    whileTypingAmount: focusedField == .amount,
                    quickAmountCount: store.quickAmounts.count,
                    isAmountValid: store.amountValidationMessage == nil,
                )
                .scrollContentBackground(.hidden)
                .background(FamilyPalette.paper)
                .adaptiveContentWidth(560)
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(String(localized: "foodDetail.log.section"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "foodLog.cancel")) {
                            if let onCancel {
                                onCancel()
                            } else {
                                dismiss()
                            }
                        }
                        .disabled(store.isBusy)
                        .accessibilityIdentifier("foodLog.cancel")
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PinnedActionBar {
                        HStack(spacing: Spacing.s) {
                            logButton
                            if focusedField != nil {
                                hideKeyboardButton
                            }
                        }
                    }
                }
                .interactiveDismissDisabled(store.isBusy)
                .onChange(of: store.food == nil) { _, isMissing in
                    // On a pane or a wide screen the keypad would cover other content.
                    if !isMissing, onCancel == nil, horizontalSizeClass == .compact {
                        focusedField = .amount
                    }
                }
                .onAppear {
                    if case .loading = store.load, store.loadedFood == nil {
                        store.send(.load)
                    }
                }
            }
            .sensoryFeedback(.error, trigger: isSubmitFailed) { oldValue, newValue in
                !oldValue && newValue
            }
            .presentationDetents([.large])
            .accessibilityIdentifier("foodLog.sheet")
        }

        @ViewBuilder
        private var loadedContent: some View {
            if let food = store.food {
                Section {
                    FoodLogHeader(
                        name: food.name,
                        details: [food.brand, store.originDate.relativeDisplayTitle()]
                            .compactMap(\.self)
                            .filter { !$0.isEmpty },
                    )
                }
                .listRowBackground(Color.clear)
                .listRowInsets(.vertical, 0)
                .accessibilityIdentifier("foodDetail.header")

                if let lookupNote = store.lookupNote {
                    Section {
                        Notice(
                            message: lookupNote,
                            tone: .info,
                            messageIdentifier: "foodLog.lookupNote",
                        )
                    }
                    .listRowBackground(FamilyPalette.card)
                }

                if let notice = store.lastUsedNotice {
                    Section {
                        Notice(
                            message: notice,
                            tone: .info,
                            font: .body,
                            dismiss: UiAction(
                                String(localized: "diary.common.dismiss"),
                                prominence: .bordered,
                            ) {
                                store.send(.dismissLastUsedNotice)
                            },
                        )
                    }
                    .listRowBackground(FamilyPalette.card)
                    .accessibilityIdentifier("foodDetail.lastUsed.notice")
                }

                FoodLogForm(
                    amount: Binding(
                        get: { store.amount },
                        set: { store.send(.amountChanged($0)) },
                    ),
                    unit: Binding(
                        get: { store.unit },
                        set: { store.send(.unitChanged($0)) },
                    ),
                    units: store.availableUnits,
                    mealSlot: Binding(
                        get: { store.mealSlot },
                        set: { store.send(.mealSlotChanged($0)) },
                    ),
                    notes: Binding(
                        get: { store.notes },
                        set: { store.send(.notesChanged($0)) },
                    ),
                    focusedField: $focusedField,
                    amountFocused: focusedField == .amount,
                    quickAmounts: store.quickAmounts,
                    onQuickAmount: { store.send(.shortcutSelected($0)) },
                    validationMessage: store.amountValidationMessage,
                    isSubmitting: store.isSubmitting,
                )
                .listRowBackground(FamilyPalette.card)
                .disabled(!store.isFormEditable)

                if let message = store.submitErrorMessage {
                    Section {
                        Notice(
                            message: message,
                            tone: .error,
                            font: .body,
                            messageIdentifier: "foodDetail.submit.error",
                        )
                    }
                    .listRowBackground(FamilyPalette.card)
                }

                FoodLogComposition(
                    nutrients: store.nutritionPreview ?? [],
                    identifierPrefix: "foodDetail.liveNutrition",
                )
                if let nutrients = store.nutritionPreview {
                    FoodLogOtherNutrients(
                        nutrients: nutrients,
                        tableIdentifier: "foodDetail.nutritionPreview",
                    )
                }

                if !food.servings.isEmpty {
                    Section {
                        ForEach(Array(food.servings.enumerated()), id: \.offset) { _, serving in
                            LabeledContent {
                                Text("\(DisplayNumberFormat.decimal(serving.gramsPerUnit)) g")
                                    .numeral(.body)
                            } label: {
                                Text(serving.unit)
                            }
                        }
                    } header: {
                        Text(String(localized: "foodDetail.servings"))
                    }
                    .listRowBackground(FamilyPalette.card)
                    .accessibilityIdentifier("foodDetail.servings")
                }
            }
        }

        private var logButton: some View {
            Button {
                focusedField = nil
                store.send(.submit)
            } label: {
                PinnedActionLabel(title: submitTitle, isBusy: store.isBusy)
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            .disabled(!store.canSubmit)
            .accessibilityIdentifier("foodLog.submit")
            .accessibilityLabel(store.isBusy ? String(localized: "foodDetail.logging") : submitTitle)
        }

        /// Beside Log rather than above the keypad, where it would take the
        /// height nutrition needs. Dragging the form down closes the sheet.
        private var hideKeyboardButton: some View {
            Button {
                focusedField = nil
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .foregroundStyle(FamilyPalette.accentInk)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "foodLog.hideKeyboard"))
            .accessibilityIdentifier("logForm.keyboard.done")
        }

        private var submitTitle: String {
            if case .failed = store.submit {
                return String(localized: "foodDetail.retryLog")
            }
            return String(localized: "foodDetail.log")
        }

        private var isSubmitFailed: Bool {
            if case .failed = store.submit {
                return true
            }
            return false
        }
    }
}
