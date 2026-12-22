import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct GoalSettings {
    public typealias RequestContext = DiarySettings.RequestContext
    public typealias SettingsPhase<Value: Equatable & Sendable> = DiarySettings.SettingsPhase<Value>
    public typealias Lifecycle = DiarySettings.Lifecycle
    public typealias Failure = DiarySettings.Failure
    public enum GoalSaveState: Equatable, Sendable {
        case idle
        case saving
        case savedPendingDelivery
        case failed(String)
        case needsReconciliation(String, GoalReconciliation)
        case reconciling(String, GoalReconciliation)

        public var isSaving: Bool {
            switch self {
            case .saving, .reconciling: true
            default: false
            }
        }

        public var isReconciliation: Bool {
            switch self {
            case .needsReconciliation, .reconciling: true
            default: false
            }
        }

        public var errorMessage: String? {
            switch self {
            case let .failed(message),
                 let .needsReconciliation(message, _),
                 let .reconciling(message, _):
                message
            default:
                nil
            }
        }
    }

    /// Midnight crossed while the form was open: the typed draft is preserved
    /// and no PUT is allowed until the user explicitly reviews the new day.
    public enum DayReview: Equatable, Sendable {
        case none
        case required(String)
    }

    public enum GoalField: String, CaseIterable, Equatable, Sendable {
        case calories
        case protein
        case carbs
        case fat
    }

    public struct GoalTexts: Equatable, Sendable {
        public var calories = ""
        public var protein = ""
        public var carbs = ""
        public var fat = ""

        public init() {}

        public subscript(field: GoalField) -> String {
            get {
                switch field {
                case .calories: calories
                case .protein: protein
                case .carbs: carbs
                case .fat: fat
                }
            }
            set {
                switch field {
                case .calories: calories = newValue
                case .protein: protein = newValue
                case .carbs: carbs = newValue
                case .fat: fat = newValue
                }
            }
        }
    }

    public struct GoalReconciliation: Equatable, Sendable {
        public let context: RequestContext
        public let attempted: GoalTargetsDecimal
        public let previous: GoalSnapshot
        public let requestedDate: LocalDiaryDate
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let id: UUID
        public let accountID: String
        public let sessionGeneration: UInt64
        public let timeZone: TimeZone
        public let locale: Locale

        public var today: LocalDiaryDate

        public var goalPhase: SettingsPhase<GoalSnapshot> = .idle
        public var goalTexts = GoalTexts()
        public var loadedGoalTexts: [GoalField: String] = [:]
        public var unsupportedGoalFields: Set<GoalField> = []
        public var goalSave: GoalSaveState = .idle
        public var goalDayReview: DayReview = .none
        public var goalLoadToken = 0

        public var lifecycle: Lifecycle = .active

        public init(
            accountID: String,
            today: LocalDiaryDate,
            timeZone: TimeZone = .current,
            sessionGeneration: UInt64,
            id: UUID = UUID(),
            locale: Locale = .current,
        ) {
            self.id = id
            self.accountID = accountID
            self.sessionGeneration = sessionGeneration
            self.today = today
            self.timeZone = timeZone
            self.locale = locale
        }

        public var isSaving: Bool {
            goalSave.isSaving
        }

        public var isAwaitingSavedDelivery: Bool {
            goalSave == .savedPendingDelivery
        }

        public var isLeaveGuarded: Bool {
            hasUnsavedGoalChanges || isSaving || isAwaitingSavedDelivery
        }

        public var isSessionExpired: Bool {
            lifecycle == .expired
        }

        public var canEditForm: Bool {
            lifecycle == .active && !isSaving && !isAwaitingSavedDelivery
        }

        public var canSaveGoals: Bool {
            guard canEditForm, goalDayReview == .none, unsupportedGoalFields.isEmpty else { return false }
            switch goalSave {
            case .idle, .failed:
                break
            case .saving, .savedPendingDelivery, .needsReconciliation, .reconciling:
                return false
            }
            guard hasUnsavedGoalChanges else { return false }
            if case .loaded = goalPhase {
                return true
            } else {
                return false
            }
        }

        public var canEditGoalFields: Bool {
            canEditForm && !goalSave.isReconciliation
        }

        public var hasUnsavedGoalChanges: Bool {
            guard case .loaded = goalPhase else { return false }
            return goalTexts.calories != (loadedGoalTexts[.calories] ?? "")
                || goalTexts.protein != (loadedGoalTexts[.protein] ?? "")
                || goalTexts.carbs != (loadedGoalTexts[.carbs] ?? "")
                || goalTexts.fat != (loadedGoalTexts[.fat] ?? "")
        }

        public var goalValidationMessage: String? {
            guard case .loaded = goalPhase, unsupportedGoalFields.isEmpty else { return nil }
            guard hasUnsavedGoalChanges || goalSave.errorMessage != nil else { return nil }
            if case let .failure(error) = DiaryGoalForm.validate(
                calories: goalTexts.calories,
                protein: goalTexts.protein,
                carbs: goalTexts.carbs,
                fat: goalTexts.fat,
                locale: locale,
            ) {
                return error.message
            }
            return nil
        }

        public var goalSaveErrorMessage: String? {
            guard let message = goalSave.errorMessage else { return nil }
            return message == goalValidationMessage ? nil : message
        }

        public var goalStatusMessage: String? {
            guard case let .loaded(snapshot) = goalPhase else { return nil }
            switch (snapshot.source, snapshot.effectiveFrom) {
            case (.default, _):
                return String(localized: "settings.goals.status.default")
            case let (.saved, effectiveFrom?):
                return String(format: String(localized: "settings.goals.status.savedFrom"), effectiveFrom.formatted)
            case (.saved, nil):
                return String(localized: "settings.goals.status.savedToday")
            }
        }

        public var goalUnsupportedMessage: String? {
            unsupportedGoalFields.isEmpty
                ? nil
                : String(localized: "settings.goals.error.unsupported")
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                settingsID: id,
            )
        }
    }

    public enum Action: Equatable, Sendable {
        case task
        case load
        case todayChanged(LocalDiaryDate)
        case closeTapped
        case retryGoals
        case goalFieldChanged(GoalField, String)
        case saveGoals
        case reviewNewDayGoal
        case checkSavedGoal
        case goalReceived(
            context: RequestContext,
            token: Int,
            date: LocalDiaryDate,
            result: Result<GoalSnapshot, Failure>,
        )
        case goalSaveReceived(context: RequestContext, token: Int, result: Result<GoalSnapshot, Failure>)
        case goalReconcileReceived(context: RequestContext, token: Int, result: Result<GoalSnapshot, Failure>)
        case goalReloadedForNewDay(
            context: RequestContext,
            token: Int,
            preserveDraft: Bool,
            result: Result<GoalSnapshot, Failure>,
        )
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case goalSaved(
            settingsID: UUID,
            generation: UInt64,
            targets: DiaryGoalTargets,
            effectiveDate: LocalDiaryDate,
        )
        case sessionExpired(settingsID: UUID, generation: UInt64)
        case close(settingsID: UUID)
    }

    @Dependency(\.diarySettingsClient) private var client

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .task:
                guard state.goalPhase == .idle, state.canEditForm else { return .none }
                return .send(.load)

            case .load:
                guard state.canEditForm else { return .none }
                state.goalLoadToken += 1
                state.goalPhase = .loading
                state.goalSave = .idle
                return fetchGoal(context: state.requestContext, token: state.goalLoadToken, date: state.today)

            case .closeTapped:
                guard !state.isSaving, !state.isAwaitingSavedDelivery else { return .none }
                return .send(.delegate(.close(settingsID: state.id)))

            case let .todayChanged(date):
                state.today = date
                return .none

            case .retryGoals:
                guard state.canEditForm else { return .none }
                state.goalLoadToken += 1
                let token = state.goalLoadToken
                let date = state.today
                state.goalPhase = .loading
                state.goalSave = .idle
                return fetchGoal(context: state.requestContext, token: token, date: date)

            case let .goalFieldChanged(field, text):
                guard state.canEditGoalFields else { return .none }
                state.goalTexts[field] = text
                if state.unsupportedGoalFields.contains(field),
                   let value = DiaryGoalForm.decimal(state.goalTexts[field], locale: state.locale),
                   DiaryGoalForm.isSupportedDecimal(value)
                {
                    state.unsupportedGoalFields.remove(field)
                }
                switch state.goalSave {
                case .failed:
                    state.goalSave = .idle
                default:
                    break
                }
                return .none

            case .saveGoals:
                guard state.canSaveGoals,
                      case let .loaded(previous) = state.goalPhase else { return .none }

                switch DiaryGoalForm.validate(
                    calories: state.goalTexts.calories,
                    protein: state.goalTexts.protein,
                    carbs: state.goalTexts.carbs,
                    fat: state.goalTexts.fat,
                    locale: state.locale,
                ) {
                case let .failure(error):
                    state.goalSave = .failed(error.message)
                    return .none
                case let .success(targets):
                    let currentToday = state.today
                    guard previous.requestedDate == currentToday else {
                        state.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
                        state.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
                        let reloadToken = Self.next(&state.goalLoadToken)
                        return reloadGoal(
                            context: state.requestContext,
                            token: reloadToken,
                            preserveDraft: true,
                            date: state.today,
                        )
                    }

                    let token = state.goalLoadToken
                    let context = state.requestContext
                    let request = SaveGoalRequest(
                        localDate: currentToday,
                        deviceTimeZone: state.timeZone.identifier,
                        exactTargets: targets,
                    )
                    state.goalSave = .saving
                    let client = client
                    return .run { send in
                        do {
                            let snapshot = try await client.saveGoal(context, request)
                            await send(.goalSaveReceived(context: context, token: token, result: .success(snapshot)))
                        } catch {
                            await send(.goalSaveReceived(
                                context: context,
                                token: token,
                                result: .failure(DiarySettings.mapFailure(error)),
                            ))
                        }
                    }
                }

            case .reviewNewDayGoal:
                guard state.lifecycle == .active,
                      !state.isSaving,
                      case .required = state.goalDayReview else { return .none }
                if case let .loaded(snapshot) = state.goalPhase,
                   snapshot.requestedDate == state.today
                {
                    state.goalDayReview = .none
                    state.goalSave = .idle
                    return .none
                }
                let token = Self.next(&state.goalLoadToken)
                return reloadGoal(
                    context: state.requestContext,
                    token: token,
                    preserveDraft: true,
                    date: state.today,
                )

            case .checkSavedGoal:
                guard state.lifecycle == .active,
                      !state.isSaving,
                      case let .needsReconciliation(message, pending) = state.goalSave
                else {
                    return .none
                }
                return performGoalReconciliation(
                    pending,
                    token: state.goalLoadToken,
                    message: message,
                    state: &state,
                )

            case let .goalReceived(context, token, date, result):
                guard Self.isCurrent(context, in: state),
                      token == state.goalLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                switch result {
                case let .failure(failure):
                    if failure == .unauthorized {
                        return expire(state: &state)
                    }
                    state.goalPhase = .failed(failure.message, pose: .from(failure))
                    return .none
                case let .success(snapshot):
                    guard snapshot.requestedDate == date, date == state.today else {
                        state.goalPhase = .failed(String(localized: "settings.goals.error.dayChanged"))
                        let reloadToken = Self.next(&state.goalLoadToken)
                        return reloadGoal(
                            context: context,
                            token: reloadToken,
                            preserveDraft: false,
                            date: state.today,
                        )
                    }
                    applyLoadedGoal(state: &state, snapshot: snapshot)
                    return .none
                }

            case let .goalSaveReceived(context, token, result):
                guard Self.isCurrent(context, in: state),
                      token == state.goalLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                switch result {
                case let .success(snapshot):
                    return applySavedGoal(state: &state, snapshot: snapshot)
                case let .failure(failure):
                    switch failure {
                    case .unauthorized:
                        state.goalSave = .failed(failure.message)
                        return expire(state: &state)
                    case let .rejected(message), let .message(message):
                        state.goalSave = .failed(message)
                        return .none
                    case .ambiguous, .unreachable, .cancelled:
                        let message = failure.message
                        guard case let .loaded(previous) = state.goalPhase else {
                            state.goalSave = .failed(message)
                            return .none
                        }
                        let attempt = GoalReconciliation(
                            context: context,
                            attempted: Self.exactTargets(from: state.goalTexts, locale: state.locale),
                            previous: previous,
                            requestedDate: state.today,
                        )
                        state.goalSave = .needsReconciliation(message, attempt)
                        return performGoalReconciliation(
                            attempt,
                            token: token,
                            message: message,
                            state: &state,
                        )
                    }
                }

            case let .goalReconcileReceived(context, token, result):
                guard Self.isCurrent(context, in: state),
                      token == state.goalLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                guard case let .reconciling(_, pending) = state.goalSave,
                      pending.context == context else { return .none }
                switch result {
                case let .failure(failure):
                    if failure == .unauthorized {
                        state.goalSave = .failed(failure.message)
                        return expire(state: &state)
                    }
                    state.goalSave = .needsReconciliation(
                        String(localized: "settings.goals.error.reconcileFailed"),
                        pending,
                    )
                    return .none
                case let .success(snapshot):
                    if Self.matches(snapshot.targets, pending.attempted, locale: state.locale) {
                        return applySavedGoal(state: &state, snapshot: snapshot)
                    }
                    // The write did not land (or another writer won). Keep the
                    // user's exact draft; only the comparison baseline moves.
                    state.goalPhase = .loaded(snapshot)
                    state.goalSave = .failed(Self.matches(
                        snapshot.targets,
                        pending.previous.targets,
                        locale: state.locale,
                    )
                        ? String(localized: "settings.goals.error.reconciled")
                        : String(localized: "settings.goals.error.reconciledChanged"))
                    return .none
                }

            case let .goalReloadedForNewDay(context, token, preserveDraft, result):
                guard Self.isCurrent(context, in: state),
                      token == state.goalLoadToken,
                      state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
                let previous: GoalSnapshot? = if case let .loaded(snapshot) = state.goalPhase {
                    snapshot
                } else {
                    nil
                }
                switch result {
                case let .failure(failure):
                    if failure == .unauthorized {
                        return expire(state: &state)
                    }
                    state.goalPhase = previous.map { .loaded($0) } ?? .failed(failure.message, pose: .from(failure))
                    state.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
                    state.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
                case let .success(snapshot) where snapshot.requestedDate == state.today:
                    if preserveDraft {
                        state.goalPhase = .loaded(snapshot)
                        state.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
                        state.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
                    } else {
                        applyLoadedGoal(state: &state, snapshot: snapshot)
                    }
                case .success:
                    state.goalPhase = previous
                        .map { .loaded($0) } ?? .failed(String(localized: "settings.goals.error.dayChanged"))
                    state.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
                    state.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
                }
                return .none

            case .delegate:
                return .none
            }
        }
    }

    private func fetchGoal(context: RequestContext, token: Int, date: LocalDiaryDate) -> Effect<Action> {
        let client = client
        return .run { send in
            do {
                let snapshot = try await client.fetchGoal(context, date)
                await send(.goalReceived(context: context, token: token, date: date, result: .success(snapshot)))
            } catch {
                await send(.goalReceived(
                    context: context,
                    token: token,
                    date: date,
                    result: .failure(DiarySettings.mapLoadFailure(error)),
                ))
            }
        }
    }

    private func reloadGoal(
        context: RequestContext,
        token: Int,
        preserveDraft: Bool,
        date: LocalDiaryDate,
    ) -> Effect<Action> {
        let client = client
        return .run { send in
            do {
                let snapshot = try await client.fetchGoal(context, date)
                await send(.goalReloadedForNewDay(
                    context: context,
                    token: token,
                    preserveDraft: preserveDraft,
                    result: .success(snapshot),
                ))
            } catch {
                await send(.goalReloadedForNewDay(
                    context: context,
                    token: token,
                    preserveDraft: preserveDraft,
                    result: .failure(DiarySettings.mapLoadFailure(error)),
                ))
            }
        }
    }

    private func performGoalReconciliation(
        _ pending: GoalReconciliation,
        token: Int,
        message: String,
        state: inout State,
    ) -> Effect<Action> {
        state.goalSave = .reconciling(message, pending)
        let client = client
        let context = pending.context
        return .run { send in
            do {
                let snapshot = try await client.fetchGoal(context, pending.requestedDate)
                await send(.goalReconcileReceived(context: context, token: token, result: .success(snapshot)))
            } catch {
                await send(.goalReconcileReceived(
                    context: context,
                    token: token,
                    result: .failure(DiarySettings.mapFailure(error)),
                ))
            }
        }
    }

    private func expire(state: inout State) -> Effect<Action> {
        guard state.lifecycle == .active, !state.isAwaitingSavedDelivery else { return .none }
        state.lifecycle = .expired
        let message = String(localized: "diary.error.sessionExpired")
        state.goalPhase = .failed(message, pose: .signedOut)
        if state.goalSave.isSaving {
            state.goalSave = .failed(message)
        }
        return .send(.delegate(.sessionExpired(
            settingsID: state.id,
            generation: state.sessionGeneration,
        )))
    }

    private func applyLoadedGoal(state: inout State, snapshot: GoalSnapshot) {
        let exact = snapshot.exactTargets ?? Self.exactTargets(from: snapshot.targets)
        let values: [GoalField: Decimal] = [
            .calories: exact.calorieTarget,
            .protein: exact.proteinTargetG,
            .carbs: exact.carbsTargetG,
            .fat: exact.fatTargetG,
        ]
        let texts = values.mapValues { DiaryGoalForm.text(forDecimal: $0, locale: state.locale) }
        state.unsupportedGoalFields = Set(values.compactMap { field, value in
            DiaryGoalForm.isSupportedDecimal(value) ? nil : field
        })
        state.loadedGoalTexts = texts
        state.goalPhase = .loaded(snapshot)
        state.goalTexts.calories = texts[.calories] ?? ""
        state.goalTexts.protein = texts[.protein] ?? ""
        state.goalTexts.carbs = texts[.carbs] ?? ""
        state.goalTexts.fat = texts[.fat] ?? ""
        state.goalSave = .idle
        state.goalDayReview = .none
    }

    private func applySavedGoal(state: inout State, snapshot: GoalSnapshot) -> Effect<Action> {
        applyLoadedGoal(state: &state, snapshot: snapshot)
        state.goalSave = .savedPendingDelivery
        return .send(.delegate(.goalSaved(
            settingsID: state.id,
            generation: state.sessionGeneration,
            targets: CalCoStoreMapping.diaryGoal(from: snapshot),
            effectiveDate: snapshot.requestedDate,
        )))
    }

    private static func isCurrent(_ context: RequestContext, in state: State) -> Bool {
        context == state.requestContext
    }

    private static func next(_ token: inout Int) -> Int {
        token += 1
        return token
    }

    private static func exactTargets(from texts: GoalTexts, locale: Locale) -> GoalTargetsDecimal {
        GoalTargetsDecimal(
            calorieTarget: DiaryGoalForm.decimal(texts.calories, locale: locale) ?? .zero,
            proteinTargetG: DiaryGoalForm.decimal(texts.protein, locale: locale) ?? .zero,
            carbsTargetG: DiaryGoalForm.decimal(texts.carbs, locale: locale) ?? .zero,
            fatTargetG: DiaryGoalForm.decimal(texts.fat, locale: locale) ?? .zero,
        )
    }

    private static func exactTargets(from targets: GoalTargets) -> GoalTargetsDecimal {
        GoalTargetsDecimal(
            calorieTarget: GoalDecimalMath.exactDecimal(for: targets.calorieTarget) ?? .zero,
            proteinTargetG: GoalDecimalMath.exactDecimal(for: targets.proteinTargetG) ?? .zero,
            carbsTargetG: GoalDecimalMath.exactDecimal(for: targets.carbsTargetG) ?? .zero,
            fatTargetG: GoalDecimalMath.exactDecimal(for: targets.fatTargetG) ?? .zero,
        )
    }

    private static func matches(_ targets: GoalTargets, _ exact: GoalTargetsDecimal, locale: Locale) -> Bool {
        DiaryGoalForm.matches(targets.calorieTarget, exact.calorieTarget, locale: locale)
            && DiaryGoalForm.matches(targets.proteinTargetG, exact.proteinTargetG, locale: locale)
            && DiaryGoalForm.matches(targets.carbsTargetG, exact.carbsTargetG, locale: locale)
            && DiaryGoalForm.matches(targets.fatTargetG, exact.fatTargetG, locale: locale)
    }

    private static func matches(_ targets: GoalTargets, _ other: GoalTargets, locale: Locale) -> Bool {
        DiaryGoalForm.matches(targets.calorieTarget, decimal(other.calorieTarget), locale: locale)
            && DiaryGoalForm.matches(targets.proteinTargetG, decimal(other.proteinTargetG), locale: locale)
            && DiaryGoalForm.matches(targets.carbsTargetG, decimal(other.carbsTargetG), locale: locale)
            && DiaryGoalForm.matches(targets.fatTargetG, decimal(other.fatTargetG), locale: locale)
    }

    private static func decimal(_ value: Double) -> Decimal {
        GoalDecimalMath.exactDecimal(for: value) ?? .zero
    }
}

public extension GoalSettings {
    struct Content: View {
        @Bindable private var store: StoreOf<GoalSettings>
        // Split pane with a lone detail: system Back would only reach the
        // empty pane, so hide it; the guarded chevron below still discards.
        private let hidesBack: Bool
        @SwiftUI.State private var isDiscardPresented = false
        @FocusState private var focusedField: SettingsField?

        private enum SettingsField: Hashable {
            case calories
            case protein
            case carbs
            case fat
        }

        public init(store: StoreOf<GoalSettings>, hidesBack: Bool = false) {
            self.store = store
            self.hidesBack = hidesBack
        }

        public var body: some View {
            Form { goalSection }
                .scrollContentBackground(.hidden)
                .background(FamilyPalette.paper)
                .accessibilityIdentifier("settings.goals")
                .navigationTitle(String(localized: "settings.goals.title"))
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarBackButtonHidden(store.isLeaveGuarded || hidesBack)
                .interactiveDismissDisabled(store.isLeaveGuarded)
                .toolbar {
                    if store.isLeaveGuarded {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                isDiscardPresented = true
                            } label: {
                                Label(String(localized: "library.common.back"), systemImage: "chevron.left")
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .disabled(store.isSaving || store.isAwaitingSavedDelivery)
                            .accessibilityIdentifier("settings.goals.back")
                        }
                    }
                    if store.goalDayReview == .none, !store.goalSave.isReconciliation {
                        ToolbarItem(placement: .confirmationAction) {
                            Button { store.send(.saveGoals) } label: {
                                saveButtonLabel(
                                    title: String(localized: "settings.goals.save"),
                                    saving: store.goalSave == .saving,
                                )
                            }
                            .disabled(!store.canSaveGoals)
                            .accessibilityIdentifier("settings.goals.save")
                        }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button(String(localized: "diary.editor.keyboardDone")) {
                            focusedField = nil
                        }
                        .accessibilityIdentifier("settings.keyboard.done")
                    }
                }
                .alert(String(localized: "diary.editor.discard.title"), isPresented: $isDiscardPresented) {
                    Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                        store.send(.closeTapped)
                    }
                    Button(String(localized: "diary.common.cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized: "editor.discard.message"))
                }
                .task { await store.send(.task).finish() }
        }

        private func goalBinding(_ field: GoalSettings.GoalField) -> Binding<String> {
            Binding(
                get: { store.goalTexts[field] },
                set: { store.send(.goalFieldChanged(field, $0)) },
            )
        }

        private func focusField(_ field: GoalSettings.GoalField) -> SettingsField {
            switch field {
            case .calories: .calories
            case .protein: .protein
            case .carbs: .carbs
            case .fat: .fat
            }
        }

        private var goalSection: some View {
            Section {
                switch store.goalPhase {
                case .idle, .loading:
                    loadingRow(identifier: "settings.goals.loading")
                case let .failed(message, pose):
                    loadFailureRow(
                        message: message,
                        pose: pose,
                        identifier: "settings.goals.error",
                        retryIdentifier: "settings.goals.retry",
                    ) {
                        Task { await store.send(.retryGoals).finish() }
                    }
                case .loaded:
                    goalFields
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let status = store.goalStatusMessage {
                        Text(status)
                            .accessibilityIdentifier("settings.goals.status")
                    }
                    if case .loaded = store.goalPhase {
                        Text(String(localized: "settings.goals.historicalNote"))
                    }
                }
            }
            .listRowBackground(FamilyPalette.card)
        }

        @ViewBuilder
        private var goalFields: some View {
            goalField(
                title: String(localized: "settings.goals.calories"),
                field: .calories,
                identifier: "settings.goals.calories",
            )
            goalField(
                title: String(localized: "settings.goals.protein"),
                field: .protein,
                identifier: "settings.goals.protein",
            )
            goalField(
                title: String(localized: "settings.goals.carbs"),
                field: .carbs,
                identifier: "settings.goals.carbs",
            )
            goalField(
                title: String(localized: "settings.goals.fat"),
                field: .fat,
                identifier: "settings.goals.fat",
            )

            if store.goalValidationMessage != String(localized: "settings.goals.formula") {
                Text(String(localized: "settings.goals.formula"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let message = store.goalUnsupportedMessage {
                validationText(message, identifier: "settings.goals.unsupported")
            }
            if let message = store.goalValidationMessage {
                validationText(message, identifier: "settings.goals.validationError")
            }
            if let message = store.goalSaveErrorMessage {
                validationText(message, identifier: "settings.goals.error")
            }

            if showsGoalSaveControls {
                VStack(alignment: .leading, spacing: 10) {
                    goalSaveControls
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        /// Outside day-review/reconciliation the controls render nothing, so
        /// including their container would leave a blank form row.
        private var showsGoalSaveControls: Bool {
            if case .required = store.goalDayReview {
                return true
            }
            return store.goalSave.isReconciliation
        }

        @ViewBuilder
        private var goalSaveControls: some View {
            switch store.goalDayReview {
            case .required:
                Button(String(localized: "settings.goals.reviewDay")) {
                    focusedField = nil
                    Task { await store.send(.reviewNewDayGoal).finish() }
                }
                .buttonStyle(.bordered)
                .disabled(store.isSaving)
                .accessibilityIdentifier("settings.goals.reviewDay")
            default:
                if store.goalSave.isReconciliation {
                    Button(String(localized: "settings.goals.reconcile")) {
                        focusedField = nil
                        store.send(.checkSavedGoal)
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isSaving)
                    .accessibilityIdentifier("settings.goals.reconcile")
                }
            }
        }

        private func goalField(
            title: String,
            field: GoalSettings.GoalField,
            identifier: String,
        ) -> some View {
            // Match the app's other labelled fields (e.g. FoodLogForm Amount):
            // a secondary caption over a plain, borderless value, not a box.
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(title, text: goalBinding(field))
                    .multilineTextAlignment(.leading)
                    .focused($focusedField, equals: focusField(field))
                    .disabled(!store.canEditGoalFields)
                    .labelsHidden()
                    .accessibilityLabel(title)
                    .accessibilityIdentifier(identifier)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .keyboardType(.decimalPad)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func loadingRow(identifier: String) -> some View {
            ContentState(kind: .loading(message: String(localized: "settings.loading")), placement: .row)
                .accessibilityIdentifier(identifier)
        }

        private func loadFailureRow(
            message: String,
            pose: RingoFailurePose?,
            identifier: String,
            retryIdentifier: String,
            retry: @escaping @MainActor () -> Void,
        ) -> some View {
            ContentState.loadFailure(
                message: message,
                pose: pose,
                retry: UiAction(
                    String(localized: "diary.common.retry"),
                    identifier: retryIdentifier,
                    perform: retry,
                ),
                messageIdentifier: identifier,
            )
        }

        private func validationText(_ message: String, identifier: String) -> some View {
            Notice(message: message, tone: .error, messageIdentifier: identifier)
        }

        private func saveButtonLabel(title: String, saving: Bool) -> some View {
            HStack(spacing: 8) {
                if saving {
                    ProgressView()
                        .accessibilityHidden(true)
                }
                Text(saving ? String(localized: "diary.editor.saving") : title)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }
}
