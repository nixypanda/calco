import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct FoodLogEntry {
    public struct RequestContext: Equatable, Sendable {
        public let accountID: String
        public let generation: UInt64
        public let ownerID: UUID
    }

    public enum Phase: Equatable, Sendable {
        case editing
        case saving(requestID: UUID)
        case deleting(requestID: UUID)
        case saved
        case deleted
        case failed(String)
        /// The save was refused because the log changed after it was opened.
        case changedElsewhere
        case reloading(requestID: UUID)
        case sessionExpired

        public var isBusy: Bool {
            switch self {
            case .saving, .deleting, .reloading: true
            default: false
            }
        }

        public var isTerminal: Bool {
            switch self {
            case .saved, .deleted: true
            default: false
            }
        }

        public var canEdit: Bool {
            switch self {
            case .editing, .failed, .changedElsewhere: true
            default: false
            }
        }
    }

    public enum Confirmation: Equatable, Sendable {
        case none
        case delete
    }

    public enum EditorFailure: Equatable, Sendable {
        case unauthorized
        case cancelled
        case changedElsewhere
        case message(String)
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let logID: String
        public let date: LocalDiaryDate
        public let originalSlot: MealSlot?
        public let sessionGeneration: UInt64
        public let accountID: String
        public let presentationID: UUID
        public let title: String
        public let subtitle: String?
        public let productID: String?

        public var amount: String
        public var unit: String
        public var mealSlot: MealSlot?
        public var notes: String
        public var units: [FoodUnit]
        /// The logged product's current nutrition; `nil` for meals, one-off
        /// foods, and until it loads.
        public var food: FoodDetail?
        public var history: [NutritionQuantity] = []

        private let initialAmount: String
        private let initialUnit: String
        private let initialMealSlot: MealSlot?
        private let initialNotes: String
        private let savedNutrients: [NutrientAmountValue]
        fileprivate let updatedAt: String?

        public var phase: Phase = .editing
        public var confirmation: Confirmation = .none
        public var isDiscardConfirmationPresented = false
        /// Last authoritative PUT response. The owner applies it immediately so
        /// a failed or stale refetch cannot hide the save.
        public var lastSavedLog: DiaryLog?

        public init(
            log: DiaryLog,
            date: LocalDiaryDate,
            accountID: String,
            sessionGeneration: UInt64,
            presentationID: UUID = UUID(),
            units: [FoodUnit] = [],
        ) {
            let initialAmount = log.quantity?.amount ?? "100"
            let initialUnit = log.quantity?.unit ?? "g"
            logID = log.id
            self.date = date
            originalSlot = log.mealSlot
            self.sessionGeneration = sessionGeneration
            self.accountID = accountID
            self.presentationID = presentationID
            title = log.title
            subtitle = log.brand
            productID = log.productID
            amount = initialAmount
            unit = initialUnit
            mealSlot = log.mealSlot
            notes = log.notes ?? ""
            self.initialAmount = initialAmount
            self.initialUnit = initialUnit
            initialMealSlot = log.mealSlot
            initialNotes = log.notes ?? ""
            savedNutrients = log.nutrients
            updatedAt = log.updatedAt
            self.units = Self.fallbackUnits(including: initialUnit, supplied: units)
        }

        public var hasUnsavedChanges: Bool {
            amount != initialAmount
                || unit != initialUnit
                || mealSlot != initialMealSlot
                || notes != initialNotes
        }

        public var validationMessage: String? {
            // A log saved before the amount limit must stay editable.
            guard amount != initialAmount || unit != initialUnit else { return nil }
            return validateLogAmount(amount)?.message
        }

        public var nutritionPreview: [NutrientAmount]? {
            guard validationMessage == nil else { return nil }
            return makeEditedLogNutrition(
                saved: (NutritionQuantity(amount: initialAmount, unit: initialUnit), savedNutrients),
                food: food,
                amount: amount,
                unit: unit,
            )
        }

        public var deleteConfirmationMessage: String {
            String(localized: "diary.editor.delete.confirm")
        }

        public var errorMessage: String? {
            switch phase {
            case let .failed(message): message
            case .changedElsewhere: EditConflictNotice.message
            case .sessionExpired: String(localized: "diary.error.sessionExpired")
            default: nil
            }
        }

        public var canEdit: Bool {
            phase.canEdit
        }

        public var isBusy: Bool {
            phase.isBusy
        }

        public var isTerminal: Bool {
            phase.isTerminal
        }

        public var isSessionExpired: Bool {
            if case .sessionExpired = phase {
                true
            } else {
                false
            }
        }

        public var canSave: Bool {
            canEdit && hasUnsavedChanges && validationMessage == nil
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                ownerID: presentationID,
            )
        }

        fileprivate static func fallbackUnits(including current: String, supplied: [FoodUnit]) -> [FoodUnit] {
            let defaults = [
                FoodUnit(code: "g", name: "Gram", kind: "mass"),
                FoodUnit(code: "kg", name: "Kilogram", kind: "mass"),
                FoodUnit(code: "oz", name: "Ounce", kind: "mass"),
                FoodUnit(code: "ml", name: "Millilitre", kind: "volume"),
                FoodUnit(code: "l", name: "Litre", kind: "volume"),
                FoodUnit(code: "serving", name: "Serving", kind: "serving"),
            ]
            var seen = Set<String>()
            var result: [FoodUnit] = []
            func append(_ unit: FoodUnit) {
                guard !unit.code.isEmpty, seen.insert(unit.code).inserted else { return }
                result.append(unit)
            }
            for unit in defaults {
                append(unit)
            }
            for unit in supplied {
                append(unit)
            }
            append(FoodUnit(code: current, name: current, kind: "unit"))
            return result
        }
    }

    public enum Action: Equatable, Sendable {
        case task
        case unitsLoaded(context: RequestContext, units: [FoodUnit])
        case foodLoaded(context: RequestContext, food: FoodDetail)
        case historyLoaded(context: RequestContext, quantities: [NutritionQuantity])
        case quickAmountSelected(NutritionQuantity)
        case amountChanged(String)
        case unitChanged(String)
        case mealSlotChanged(MealSlot?)
        case notesChanged(String)
        case retry
        case saveTapped
        case reloadTapped
        case reloadSucceeded(context: RequestContext, requestID: UUID, log: DiaryLog)
        case reloadFailed(context: RequestContext, requestID: UUID, failure: EditorFailure)
        case deleteRequested
        case deleteCancelled
        case confirmDelete
        case backTapped
        case discardConfirmed
        case discardCancelled
        case saveSucceeded(context: RequestContext, requestID: UUID, log: DiaryLog)
        case saveFailed(context: RequestContext, requestID: UUID, failure: EditorFailure)
        case deleteSucceeded(context: RequestContext, requestID: UUID)
        case deleteFailed(context: RequestContext, requestID: UUID, failure: EditorFailure)
        case delegate(Delegate)
    }

    /// Typed, authoritative server callbacks. Exactly one success is emitted
    /// per presentation ID; the owner is the sole applier.
    public enum Delegate: Equatable, Sendable {
        case saved(
            presentationID: UUID,
            logID: String,
            date: LocalDiaryDate,
            authoritativeDiaryLog: DiaryLog,
            generation: UInt64,
        )
        case deleted(
            presentationID: UUID,
            logID: String,
            date: LocalDiaryDate,
            generation: UInt64,
        )
        /// The diary's copy of this day is out of date.
        case reloaded(date: LocalDiaryDate)
        case sessionExpired(generation: UInt64)
        case dismiss
    }

    public struct Client: Sendable {
        public var fetchUnits: @Sendable (RequestContext) async throws -> [FoodUnit]
        public var fetchLog: @Sendable (RequestContext, String) async throws -> DiaryLog = { _, _ in
            throw DiaryServiceError.unknown
        }

        public var updateLog: @Sendable (RequestContext, String, UpdateLogRequest) async throws -> DiaryLog
        public var deleteLog: @Sendable (RequestContext, String) async throws -> Void
        public var fetchFood: @Sendable (RequestContext, String) async throws -> FoodDetail = { _, _ in
            throw DiaryServiceError.unknown
        }

        public var lastUsed: @Sendable (RequestContext, String, LocalDiaryDate, MealSlot?) async throws
            -> RecentLogItem? = { _, _, _, _ in nil }
    }

    @Dependency(\.logEditorClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .task:
                let client = client
                let context = state.requestContext
                return .merge(
                    .run { send in
                        guard let fetched = try? await client.fetchUnits(context), !fetched.isEmpty else {
                            return
                        }
                        await send(.unitsLoaded(context: context, units: fetched))
                    },
                    .run { [productID = state.productID] send in
                        guard let productID,
                              let food = try? await client.fetchFood(context, productID) else { return }
                        await send(.foodLoaded(context: context, food: food))
                    },
                    .run { [productID = state.productID, date = state.date, slot = state.mealSlot] send in
                        guard let productID,
                              let recent = try? await client.lastUsed(context, productID, date, slot)
                        else { return }
                        await send(.historyLoaded(
                            context: context,
                            quantities: recent.topQuantities.map(\.quantity),
                        ))
                    },
                )

            case let .unitsLoaded(context, units):
                guard Self.isCurrent(context, in: state), !units.isEmpty else { return .none }
                state.units = State.fallbackUnits(including: state.unit, supplied: units)
                return .none

            case let .foodLoaded(context, food):
                guard Self.isCurrent(context, in: state) else { return .none }
                state.food = food
                return .none

            case let .historyLoaded(context, quantities):
                guard Self.isCurrent(context, in: state) else { return .none }
                state.history = quantities
                return .none

            case let .quickAmountSelected(quantity):
                guard state.canEdit else { return .none }
                state.amount = quantity.amount
                state.unit = quantity.unit
                return .none

            case let .amountChanged(value):
                guard state.canEdit else { return .none }
                state.amount = value
                return .none

            case let .unitChanged(value):
                guard state.canEdit else { return .none }
                state.unit = value
                return .none

            case let .mealSlotChanged(value):
                guard state.canEdit else { return .none }
                state.mealSlot = value
                return .none

            case let .notesChanged(value):
                guard state.canEdit else { return .none }
                state.notes = value
                return .none

            case .retry:
                guard case .failed = state.phase else { return .none }
                state.phase = .editing
                return .none

            case .saveTapped:
                guard state.canSave else { return .none }
                let requestID = uuid()
                state.phase = .saving(requestID: requestID)

                let trimmedNotes = state.notes.trimmingCharacters(in: .whitespacesAndNewlines)
                let request = UpdateLogRequest(
                    mealSlot: state.mealSlot.map { OptionalField<MealSlot>.value($0) } ?? .null,
                    quantity: NutritionQuantity(amount: wireLogAmount(state.amount), unit: state.unit),
                    notes: trimmedNotes.isEmpty ? .null : .value(trimmedNotes),
                    expectedUpdatedAt: state.updatedAt,
                )
                let client = client
                let context = state.requestContext
                let logID = state.logID
                return .run { send in
                    do {
                        let updated = try await client.updateLog(context, logID, request)
                        await send(.saveSucceeded(context: context, requestID: requestID, log: updated))
                    } catch {
                        await send(.saveFailed(
                            context: context,
                            requestID: requestID,
                            failure: Self.mapEditor(error),
                        ))
                    }
                }

            case let .saveSucceeded(context, requestID, log):
                guard Self.isCurrent(context, in: state),
                      case let .saving(active) = state.phase,
                      active == requestID else { return .none }
                state.lastSavedLog = log
                state.phase = .saved
                return .send(.delegate(.saved(
                    presentationID: state.presentationID,
                    logID: state.logID,
                    date: state.date,
                    authoritativeDiaryLog: log,
                    generation: state.sessionGeneration,
                )))

            case let .saveFailed(context, requestID, failure):
                guard Self.isCurrent(context, in: state),
                      case let .saving(active) = state.phase,
                      active == requestID else { return .none }
                switch failure {
                case .unauthorized:
                    state.phase = .sessionExpired
                    return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                case .cancelled:
                    state.phase = .editing
                    return .none
                case .changedElsewhere:
                    state.phase = .changedElsewhere
                    return .none
                case let .message(message):
                    state.phase = .failed(message)
                    return .none
                }

            case .reloadTapped:
                guard state.phase == .changedElsewhere else { return .none }
                let requestID = uuid()
                state.phase = .reloading(requestID: requestID)
                let client = client
                let context = state.requestContext
                let logID = state.logID
                return .run { send in
                    do {
                        let log = try await client.fetchLog(context, logID)
                        await send(.reloadSucceeded(context: context, requestID: requestID, log: log))
                    } catch {
                        await send(.reloadFailed(
                            context: context,
                            requestID: requestID,
                            failure: Self.mapEditor(error),
                        ))
                    }
                }

            case let .reloadSucceeded(context, requestID, log):
                guard Self.isCurrent(context, in: state),
                      state.phase == .reloading(requestID: requestID) else { return .none }
                var reloaded = State(
                    log: log,
                    date: state.date,
                    accountID: state.accountID,
                    sessionGeneration: state.sessionGeneration,
                    presentationID: state.presentationID,
                    units: state.units,
                )
                let refreshDiary = Effect<Action>.send(.delegate(.reloaded(date: state.date)))
                guard reloaded.productID == state.productID else {
                    state = reloaded
                    return .merge(refreshDiary, .send(.task))
                }
                reloaded.food = state.food
                reloaded.history = state.history
                state = reloaded
                return refreshDiary

            case let .reloadFailed(context, requestID, failure):
                guard Self.isCurrent(context, in: state),
                      state.phase == .reloading(requestID: requestID) else { return .none }
                switch failure {
                case .unauthorized:
                    state.phase = .sessionExpired
                    return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                case .cancelled, .changedElsewhere:
                    state.phase = .changedElsewhere
                    return .none
                case let .message(message):
                    state.phase = .failed(message)
                    return .none
                }

            case .deleteRequested:
                guard state.canEdit else { return .none }
                state.confirmation = .delete
                return .none

            case .deleteCancelled:
                state.confirmation = .none
                return .none

            case .confirmDelete:
                guard state.canEdit else { return .none }
                state.confirmation = .none
                let requestID = uuid()
                state.phase = .deleting(requestID: requestID)
                let client = client
                let context = state.requestContext
                let logID = state.logID
                return .run { send in
                    do {
                        try await client.deleteLog(context, logID)
                        await send(.deleteSucceeded(context: context, requestID: requestID))
                    } catch {
                        await send(.deleteFailed(
                            context: context,
                            requestID: requestID,
                            failure: Self.mapEditor(error),
                        ))
                    }
                }

            case let .deleteSucceeded(context, requestID):
                guard Self.isCurrent(context, in: state),
                      case let .deleting(active) = state.phase,
                      active == requestID else { return .none }
                state.phase = .deleted
                return .send(.delegate(.deleted(
                    presentationID: state.presentationID,
                    logID: state.logID,
                    date: state.date,
                    generation: state.sessionGeneration,
                )))

            case let .deleteFailed(context, requestID, failure):
                guard Self.isCurrent(context, in: state),
                      case let .deleting(active) = state.phase,
                      active == requestID else { return .none }
                switch failure {
                case .unauthorized:
                    state.phase = .sessionExpired
                    return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                case .cancelled:
                    state.phase = .failed(String(localized: "diary.editor.delete.cancelled"))
                    return .none
                case .changedElsewhere:
                    state.phase = .changedElsewhere
                    return .none
                case let .message(message):
                    state.phase = .failed(message)
                    return .none
                }

            case .backTapped:
                if state.isBusy {
                    return .none
                }
                if state.hasUnsavedChanges {
                    state.isDiscardConfirmationPresented = true
                    return .none
                }
                return .send(.delegate(.dismiss))

            case .discardConfirmed:
                state.isDiscardConfirmationPresented = false
                return .send(.delegate(.dismiss))

            case .discardCancelled:
                state.isDiscardConfirmationPresented = false
                return .none

            case .delegate:
                return .none
            }
        }
    }

    private static func isCurrent(_ context: RequestContext, in state: State) -> Bool {
        context == state.requestContext
    }

    private static func mapEditor(_ error: Error) -> EditorFailure {
        if isUnauthorizedDiaryError(error) {
            return .unauthorized
        }
        if isCancelledDiaryError(error) || error is CancellationError {
            return .cancelled
        }
        if case DiaryServiceError.conflict = error {
            return .changedElsewhere
        }
        return .message(diaryErrorMessage(error))
    }
}

public extension DependencyValues {
    var logEditorClient: FoodLogEntry.Client {
        get { self[LogEditorClientKey.self] }
        set { self[LogEditorClientKey.self] = newValue }
    }
}

private enum LogEditorClientKey: DependencyKey {
    static let liveValue: FoodLogEntry.Client = .init(
        fetchUnits: { _ in [] },
        updateLog: { _, _, _ in throw DiaryServiceError.unknown },
        deleteLog: { _, _ in throw DiaryServiceError.unknown },
    )
    static let testValue: FoodLogEntry.Client = liveValue
}

public extension FoodLogEntry {
    struct Content: View {
        @Bindable private var store: StoreOf<FoodLogEntry>
        @FocusState private var focusedField: LogFormField?
        private let presentation: EditorPresentation

        public init(store: StoreOf<FoodLogEntry>, presentation: EditorPresentation = .page) {
            self.store = store
            self.presentation = presentation
        }

        public var body: some View {
            List {
                errorSection
                    .listRowBackground(FamilyPalette.card)
                headerSection
                FoodLogForm(
                    amount: amountBinding,
                    unit: unitBinding,
                    units: store.units,
                    mealSlot: mealSlotBinding,
                    notes: notesBinding,
                    focusedField: $focusedField,
                    amountFocused: focusedField == .amount,
                    quickAmounts: quickAmounts(food: store.food, history: store.history),
                    onQuickAmount: { store.send(.quickAmountSelected($0)) },
                    validationMessage: store.validationMessage,
                    isSubmitting: !store.canEdit,
                    mealSlotIdentifier: "diary.editor.mealSlot",
                    amountIdentifier: "diary.editor.amount",
                    unitIdentifier: "diary.editor.unit",
                    validationIdentifier: "diary.editor.validation",
                    notesIdentifier: "diary.editor.notes",
                )
                .listRowBackground(FamilyPalette.card)
                nutritionSection
                if store.canEdit {
                    deleteSection
                        .listRowBackground(FamilyPalette.card)
                }
            }
            .listSectionSpacing(Spacing.s)
            .contentMargins(.top, 0, for: .scrollContent)
            .keepsCompositionVisible(
                whileTypingAmount: focusedField == .amount,
                quickAmountCount: quickAmounts(food: store.food, history: store.history).count,
                isAmountValid: store.validationMessage == nil,
            )
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
            .navigationTitle(String(localized: "diary.editor.title"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(
                presentation.usesCancel || store.isBusy || store.hasUnsavedChanges,
            )
            .toolbar {
                // Sheets and panes have no parent to go back to, so Cancel
                // sends the same backTapped flow (dirty confirms first).
                if presentation.usesCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) {
                            store.send(.backTapped)
                        }
                        .disabled(store.isBusy)
                        .accessibilityIdentifier("diary.editor.cancel")
                    }
                }
                if store.hasUnsavedChanges, !store.isBusy, !presentation.usesCancel {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            store.send(.backTapped)
                        } label: {
                            Label(String(localized: "diary.editor.back"), systemImage: "chevron.left")
                        }
                        .accessibilityIdentifier("diary.editor.back")
                    }
                }
                ToolbarItem(placement: .keyboard) {
                    Button(String(localized: "diary.editor.keyboardDone")) {
                        focusedField = nil
                    }
                    .accessibilityIdentifier("diary.editor.keyboardDone")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save() } label: {
                        HStack(spacing: Spacing.s) {
                            if case .saving = store.phase {
                                ProgressView().controlSize(.small)
                            }
                            Text(String(localized: "diary.editor.save"))
                        }
                    }
                    .disabled(!store.canSave)
                    .accessibilityIdentifier("diary.editor.save")
                }
            }
            .confirmationDialog(
                store.deleteConfirmationMessage,
                isPresented: deleteConfirmationBinding,
            ) {
                Button(String(localized: "diary.editor.delete.confirm.action"), role: .destructive) {
                    Task { await store.send(.confirmDelete).finish() }
                }
                .accessibilityIdentifier("diary.editor.delete.confirm")
                Button(String(localized: "diary.common.cancel"), role: .cancel) {
                    store.send(.deleteCancelled)
                }
            }
            .confirmationDialog(
                String(localized: "diary.editor.discard.title"),
                isPresented: Binding(
                    get: { store.isDiscardConfirmationPresented },
                    set: {
                        if !$0 {
                            store.send(.discardCancelled)
                        }
                    },
                ),
                titleVisibility: .visible,
            ) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    store.send(.discardConfirmed)
                }
                .accessibilityIdentifier("diary.editor.discard.confirm")
                Button(String(localized: "diary.common.cancel"), role: .cancel) {
                    store.send(.discardCancelled)
                }
            }
            .task {
                await store.send(.task).finish()
            }
        }

        private var deleteConfirmationBinding: Binding<Bool> {
            Binding(
                get: { store.confirmation == .delete },
                set: { presented in
                    if !presented {
                        store.send(.deleteCancelled)
                    }
                },
            )
        }

        private var amountBinding: Binding<String> {
            Binding(
                get: { store.amount },
                set: { store.send(.amountChanged($0)) },
            )
        }

        private var unitBinding: Binding<String> {
            Binding(
                get: { store.unit },
                set: { store.send(.unitChanged($0)) },
            )
        }

        private var mealSlotBinding: Binding<MealSlot?> {
            Binding(
                get: { store.mealSlot },
                set: { store.send(.mealSlotChanged($0)) },
            )
        }

        private var notesBinding: Binding<String> {
            Binding(
                get: { store.notes },
                set: { store.send(.notesChanged($0)) },
            )
        }

        @ViewBuilder
        private var errorSection: some View {
            switch store.phase {
            case let .failed(message):
                Section {
                    Notice(message: message, tone: .error, messageIdentifier: "diary.editor.error")
                    Button(String(localized: "diary.common.retry")) {
                        store.send(.retry)
                    }
                    .accessibilityIdentifier("diary.editor.retry")
                }
            case .changedElsewhere:
                Section {
                    EditConflictNotice(identifierPrefix: "diary.editor") { store.send(.reloadTapped) }
                }
            case .sessionExpired:
                Section {
                    Notice(
                        message: String(localized: "diary.error.sessionExpired"),
                        tone: .error,
                        systemImage: "person.crop.circle.badge.exclamationmark",
                        messageIdentifier: "diary.editor.sessionExpired",
                    )
                }
            case .saved:
                Section {
                    Notice(
                        message: String(localized: "diary.editor.saved"),
                        tone: .success,
                        font: .body,
                        messageIdentifier: "diary.editor.saved",
                    )
                }
            case .deleted:
                Section {
                    Notice(
                        message: String(localized: "diary.editor.deleted"),
                        tone: .success,
                        font: .body,
                        messageIdentifier: "diary.editor.deleted",
                    )
                }
            default:
                EmptyView()
            }
        }

        @ViewBuilder
        private var nutritionSection: some View {
            if let nutrients = store.nutritionPreview {
                FoodLogComposition(nutrients: nutrients, identifierPrefix: "diary.editor.nutrition")
                FoodLogOtherNutrients(
                    nutrients: nutrients,
                    tableIdentifier: "diary.editor.nutrition.table",
                )
            } else if store.validationMessage != nil {
                FoodLogComposition(nutrients: [], identifierPrefix: "diary.editor.nutrition")
            } else {
                Section {
                    Text(String(localized: "diary.editor.nutrition.unavailable"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("diary.editor.nutrition.unavailable")
                }
                .listRowBackground(FamilyPalette.card)
            }
        }

        private var headerSection: some View {
            Section {
                FoodLogHeader(
                    name: store.title,
                    details: [store.subtitle, store.date.relativeDisplayTitle()]
                        .compactMap(\.self)
                        .filter { !$0.isEmpty },
                )
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("diary.editor.header")
            }
            .listRowBackground(Color.clear)
            .listRowInsets(.vertical, 0)
        }

        /// One synchronous send. The store owns the effect lifecycle; clearing focus
        /// afterwards must not affect the always-mounted toolbar Save.
        private func save() {
            store.send(.saveTapped)
            focusedField = nil
        }

        private var deleteSection: some View {
            Section {
                Button(role: .destructive) {
                    focusedField = nil
                    store.send(.deleteRequested)
                } label: {
                    if case .deleting = store.phase {
                        HStack(spacing: Spacing.s) {
                            ProgressView().controlSize(.small)
                            Text(String(localized: "diary.editor.deleting"))
                        }
                    } else {
                        Text(String(localized: "diary.editor.delete"))
                    }
                }
                .disabled(store.isBusy)
                .accessibilityIdentifier("diary.editor.delete")
            }
        }
    }
}
