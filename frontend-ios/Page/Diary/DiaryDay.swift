import Accessibility
import ComposableArchitecture
import Foundation
import SwiftUI
import UIKit

@Reducer
public struct DiaryDay {
    @ObservableState
    public struct State: Equatable {
        public var diary: DiaryEntries.State
        public var latest: DiaryLatest.State
        public var deletions: DiaryDeletions.State
        public var rowActions: DiaryRowActions.State
        public var rowFailure: DiaryRowFailure?
        public var rowWorkStopped = false
        @Presents public var calendar: DiaryCalendar.State?

        public var displayedDay: DiaryDaySnapshot? {
            displayedDay(for: diary.selectedDate)
        }

        /// The snapshot for `date`, preferring the retained visible day only
        /// when it is actually that date. During a date change the retained
        /// day is still the previous date, so it must not stand in for the
        /// requested day.
        public func displayedDay(for date: LocalDiaryDate) -> DiaryDaySnapshot? {
            let day: DiaryDaySnapshot? = if let visible = diary.visibleDay, visible.date == date {
                visible
            } else if case let .settled(.success(cached)) = diary.cache.entry(for: date),
                      cached.date == date
            {
                cached
            } else {
                nil
            }
            guard let day else { return nil }
            let hidden = deletions.hiddenLogIDs(on: date)
            return DiaryDaySnapshot(
                date: day.date, logs: day.logs.filter { !hidden.contains($0.id) },
                goal: day.goal, prefs: day.prefs,
            )
        }

        /// Refreshing counts too: retrying a day that failed to load has no
        /// day to show until the request ends.
        public var showsDayPlaceholder: Bool {
            switch diary.phase {
            case .idle, .initialLoading: true
            case .loaded(_, .changingDate), .loaded(_, .refreshing): displayedDay == nil
            default: false
            }
        }

        public var busyLogIDs: Set<String> {
            deletions.busyLogIDs.union(rowActions.busyLogIDs)
        }

        public var canOpenNutrition: Bool {
            switch diary.phase {
            case .loaded(_, .changingDate): false
            case .loaded: deletions.hiddenLogIDs(on: selectedDate).isEmpty
            default: false
            }
        }

        /// Set by DiaryTab while a leave-guarded log editor is open in the
        /// landscape split: row mutations must not start underneath it.
        public var rowMutationsBlocked = false
        public var sessionExpiryForwarded: UInt64?
        public var copiedRequestIDs: Set<UUID>
        /// True for the two seconds the summary Ringo plays the celebration.
        public var isCelebratingProteinGoal = false
        /// The protein celebration is at most once per `DiaryDay` lifetime.
        public var didCelebrateProteinGoal = false
        public var highlightedLogID: String?
        var highlightTargetDate: LocalDiaryDate?
        var highlightRevision: UUID?
        var highlightTimerArmed = false

        public var today: LocalDiaryDate {
            diary.today
        }

        public var selectedDate: LocalDiaryDate {
            diary.selectedDate
        }

        public var sessionGeneration: UInt64 {
            diary.sessionGeneration
        }

        public init(
            date: LocalDiaryDate,
            today: LocalDiaryDate,
            sessionGeneration: UInt64,
            accountID: String = "",
            diaryCache: DiaryEntries.Cache = DiaryEntries.Cache(),
            latestCache: DiaryLatest.Cache = DiaryLatest.Cache(),
            sessionExpiryForwarded: UInt64? = nil,
            copiedRequestIDs: Set<UUID> = [],
        ) {
            let diaryState = DiaryEntries.State(
                date: date,
                today: today,
                sessionGeneration: sessionGeneration,
                cache: diaryCache,
            )
            diary = diaryState
            deletions = DiaryDeletions.State(accountID: accountID, generation: sessionGeneration)
            rowActions = DiaryRowActions.State(accountID: accountID, generation: sessionGeneration)
            latest = DiaryLatest.State(
                destinationDate: diaryState.selectedDate,
                today: diaryState.today,
                sessionGeneration: sessionGeneration,
                cache: latestCache,
                phase: .idle(destinationDate: diaryState.selectedDate),
            )
            self.sessionExpiryForwarded = sessionExpiryForwarded
            self.copiedRequestIDs = copiedRequestIDs
        }

        public init(
            diary: DiaryEntries.State,
            latest: DiaryLatest.State,
            accountID: String = "",
            sessionExpiryForwarded: UInt64? = nil,
            copiedRequestIDs: Set<UUID> = [],
        ) {
            self.diary = diary
            self.latest = latest
            deletions = DiaryDeletions.State(accountID: accountID, generation: diary.sessionGeneration)
            rowActions = DiaryRowActions.State(accountID: accountID, generation: diary.sessionGeneration)
            self.sessionExpiryForwarded = sessionExpiryForwarded
            self.copiedRequestIDs = copiedRequestIDs
        }
    }

    public enum Action: Equatable, Sendable {
        case diary(DiaryEntries.Action)
        case latest(DiaryLatest.Action)
        case deletions(DiaryDeletions.Action)
        case rowActions(DiaryRowActions.Action)
        case calendarTapped
        case calendar(PresentationAction<DiaryCalendar.Action>)
        case deleteRow(id: String)
        case moveRow(id: String, toSlot: MealSlot)
        case copyRow(id: String)
        case retryRowFailure
        case dismissRowFailure
        case stopRowWork
        case highlightLog(id: String, date: LocalDiaryDate)
        case highlightScrollCompleted(id: String, revision: UUID)
        case clearHighlight(id: String, revision: UUID)
        case proteinCelebrationFinished
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case deletionCommitted(id: UUID, intent: DiaryDeleteIntent)
        case logMoved(FoodLog, toSlot: MealSlot)
        case logCopied(FoodLog)
        case sessionExpired(selectedDate: LocalDiaryDate, generation: UInt64)
        case addFood(slot: MealSlot, date: LocalDiaryDate, generation: UInt64)
        case openLogEditor(id: String, date: LocalDiaryDate, generation: UInt64)
        case openMeals(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case copied(
            requestID: UUID,
            destinationDate: LocalDiaryDate,
            destinationSlot: MealSlot,
            sessionGeneration: UInt64,
            logs: [FoodLog],
        )
    }

    public init() {}

    @Dependency(\.continuousClock) private var clock
    @Dependency(\.uuid) private var uuid

    private enum CancelID: Hashable {
        case highlight
        case proteinCelebration
    }

    public var body: some ReducerOf<Self> {
        // Runs before the child scopes so a saved/deleted log is judged against
        // the day as it was before this action applies it.
        Reduce { state, action in
            proteinCelebration(&state, action: action)
        }
        Scope(state: \.diary, action: \.diary) {
            DiaryEntries()
        }
        Scope(state: \.latest, action: \.latest) {
            DiaryLatest()
        }
        Scope(state: \.deletions, action: \.deletions) {
            DiaryDeletions()
        }
        Scope(state: \.rowActions, action: \.rowActions) {
            DiaryRowActions()
        }
        Reduce { state, action in
            switch action {
            case .calendarTapped:
                guard !state.diary.isSessionExpired else { return .none }
                state.calendar = DiaryCalendar.State(
                    today: state.today,
                    selection: state.selectedDate,
                    sessionGeneration: state.sessionGeneration,
                )
                return .none

            case let .calendar(.presented(.delegate(delegate))):
                switch delegate {
                case let .selected(date):
                    state.calendar = nil
                    if date != state.selectedDate {
                        return .send(.diary(.selectDate(date)))
                    }
                    return .none
                case .cancelled:
                    state.calendar = nil
                    return .none
                case let .sessionExpired(generation):
                    state.calendar = nil
                    return expireSession(&state, generation: generation)
                }

            case .calendar:
                return .none

            case let .deleteRow(id):
                guard canStartRowWork(state), !state.busyLogIDs.contains(id),
                      let day = state.displayedDay,
                      let log = day.logs.first(where: { $0.id == id }) else { return .none }
                var effects: [Effect<Action>] = []
                if state.highlightedLogID == id {
                    clearHighlight(&state)
                    effects.append(.cancel(id: CancelID.highlight))
                }
                effects.append(.send(.deletions(.deleteNow(DiaryDeleteIntent(
                    logID: id, date: day.date, foodName: log.title, log: log,
                )))))
                return .concatenate(effects)

            case let .moveRow(id, toSlot):
                guard canStartRowWork(state), !state.busyLogIDs.contains(id),
                      let day = state.displayedDay,
                      let log = day.logs.first(where: { $0.id == id }),
                      day.prefs.isEnabled(toSlot), log.mealSlot != toSlot else { return .none }
                let intent = DiaryMoveIntent(
                    id: uuid(), logID: log.id, date: day.date, foodName: log.title, toSlot: toSlot,
                )
                return .send(.rowActions(.move(intent)))

            case let .copyRow(id):
                guard canStartRowWork(state), !state.busyLogIDs.contains(id),
                      state.diary.selectedDate != state.diary.today,
                      let day = state.displayedDay,
                      let log = day.logs.first(where: { $0.id == id }),
                      DiaryRowActionRules.canCopy(log, selectedDate: day.date, today: state.diary.today),
                      let item = log.itemReference,
                      let quantity = log.quantity else { return .none }
                let intent = DiaryCopyIntent(
                    id: uuid(),
                    sourceLogID: log.id,
                    sourceDate: day.date,
                    foodName: log.title,
                    destinationDate: state.diary.today,
                    timeZone: TimeZone.current.identifier,
                    mealSlot: log.mealSlot,
                    item: item,
                    quantity: quantity,
                    notes: log.notes,
                    idempotencyKey: uuid().uuidString.lowercased(),
                )
                return .send(.rowActions(.copy(intent)))

            case .retryRowFailure:
                guard canStartRowWork(state), let failure = state.rowFailure else { return .none }
                switch failure {
                case let .delete(intent):
                    guard !state.busyLogIDs.contains(intent.logID) else { return .none }
                    state.rowFailure = nil
                    return .send(.deletions(.deleteNow(intent)))
                case let .move(intent):
                    guard !state.busyLogIDs.contains(intent.logID) else { return .none }
                    state.rowFailure = nil
                    return .send(.rowActions(.move(intent)))
                case let .copy(intent):
                    guard !state.busyLogIDs.contains(intent.sourceLogID) else { return .none }
                    state.rowFailure = nil
                    return .send(.rowActions(.copy(intent)))
                }

            case .dismissRowFailure:
                state.rowFailure = nil
                return .none

            case .stopRowWork:
                state.rowWorkStopped = true
                state.rowFailure = nil
                return .concatenate(
                    .send(.deletions(.expire)),
                    .send(.rowActions(.expire)),
                )

            case let .deletions(.delegate(delegate)):
                if case let .sessionExpired(generation) = delegate {
                    return expireSession(&state, generation: generation)
                }
                guard !state.rowWorkStopped, !state.diary.isSessionExpired else { return .none }
                switch delegate {
                case let .committed(id, intent):
                    return .send(.delegate(.deletionCommitted(id: id, intent: intent)))
                case let .failed(intent):
                    state.rowFailure = .delete(intent)
                    return .none
                case .sessionExpired:
                    return .none
                }

            case .deletions:
                return .none

            case let .rowActions(.delegate(delegate)):
                if case let .sessionExpired(generation) = delegate {
                    return expireSession(&state, generation: generation)
                }
                guard !state.rowWorkStopped, !state.diary.isSessionExpired else { return .none }
                switch delegate {
                case let .moved(log, intent):
                    return .send(.delegate(.logMoved(log, toSlot: intent.toSlot)))
                case let .copied(log, _):
                    return .send(.delegate(.logCopied(log)))
                case let .failed(intent):
                    switch intent {
                    case let .move(move):
                        state.rowFailure = .move(move)
                    case let .copy(copy):
                        state.rowFailure = .copy(copy)
                    }
                    return .none
                case .sessionExpired:
                    return .none
                }

            case .rowActions:
                return .none

            case let .diary(childAction):
                let effect = handleDiaryChildAction(childAction, state: &state)
                guard let calendar = state.calendar, calendar.today != state.today else {
                    return effect
                }
                return .merge(effect, .send(.calendar(.presented(.todayChanged(state.today)))))

            case let .latest(childAction):
                switch childAction {
                case let .delegate(delegate):
                    switch delegate {
                    case let .sessionExpired(_, generation):
                        return expireSession(&state, generation: generation)
                    case let .copied(requestID, destinationDate, destinationSlot, sessionGeneration, logs):
                        guard sessionGeneration == state.sessionGeneration, !state.diary.isSessionExpired,
                              state.sessionExpiryForwarded != sessionGeneration,
                              !state.copiedRequestIDs.contains(requestID) else { return .none }
                        state.copiedRequestIDs.insert(requestID)
                        let validLogs = logs.filter { $0.logDate == destinationDate }
                        var effects: [Effect<Action>] = []
                        for log in validLogs {
                            let diaryLog = CalCoStoreMapping.diaryLog(from: log)
                            effects.append(.send(.diary(.applySavedLog(
                                generation: sessionGeneration,
                                log: diaryLog,
                                replacingID: log.id,
                                onDate: destinationDate,
                            ))))
                        }
                        effects.append(.send(.delegate(.copied(
                            requestID: requestID,
                            destinationDate: destinationDate,
                            destinationSlot: destinationSlot,
                            sessionGeneration: sessionGeneration,
                            logs: logs,
                        ))))
                        return .concatenate(effects)
                    }
                default:
                    return .none
                }

            case .delegate:
                return .none

            case let .highlightLog(id, date):
                guard !id.isEmpty,
                      date == state.diary.selectedDate,
                      !state.deletions.busyLogIDs.contains(id),
                      !state.diary.isSessionExpired
                else {
                    return .none
                }
                state.highlightedLogID = id
                state.highlightTargetDate = date
                let revision = uuid()
                state.highlightRevision = revision
                state.highlightTimerArmed = false
                return .cancel(id: CancelID.highlight)

            case let .highlightScrollCompleted(id, revision):
                guard state.highlightedLogID == id,
                      state.highlightRevision == revision,
                      state.highlightTargetDate == state.diary.selectedDate,
                      !state.diary.isSessionExpired,
                      !state.highlightTimerArmed,
                      state.displayedDay?.date == state.highlightTargetDate,
                      state.displayedDay?.logs.contains(where: { $0.id == id }) == true
                else {
                    return .none
                }
                state.highlightTimerArmed = true
                return startHighlightTimer(id: id, revision: revision)

            case let .clearHighlight(id, revision):
                guard state.highlightedLogID == id, state.highlightRevision == revision else {
                    return .none
                }
                clearHighlight(&state)
                return .cancel(id: CancelID.highlight)

            case .proteinCelebrationFinished:
                return .none
            }
        }
        .ifLet(\.$calendar, action: \.calendar) {
            DiaryCalendar()
        }
    }

    private func handleDiaryChildAction(
        _ childAction: DiaryEntries.Action,
        state: inout State,
    ) -> Effect<Action> {
        switch childAction {
        case .selectDate, .previousDay, .nextDay, .todayChanged, .foregroundRefresh:
            var effects: [Effect<Action>] = []
            if state.highlightTargetDate != nil,
               state.highlightTargetDate != state.diary.selectedDate
            {
                clearHighlight(&state)
                effects.append(.cancel(id: CancelID.highlight))
            }
            let diarySelected = state.diary.selectedDate
            let diaryToday = state.diary.today
            if state.latest.destinationDate != diarySelected || state.latest.today != diaryToday {
                effects.append(.send(.latest(.contextChanged(date: diarySelected, today: diaryToday))))
            }
            return effects.isEmpty ? .none : .merge(effects)
        case let .delegate(delegate):
            switch delegate {
            case let .sessionExpired(_, generation):
                return expireSession(&state, generation: generation)
            case let .addFood(slot, date, generation):
                guard generation == state.sessionGeneration, !state.diary.isSessionExpired else { return .none }
                return .send(.delegate(.addFood(slot: slot, date: date, generation: generation)))
            case let .openLogEditor(id, date, generation):
                guard !state.busyLogIDs.contains(id), !state.rowWorkStopped, generation == state.sessionGeneration,
                      !state.diary.isSessionExpired else { return .none }
                return .send(.delegate(.openLogEditor(id: id, date: date, generation: generation)))
            case let .openMeals(date, mealSlot, generation):
                guard generation == state.sessionGeneration, !state.diary.isSessionExpired else { return .none }
                return .send(.delegate(.openMeals(date: date, mealSlot: mealSlot, generation: generation)))
            }
        case let .applySavedLog(generation, log, _, onDate):
            guard generation == state.sessionGeneration,
                  let entry = state.rowActions.inFlight[log.id],
                  entry.awaitingApply,
                  case let .move(intent) = entry.intent,
                  intent.date == onDate
            else {
                return .none
            }
            return .send(.rowActions(.settled(logID: log.id)))
        case let .applyDeletedLog(generation, id, onDate):
            guard generation == state.sessionGeneration else { return .none }
            var effects: [Effect<Action>] = []
            if state.highlightedLogID == id, state.highlightTargetDate == onDate {
                clearHighlight(&state)
                effects.append(.cancel(id: CancelID.highlight))
            }
            for record in state.deletions.records
                where record.phase == .awaitingApply
                && record.intent.logID == id && record.intent.date == onDate
            {
                effects.append(.send(.deletions(.settled(record.id))))
            }
            return .merge(effects)
        default:
            return .none
        }
    }

    private func canStartRowWork(_ state: State) -> Bool {
        guard !state.rowWorkStopped, !state.rowMutationsBlocked, !state.diary.isSessionExpired else { return false }
        if case .loaded(_, .changingDate) = state.diary.phase {
            return false
        }
        return true
    }

    private func expireSession(_ state: inout State, generation: UInt64) -> Effect<Action> {
        guard generation == state.sessionGeneration, state.sessionExpiryForwarded != generation,
              !state.rowWorkStopped else { return .none }
        state.sessionExpiryForwarded = generation
        state.rowFailure = nil
        state.calendar = nil
        clearHighlight(&state)
        return .concatenate(
            .cancel(id: CancelID.highlight),
            .send(.diary(.expireSession)),
            .send(.latest(.expireSession)),
            .send(.deletions(.expire)),
            .send(.rowActions(.expire)),
            .send(.delegate(.sessionExpired(selectedDate: state.selectedDate, generation: generation))),
        )
    }

    private func startHighlightTimer(id: String, revision: UUID) -> Effect<Action> {
        .run { [clock] send in
            do {
                try await clock.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await send(.clearHighlight(id: id, revision: revision))
        }
        .cancellable(id: CancelID.highlight, cancelInFlight: true)
    }

    private func clearHighlight(_ state: inout State) {
        state.highlightedLogID = nil
        state.highlightTargetDate = nil
        state.highlightRevision = nil
        state.highlightTimerArmed = false
    }

    struct ProteinGoalReading: Equatable, Sendable {
        let grams: Double
        let target: Double
    }

    /// A user action crosses the protein goal when the day was below it and is
    /// now at or above it. Both readings must have a real goal and finite
    /// grams; already reaching or staying short is not a crossing.
    static func reachedProteinGoal(
        before: ProteinGoalReading,
        after: ProteinGoalReading,
    ) -> Bool {
        guard before.grams.isFinite, after.grams.isFinite,
              before.target.isFinite, before.target > 0,
              after.target.isFinite, after.target > 0 else { return false }
        return ProgressLevel.level(value: before.grams, target: before.target) != .met
            && ProgressLevel.level(value: after.grams, target: after.target) == .met
    }

    /// The success haptic fires on entry into the celebration only, never on
    /// the 2 s clear or a repeated true value.
    static func celebratesOnEntry(wasCelebrating: Bool, isCelebrating: Bool) -> Bool {
        !wasCelebrating && isCelebrating
    }

    private func proteinCelebration(_ state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case .proteinCelebrationFinished:
            state.isCelebratingProteinGoal = false
            return .none

        case let .diary(.applySavedLog(generation, log, replacingID, onDate)):
            guard canCelebrate(on: onDate, generation: generation, state: state),
                  let day = state.displayedDay(for: onDate) else { return .none }
            let before = day.logs.reduce(0) { $0 + $1.proteinG }
            // Mirrors DiaryEntries.applySavedLog: replace the first matching
            // row, otherwise append.
            let replaced = day.logs.first { $0.id == replacingID || $0.id == log.id }
            let after = before - (replaced?.proteinG ?? 0) + log.proteinG
            return startProteinCelebration(
                &state,
                before: ProteinGoalReading(grams: before, target: day.goal.proteinTargetG),
                after: ProteinGoalReading(grams: after, target: day.goal.proteinTargetG),
            )

        case let .diary(.applyDeletedLog(generation, id, onDate)):
            guard canCelebrate(on: onDate, generation: generation, state: state),
                  let day = state.displayedDay(for: onDate),
                  let deleted = day.logs.first(where: { $0.id == id }) else { return .none }
            let before = day.logs.reduce(0) { $0 + $1.proteinG }
            return startProteinCelebration(
                &state,
                before: ProteinGoalReading(grams: before, target: day.goal.proteinTargetG),
                after: ProteinGoalReading(
                    grams: before - deleted.proteinG,
                    target: day.goal.proteinTargetG,
                ),
            )

        default:
            return .none
        }
    }

    private func canCelebrate(
        on date: LocalDiaryDate,
        generation: UInt64,
        state: State,
    ) -> Bool {
        generation == state.sessionGeneration
            && !state.diary.isSessionExpired
            && !state.didCelebrateProteinGoal
            && date == state.diary.today
            && state.diary.selectedDate == state.diary.today
    }

    private func startProteinCelebration(
        _ state: inout State,
        before: ProteinGoalReading,
        after: ProteinGoalReading,
    ) -> Effect<Action> {
        guard Self.reachedProteinGoal(before: before, after: after) else { return .none }
        state.isCelebratingProteinGoal = true
        state.didCelebrateProteinGoal = true
        return .run { [clock] send in
            do {
                try await clock.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await send(.proteinCelebrationFinished)
        }
        .cancellable(id: CancelID.proteinCelebration, cancelInFlight: true)
    }
}

// MARK: - Diary presentation helpers

/// The header's date line and title (design-spec.md §4).
enum DiaryHeaderPresentation {
    static func eyebrowDate(
        _ date: LocalDiaryDate,
        compact: Bool,
        locale: Locale = .current,
    ) -> String {
        guard let foundationDate = validDate(date) else { return date.formatted }
        return foundationDate.formatted(
            Date.FormatStyle()
                .weekday(compact ? .abbreviated : .wide)
                .month(compact ? .abbreviated : .wide)
                .day()
                .locale(locale),
        )
    }

    static func title(
        _ date: LocalDiaryDate,
        today: LocalDiaryDate,
        locale: Locale = .current,
    ) -> String {
        if date == today {
            return String(localized: "diary.today")
        }
        guard let foundationDate = validDate(date) else { return date.formatted }
        return foundationDate.formatted(
            Date.FormatStyle()
                .weekday(.abbreviated)
                .month(.abbreviated)
                .day()
                .locale(locale),
        )
    }

    /// A date Foundation would silently normalise (month 13, day 40) falls
    /// back to the stored `YYYY-MM-DD` text instead of showing another day.
    private static func validDate(_ date: LocalDiaryDate) -> Date? {
        let calendar = DiaryDateConversion.diaryCalendar
        guard let foundationDate = DiaryDateConversion.date(from: date, calendar: calendar) else {
            return nil
        }
        let components = calendar.dateComponents([.year, .month, .day], from: foundationDate)
        guard components.year == date.year,
              components.month == date.month,
              components.day == date.day else { return nil }
        return foundationDate
    }
}

extension DiaryDaySnapshot {
    func ringoPose(today: LocalDiaryDate) -> RingoPose {
        CalorieStatus.ringoPose(
            calories: (logs.reduce(0) { $0 + $1.calories }, goal.calorieTarget),
            protein: (logs.reduce(0) { $0 + $1.proteinG }, goal.proteinTargetG),
            isToday: date == today,
        )
    }
}

/// The calorie half of the summary card: status copy, bar fill and Ringo's
/// over-target body (design-spec.md §3.3).
struct DiaryCaloriePresentation: Equatable, Sendable {
    enum Fill: Equatable, Sendable {
        case level(ProgressLevel)
        case over(band: Int)
    }

    let eaten: Double
    let target: Double
    let status: CalorieStatus

    init(eaten: Double, target: Double) {
        self.eaten = eaten
        self.target = target
        status = CalorieStatus.calorieStatus(eaten: eaten, target: target)
    }

    var hasTarget: Bool {
        target.isFinite && target > 0
    }

    var statusText: String? {
        guard hasTarget else { return nil }
        switch status {
        case let .under(_, remaining):
            return String(
                format: String(localized: "diary.summary.status.left"),
                DiarySummaryPresentation.number(remaining),
            )
        case .onTarget:
            return String(localized: "diary.summary.status.onTarget")
        case let .over(_, overKcal):
            return String(
                format: String(localized: "diary.summary.status.over"),
                DiarySummaryPresentation.number(overKcal),
            )
        }
    }

    var fill: Fill {
        switch status {
        case let .under(level, _): .level(level)
        case .onTarget: .level(.met)
        case let .over(band, _): .over(band: band)
        }
    }

    var barFraction: Double {
        guard hasTarget, eaten.isFinite else { return 0 }
        return min(max(eaten / target, 0), 1)
    }

    var ringoBody: RingoBody {
        guard case let .over(_, overKcal) = status else { return .normal }
        return .fat(CalorieStatus.ringoFat(overKcal: overKcal))
    }

    /// Ringo's macro arcs use the real fractions; an unset goal shows no arc.
    static func macroFraction(_ value: Double, target: Double) -> Double {
        guard value.isFinite, target.isFinite, target > 0 else { return 0 }
        return min(max(value / target, 0), 1)
    }
}

/// Copy shared by the summary card's visual and accessible presentations.
enum DiarySummaryPresentation {
    static func accessibilityLabel(
        eaten: Double,
        target: Double,
        protein: Double,
        carbs: Double,
        fat: Double,
        goal: DiaryGoalTargets,
    ) -> String {
        let eatenText = number(eaten)
        let calorieText: String
        if target.isFinite, target > 0 {
            let targetText = number(target)
            switch CalorieStatus.calorieStatus(eaten: eaten, target: target) {
            case let .under(_, remaining):
                calorieText = String(
                    format: String(localized: "diary.summary.a11y.under"),
                    eatenText,
                    targetText,
                    number(remaining),
                )
            case .onTarget:
                calorieText = String(
                    format: String(localized: "diary.summary.a11y.onTarget"),
                    eatenText,
                    targetText,
                )
            case let .over(_, overKcal):
                calorieText = String(
                    format: String(localized: "diary.summary.a11y.over"),
                    eatenText,
                    targetText,
                    number(overKcal),
                )
            }
        } else {
            calorieText = String(
                format: String(localized: "diary.summary.a11y.noTarget"),
                eatenText,
            )
        }

        let macroText = [
            macroSentence(
                label: String(localized: "diary.macro.protein"),
                value: protein,
                target: goal.proteinTargetG,
            ),
            macroSentence(
                label: String(localized: "diary.macro.carbs"),
                value: carbs,
                target: goal.carbsTargetG,
            ),
            macroSentence(
                label: String(localized: "diary.macro.fat"),
                value: fat,
                target: goal.fatTargetG,
            ),
        ]
        return ([calorieText] + macroText).joined(separator: " ")
    }

    /// The status line always carries the difference, so the existing AX
    /// consumers can still read the remaining number when on target.
    static func remainingAccessibilityLabel(_ presentation: DiaryCaloriePresentation) -> String {
        guard presentation.hasTarget else { return presentation.statusText ?? "" }
        switch presentation.status {
        case let .under(_, remaining):
            return String(
                format: String(localized: "diary.summary.status.left"),
                number(remaining),
            )
        case .onTarget:
            return "0 " + String(localized: "diary.summary.status.onTarget")
        case let .over(_, overKcal):
            return String(
                format: String(localized: "diary.summary.status.over"),
                number(overKcal),
            )
        }
    }

    private static func macroSentence(label: String, value: Double, target: Double) -> String {
        let valueText = number(value)
        guard target.isFinite, target > 0 else {
            return String(
                format: String(localized: "diary.summary.a11y.macroNoTarget"),
                label,
                valueText,
            )
        }
        return String(
            format: String(localized: "diary.summary.a11y.macro"),
            label,
            valueText,
            number(target),
        )
    }

    /// Whole grouped numbers; a non-finite value reads as 0.
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = value.rounded()
        guard rounded != 0 else { return "0" }
        if abs(rounded) < 9_000_000_000_000_000 {
            return Int64(rounded).formatted(.number)
        }
        return String(format: "%.0f", rounded)
    }
}

/// Meal hero copy and the macro dot beside each logged row.
enum DiaryMealPresentation {
    /// The macro with the largest calorie share (4/4/9), ties going to
    /// protein, then carbs, then fat. Negative and non-finite values count 0.
    static func dominantMacro(protein: Double, carbs: Double, fat: Double) -> DiaryMacroKind? {
        let shares: [(macro: DiaryMacroKind, share: Double)] = [
            (.protein, sanitized(protein) * 4),
            (.carbs, sanitized(carbs) * 4),
            (.fat, sanitized(fat) * 9),
        ]
        guard shares.contains(where: { $0.share > 0 }) else { return nil }
        var best = shares[0]
        for share in shares.dropFirst() where share.share > best.share {
            best = share
        }
        return best.macro
    }

    /// The hero macro line. `compact` is the phone-width short form; the full
    /// form is also what the text announces to assistive technology.
    static func macroLine(
        for logs: [DiaryLog],
        mode: DiaryMacroDisplayMode = .grams,
        goal: DiaryGoalTargets? = nil,
        compact: Bool,
    ) -> String? {
        guard let full = DiarySectionMacros.line(for: logs, mode: mode, goal: goal) else { return nil }
        guard compact, let totals = totals(logs) else { return full }
        switch mode {
        case .grams:
            return String(
                format: String(localized: "diary.section.macros.compact"),
                grams(totals.protein),
                grams(totals.carbs),
                grams(totals.fat),
            )
        case .percent:
            return String(
                format: String(localized: "diary.section.macros.compact.percent"),
                percent(totals.protein, target: goal?.proteinTargetG),
                percent(totals.carbs, target: goal?.carbsTargetG),
                percent(totals.fat, target: goal?.fatTargetG),
            )
        }
    }

    private static func totals(_ logs: [DiaryLog]) -> (protein: Double, carbs: Double, fat: Double)? {
        guard !logs.isEmpty else { return nil }
        let protein = logs.reduce(0) { $0 + $1.proteinG }
        let carbs = logs.reduce(0) { $0 + $1.carbsG }
        let fat = logs.reduce(0) { $0 + $1.fatG }
        guard [protein, carbs, fat].allSatisfy(\.isFinite),
              [protein, carbs, fat].map({ $0.rounded() }).contains(where: { $0 != 0 }) else { return nil }
        return (protein, carbs, fat)
    }

    private static func grams(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(rounded) < 9_000_000_000_000_000 {
            return Int64(rounded).formatted(.number)
        }
        return String(format: "%.0f", rounded)
    }

    private static func percent(_ value: Double, target: Double?) -> String {
        DiaryMacroDisplay.text(
            for: DiaryGoalProgress(current: value, target: target ?? 0),
            mode: .percent,
        )
    }

    private static func sanitized(_ value: Double) -> Double {
        value.isFinite ? max(value, 0) : 0
    }
}

public extension DiaryDay {
    struct Content: View {
        /// Everything the page builders read that differs per day, so the
        /// live page and a neighbour preview render through the same code.
        struct PageContext: Equatable {
            let mode: DiaryDayPageModel.Mode
            let date: LocalDiaryDate
            let today: LocalDiaryDate
            let day: DiaryDaySnapshot?
            let sections: [DiarySection]
            let isPlaceholder: Bool
            let isChangingDate: Bool
            let rowFailure: DiaryRowFailure?
            let refreshError: String?
            let latestError: String?

            /// Moving to a day that fails to load leaves nothing to show; an
            /// empty summary would read as a day with no food.
            var loadFailure: String? {
                day == nil && !isPlaceholder ? refreshError : nil
            }
        }

        enum PreviewDirection {
            case previous
            case next
        }

        /// Tuned to the day-swipe gesture, so not on the shared `Motion` scale.
        private enum PagerMotion {
            static let commit: TimeInterval = 0.24
            static let settleResponse: TimeInterval = 0.28
        }

        /// Transient day-paging state. It lives on `Content`, above the
        /// `switch phase` in `body` (BRIEF C8): a phase change between
        /// `.initialLoading` and `.loaded` gives the List a new identity, and
        /// this state must survive it.
        private struct PagerState {
            var model = DiaryPagerModel()
            var offset: CGFloat = 0
            var previewPrevious: PageContext?
            var previewNext: PageContext?
            var originDate: LocalDiaryDate?
            var commitOrigin: LocalDiaryDate?
            var commitTarget: LocalDiaryDate?
            var scrollProxy: ScrollViewProxy?
            var width: CGFloat = 0
            var isActive = false
            var isCommitting = false
            var isVerticalScrollDisabled = false
            var generation = 0
            /// Reduce Motion: fade progress and which preview is fading in.
            var progress: CGFloat = 0
            var incomingDirection: PreviewDirection?
            var commitHapticTrigger = 0
            var todayClampTrigger = 0
        }

        @Bindable private var store: StoreOf<DiaryDay>

        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.layoutDirection) private var layoutDirection

        @SwiftUI.State private var pager = PagerState()
        @SwiftUI.State private var pagerHandle = DiaryPagerGestureHandle()

        private let onOpenSettings: (SettingsDestination) -> Void
        private let onOpenNutrition: (() -> Void)?
        /// The row open beside the day in the two-pane layout, if any.
        private let selectedLogID: String?

        private var valueTransition: Animation? {
            reduceMotion ? nil : .easeInOut(duration: Motion.standard)
        }

        private var usesAccessibilityLayout: Bool {
            dynamicTypeSize.isAccessibilitySize
        }

        /// Short copy for phone-width and accessibility layouts.
        private var usesCompactWidth: Bool {
            horizontalSizeClass == .compact || usesAccessibilityLayout
        }

        private var isCelebratingProteinGoal: Bool {
            store.isCelebratingProteinGoal
        }

        private var briefSurfaceFill: Color {
            FamilyPalette.card
        }

        private func briefNumber(_ value: Double) -> String {
            guard value.isFinite else { return DiaryValueFormat.amount(value) }
            return Int64(value.rounded()).formatted(.number)
        }

        private func spokenDate(_ page: PageContext) -> String {
            if page.date == page.today {
                return String(localized: "diary.today")
            }
            if let date = DiaryDateConversion.date(from: page.date) {
                return date.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
            }
            return page.date.formatted
        }

        public init(
            store: StoreOf<DiaryDay>,
            onOpenSettings: @escaping (SettingsDestination) -> Void = { _ in },
            onOpenNutrition: (() -> Void)? = nil,
            selectedLogID: String? = nil,
        ) {
            self.store = store
            self.onOpenSettings = onOpenSettings
            self.onOpenNutrition = onOpenNutrition
            self.selectedLogID = selectedLogID
        }

        private var diary: DiaryEntries.State {
            store.diary
        }

        private var latest: DiaryLatest.State {
            store.latest
        }

        private var phase: DiaryEntries.Phase {
            diary.phase
        }

        private var visibleDay: DiaryDaySnapshot? {
            store.displayedDay
        }

        private var isChangingDate: Bool {
            if case .loaded(_, .changingDate) = phase {
                true
            } else {
                false
            }
        }

        private var canOpenNutrition: Bool {
            store.canOpenNutrition
        }

        private var refreshErrorMessage: String? {
            if case let .loaded(_, .failure(_, _, message)) = phase {
                message
            } else {
                nil
            }
        }

        private var displayedLatestError: String? {
            latest.copyErrorMessage ?? latest.errorMessage
        }

        private func proteinProgress(_ page: PageContext) -> DiaryGoalProgress {
            DiaryGoalProgress(current: totalProteinG(page), target: page.day?.goal.proteinTargetG ?? 0)
        }

        private func carbsProgress(_ page: PageContext) -> DiaryGoalProgress {
            DiaryGoalProgress(current: totalCarbsG(page), target: page.day?.goal.carbsTargetG ?? 0)
        }

        private func fatProgress(_ page: PageContext) -> DiaryGoalProgress {
            DiaryGoalProgress(current: totalFatG(page), target: page.day?.goal.fatTargetG ?? 0)
        }

        private func totalCalories(_ page: PageContext) -> Double {
            page.day?.logs.reduce(0) { $0 + $1.calories } ?? 0
        }

        private func totalProteinG(_ page: PageContext) -> Double {
            page.day?.logs.reduce(0) { $0 + $1.proteinG } ?? 0
        }

        private func totalCarbsG(_ page: PageContext) -> Double {
            page.day?.logs.reduce(0) { $0 + $1.carbsG } ?? 0
        }

        private func totalFatG(_ page: PageContext) -> Double {
            page.day?.logs.reduce(0) { $0 + $1.fatG } ?? 0
        }

        private var groupedSections: [DiarySection] {
            guard let day = visibleDay else { return [] }
            var sections: [DiarySection] = []
            for slot in MealSlot.allCases {
                let slotLogs = day.logs.filter { $0.mealSlot == slot }
                if day.prefs.isEnabled(slot) || !slotLogs.isEmpty {
                    sections.append(DiarySection(id: slot.rawValue, slot: slot, logs: slotLogs))
                }
            }
            let unslotted = day.logs.filter { $0.mealSlot == nil }
            if !unslotted.isEmpty {
                sections.append(DiarySection(id: "unslotted", slot: nil, logs: unslotted))
            }
            return sections
        }

        private struct HighlightScrollTarget: Hashable {
            let id: String
            let revision: UUID
        }

        private var highlightScrollTarget: HighlightScrollTarget? {
            guard let id = store.highlightedLogID,
                  store.highlightTargetDate == diary.selectedDate,
                  let revision = store.highlightRevision,
                  groupedSections.contains(where: { section in section.logs.contains(where: { $0.id == id }) })
            else {
                return nil
            }
            return HighlightScrollTarget(id: id, revision: revision)
        }

        private func canLogLatest(_ page: PageContext, for slot: MealSlot) -> Bool {
            guard !diary.isSessionExpired,
                  !page.isChangingDate,
                  page.day?.prefs.isEnabled(slot) ?? true,
                  let day = page.day else { return false }
            return !day.logs.contains { $0.mealSlot == slot }
        }

        private var latestReviewBinding: Binding<DiaryLatestReview?> {
            Binding(
                get: { latest.review },
                set: { value in
                    if value == nil, !latest.isSubmitting {
                        store.send(.latest(.cancelLatestReview))
                    }
                },
            )
        }

        public var body: some View {
            Group {
                switch phase {
                case .idle, .initialLoading:
                    dayList(showsPlaceholder: true)
                case let .initialFailed(requestDate, _, message):
                    errorView(message: message, requestDate: requestDate)
                case .sessionExpired:
                    sessionExpiredView
                case .loaded:
                    dayList(showsPlaceholder: store.showsDayPlaceholder)
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !diary.isSessionExpired {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if onOpenNutrition != nil {
                            Button {
                                onOpenNutrition?()
                            } label: {
                                Image(systemName: "chart.bar.doc.horizontal")
                            }
                            .accessibilityLabel(String(localized: "nutrition.title"))
                            .accessibilityIdentifier("diary.nutrition")
                            .disabled(!canOpenNutrition)
                        }
                        Menu {
                            Button {
                                onOpenSettings(.goals)
                            } label: {
                                Label(String(localized: "diary.editGoals"), systemImage: "target")
                            }
                            .accessibilityIdentifier("diary.editGoals")
                            Button {
                                onOpenSettings(.mealSlots)
                            } label: {
                                Label(String(localized: "diary.manageSlots"), systemImage: "list.bullet")
                            }
                            .accessibilityIdentifier("diary.manageSlots")
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel(String(localized: "diary.menu"))
                        .accessibilityIdentifier("diary.menu")
                    }
                }
            }
            .sheet(item: $store.scope(state: \.calendar, action: \.calendar)) { calendarStore in
                DiaryCalendar.Content(store: calendarStore)
            }
            .sheet(item: latestReviewBinding) { review in
                latestReviewSheet(review)
            }
            .task {
                store.send(.diary(.loadIfNeeded))
            }
            .sensoryFeedback(.success, trigger: isCelebratingProteinGoal) { wasCelebrating, isCelebrating in
                // Only the entry into the celebration; the 2 s clear is silent.
                DiaryDay.celebratesOnEntry(
                    wasCelebrating: wasCelebrating,
                    isCelebrating: isCelebrating,
                )
            }
            .onChange(of: isCelebratingProteinGoal) { _, celebrating in
                guard celebrating else { return }
                AccessibilityNotification.Announcement(
                    String(localized: "diary.celebration.proteinGoalReached"),
                ).post()
            }
            // The root already refreshes on foreground and day changes; doing it here would double-fetch.
        }

        private func livePage(showsPlaceholder: Bool) -> PageContext {
            PageContext(
                mode: .live,
                date: diary.selectedDate,
                today: diary.today,
                day: visibleDay,
                sections: showsPlaceholder ? placeholderSections : groupedSections,
                isPlaceholder: showsPlaceholder,
                isChangingDate: isChangingDate,
                rowFailure: store.rowFailure,
                refreshError: refreshErrorMessage,
                latestError: latest.review == nil ? displayedLatestError : nil,
            )
        }

        private func previewPage(for date: LocalDiaryDate) -> PageContext {
            let model = DiaryDayPageModel.build(
                date: date,
                mode: .preview,
                day: store.state.displayedDay(for: date),
                placeholderSlots: diary.placeholderSlots,
                hiddenLogIDs: store.deletions.hiddenLogIDs(on: date),
                savedLogOverrides: diary.savedLogOverrides[date] ?? [:],
                deletedIDs: diary.deletedIDs[date] ?? [],
            )
            return PageContext(
                mode: model.mode,
                date: model.date,
                today: diary.today,
                day: model.day,
                sections: model.sections,
                isPlaceholder: model.day == nil,
                // A preview shows the page right after a date change.
                isChangingDate: true,
                rowFailure: store.rowFailure,
                refreshError: nil,
                latestError: nil,
            )
        }

        private func pageList(_ page: PageContext) -> some View {
            List {
                headerSection(page)
                if page.isPlaceholder {
                    ForEach(page.sections) { section in
                        placeholderMealSection(page, section: section)
                    }
                } else if page.loadFailure == nil {
                    ForEach(page.sections) { section in
                        mealSection(page, section: section)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
            .contentMargins(.top, 0, for: .scrollContent)
        }

        /// Non-interactive neighbour page behind a drag. The container carries
        /// the only identifier; everything inside it is hidden from
        /// accessibility so no `diary.*` element of the preview leaks out.
        private func previewPageView(_ page: PageContext, direction: PreviewDirection) -> some View {
            ZStack {
                FamilyPalette.paper
                pageList(page)
                    .scrollDisabled(true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier(direction == .previous ? "diary.preview.prev" : "diary.preview.next")
        }

        // MARK: - Day paging

        private var isPageablePhase: Bool {
            switch phase {
            case .loaded, .initialLoading: true
            default: false
            }
        }

        private func canStartPaging() -> Bool {
            scenePhase == .active && isPageablePhase && !diary.isSessionExpired && !pager.isCommitting
        }

        private var layoutSign: CGFloat {
            layoutDirection == .rightToLeft ? -1 : 1
        }

        /// Logical pager offset rendered on screen (mirrored in RTL).
        private var pagerDisplayOffset: CGFloat {
            DiaryPagerModel.displayOffset(pager.offset, isRightToLeft: layoutDirection == .rightToLeft)
        }

        private var previousPageOffset: CGFloat {
            pagerDisplayOffset - layoutSign * pager.width
        }

        private var nextPageOffset: CGFloat {
            pagerDisplayOffset + layoutSign * pager.width
        }

        private func incomingDirection(for translationX: CGFloat) -> PreviewDirection? {
            if translationX > 0 {
                return pager.previewPrevious == nil ? nil : .previous
            }
            if translationX < 0 {
                return pager.previewNext == nil ? nil : .next
            }
            return nil
        }

        /// Reduce Motion keeps the outgoing page in place and dims it only
        /// while an incoming preview is actually fading in.
        private var reduceMotionDim: CGFloat {
            pager.incomingDirection == nil ? 1 : 1 - 0.4 * pager.progress
        }

        private func shouldReceivePagerTouch(_ touch: UITouch) -> Bool {
            guard canStartPaging(), store.calendar == nil, latest.review == nil else { return false }
            if UIAccessibility.isVoiceOverRunning {
                return false
            }
            // Rows are full width and an open swipe action shifts the row
            // sideways, so only the touch's vertical position decides.
            return !DiaryLogRowMarkerView.isLogRowTouch(touch)
        }

        private func pagerInput(
            translation: CGPoint,
            velocity: CGPoint,
            width: CGFloat,
        ) -> DiaryPagerModel.Input {
            // Layout direction is applied here, once, on the way into the
            // model; every rendered offset goes through displayOffset.
            DiaryPagerModel.Input(
                deltaX: translation.x * layoutSign,
                deltaY: translation.y,
                velocityX: velocity.x * layoutSign,
                // BRIEF C2: UIKit has no predicted end translation.
                predictedDx: (translation.x + 0.1 * velocity.x) * layoutSign,
                width: width,
                isToday: (pager.originDate ?? diary.selectedDate) >= diary.today,
            )
        }

        private func handlePagerEvent(
            _ event: DiaryPagerGestureEvent,
            width: CGFloat,
            proxy: ScrollViewProxy,
        ) {
            switch event {
            case let .began(translation, velocity):
                guard beginPager(width: width, proxy: proxy) else { return }
                trackPager(translation: translation, velocity: velocity, width: width)
            case let .changed(translation, velocity):
                trackPager(translation: translation, velocity: velocity, width: width)
            case let .ended(translation, velocity):
                endPager(translation: translation, velocity: velocity, width: width)
            case .cancelled, .failed:
                resetPager(cancelRecognizer: false)
            }
        }

        private func beginPager(width: CGFloat, proxy: ScrollViewProxy) -> Bool {
            guard !pager.isActive, canStartPaging(), width > 0 else { return false }
            pager.generation += 1
            pager.model.begin()
            pager.originDate = diary.selectedDate
            pager.scrollProxy = proxy
            pager.width = width
            pager.offset = 0
            pager.progress = 0
            pager.incomingDirection = nil
            pager.previewPrevious = nil
            pager.previewNext = nil
            pager.isActive = true
            return true
        }

        private func trackPager(translation: CGPoint, velocity: CGPoint, width: CGFloat) {
            guard pager.isActive, !pager.isCommitting, let origin = pager.originDate else { return }
            let tracking = pager.model.track(pagerInput(
                translation: translation,
                velocity: velocity,
                width: width,
            ))
            if tracking.todayLimitClamped {
                pager.todayClampTrigger += 1
            }
            switch tracking.axisLock {
            case .undecided, .vertical:
                // A vertically locked gesture never moves the page.
                pager.offset = 0
                pager.progress = 0
                pager.incomingDirection = nil
            case .horizontal:
                if pager.previewPrevious == nil {
                    guard store.diary.selectedDate == origin else {
                        resetPager(cancelRecognizer: true)
                        return
                    }
                    // Snapshots are taken once at the horizontal lock.
                    pager.previewPrevious = previewPage(for: origin.addingDays(-1))
                    pager.previewNext = origin < diary.today
                        ? previewPage(for: origin.addingDays(1))
                        : nil
                    // Freeze vertical scrolling only once the axis is horizontal.
                    pager.isVerticalScrollDisabled = true
                }
                if reduceMotion {
                    // No horizontal translation: the incoming page fades in.
                    pager.offset = 0
                    pager.progress = tracking.pagingProgress
                    pager.incomingDirection = incomingDirection(for: translation.x * layoutSign)
                } else {
                    pager.offset = tracking.offset
                }
            }
        }

        private func endPager(translation: CGPoint, velocity: CGPoint, width: CGFloat) {
            guard pager.isActive, !pager.isCommitting, let origin = pager.originDate else {
                resetPager(cancelRecognizer: false)
                return
            }
            let direction = pager.model.release(pagerInput(
                translation: translation,
                velocity: velocity,
                width: width,
            ))
            var target: LocalDiaryDate?
            var hasPreview = false
            var allowed = false
            if let direction {
                target = direction == .previous ? origin.addingDays(-1) : origin.addingDays(1)
                hasPreview = direction == .previous ? pager.previewPrevious != nil : pager.previewNext != nil
                // Re-read the Today limit at release.
                allowed = direction == .previous || origin < diary.today
            }
            if let direction, let target, hasPreview, allowed, store.diary.selectedDate == origin {
                commitPager(direction: direction, origin: origin, target: target)
            } else {
                settlePager()
            }
        }

        private func commitPager(
            direction: DiaryPagerModel.Direction,
            origin: LocalDiaryDate,
            target: LocalDiaryDate,
        ) {
            pager.isCommitting = true
            pager.commitOrigin = origin
            pager.commitTarget = target
            pager.isVerticalScrollDisabled = true
            pager.commitHapticTrigger += 1
            let destination = direction == .previous ? pager.width : -pager.width
            let generation = pager.generation
            if reduceMotion {
                // Fade the incoming page to fully opaque, then swap.
                withAnimation(.easeOut(duration: Motion.standard)) {
                    pager.progress = 1
                } completion: {
                    guard pager.generation == generation else { return }
                    finishCommitPager()
                }
            } else {
                withAnimation(.easeOut(duration: PagerMotion.commit)) {
                    pager.offset = destination
                } completion: {
                    guard pager.generation == generation else { return }
                    finishCommitPager()
                }
            }
        }

        /// The one non-animated swap: send the date change, reset the offset,
        /// drop the previews and put the incoming page at the top (BRIEF C7).
        private func finishCommitPager() {
            guard pager.isCommitting else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                let target = pager.commitTarget
                let stillOnOrigin = pager.commitOrigin.map { store.diary.selectedDate == $0 } ?? false
                pager.isActive = false
                pager.isCommitting = false
                pager.offset = 0
                pager.progress = 0
                pager.incomingDirection = nil
                pager.previewPrevious = nil
                pager.previewNext = nil
                pager.isVerticalScrollDisabled = false
                pager.originDate = nil
                pager.commitOrigin = nil
                pager.commitTarget = nil
                if stillOnOrigin, let target {
                    store.send(.diary(.selectDate(target)))
                    pager.scrollProxy?.scrollTo("diary.pageTop", anchor: .top)
                }
                pager.scrollProxy = nil
            }
        }

        private func settlePager() {
            pager.isActive = false
            pager.isVerticalScrollDisabled = false
            pager.originDate = nil
            pager.offset = 0
            let generation = pager.generation
            let clearPreviews = {
                guard pager.generation == generation, !pager.isActive else { return }
                pager.previewPrevious = nil
                pager.previewNext = nil
                pager.incomingDirection = nil
                pager.scrollProxy = nil
            }
            if reduceMotion {
                withAnimation(.easeOut(duration: Motion.standard)) {
                    pager.progress = 0
                } completion: {
                    clearPreviews()
                }
            } else {
                withAnimation(.spring(response: PagerMotion.settleResponse, dampingFraction: 0.9)) {
                    pager.offset = 0
                } completion: {
                    // Keep the preview under the spring-back; a new drag bumps the
                    // generation and must not be clobbered by this completion.
                    clearPreviews()
                }
            }
        }

        /// Every interruption ends here: no commit, no stuck offset, no stuck
        /// scroll freeze. `cancelRecognizer` also cancels the UIKit pan.
        private func resetPager(cancelRecognizer: Bool) {
            pager.generation += 1
            pager.isActive = false
            pager.isCommitting = false
            pager.offset = 0
            pager.progress = 0
            pager.incomingDirection = nil
            pager.previewPrevious = nil
            pager.previewNext = nil
            pager.isVerticalScrollDisabled = false
            pager.originDate = nil
            pager.commitOrigin = nil
            pager.commitTarget = nil
            pager.scrollProxy = nil
            pager.model.cancel()
            if cancelRecognizer {
                let handle = pagerHandle
                Task { @MainActor in
                    handle.cancel()
                }
            }
        }

        private func dayList(showsPlaceholder: Bool) -> some View {
            ScrollViewReader { proxy in
                ZStack(alignment: .topLeading) {
                    pageList(livePage(showsPlaceholder: showsPlaceholder))
                        .accessibilityIdentifier(showsPlaceholder ? "diary.loading" : "diary.list")
                        .scrollDisabled(pager.isVerticalScrollDisabled)
                        .offset(x: reduceMotion ? 0 : pagerDisplayOffset)
                        .opacity(reduceMotion ? reduceMotionDim : 1)
                        .refreshable {
                            let pullID = UUID()
                            defer {
                                // Releases the registration if this observer ends for any
                                // reason. Normally `settle` already removed it. The read
                                // itself is never cancelled by observer teardown.
                                DiaryRefreshWaiter.shared.abandon(id: pullID)
                            }
                            DiaryRefreshWaiter.shared.register(id: pullID)
                            // `StoreTask.finish()` propagates SwiftUI's caller cancellation
                            // into the read, so the store task is discarded. A checked
                            // continuation is used because AsyncStream iteration ends on
                            // caller cancellation in this toolchain.
                            store.send(.diary(.pullRefresh(id: pullID)))
                            await DiaryRefreshWaiter.shared.wait(id: pullID)
                        }
                        .task(id: highlightScrollTarget) {
                            guard let target = highlightScrollTarget else { return }
                            await Task.yield()
                            guard !Task.isCancelled,
                                  highlightScrollTarget == target,
                                  store.highlightedLogID == target.id,
                                  store.highlightRevision == target.revision
                            else {
                                return
                            }
                            let didFinishScrolling = {
                                _ = store.send(.highlightScrollCompleted(id: target.id, revision: target.revision))
                            }
                            if let valueTransition {
                                withAnimation(valueTransition, completionCriteria: .logicallyComplete) {
                                    proxy.scrollTo(target.id, anchor: .center)
                                } completion: {
                                    didFinishScrolling()
                                }
                            } else {
                                proxy.scrollTo(target.id, anchor: .center)
                                didFinishScrolling()
                            }
                        }
                    if reduceMotion {
                        if let direction = pager.incomingDirection,
                           let incoming = direction == .previous ? pager.previewPrevious : pager.previewNext
                        {
                            // Stacked at offset 0 and faded in; nothing translates.
                            previewPageView(incoming, direction: direction)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .opacity(pager.progress)
                        }
                    } else {
                        if let previous = pager.previewPrevious {
                            previewPageView(previous, direction: .previous)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .offset(x: previousPageOffset)
                        }
                        if let next = pager.previewNext {
                            previewPageView(next, direction: .next)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .offset(x: nextPageOffset)
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.width
                } action: { width in
                    pager.width = width
                }
                .gesture(DiaryPagerGesture(
                    handle: pagerHandle,
                    shouldReceiveTouch: shouldReceivePagerTouch,
                    onEvent: { event in
                        handlePagerEvent(event, width: pager.width, proxy: proxy)
                    },
                    onSecondTouch: { resetPager(cancelRecognizer: true) },
                ))
                .onChange(of: diary.selectedDate) { _, newDate in
                    guard let origin = pager.originDate, newDate != origin,
                          pager.isActive || pager.isCommitting else { return }
                    resetPager(cancelRecognizer: true)
                }
                .onChange(of: phase) { _, newPhase in
                    guard pager.isActive || pager.isCommitting else { return }
                    switch newPhase {
                    case .loaded, .initialLoading:
                        break
                    default:
                        resetPager(cancelRecognizer: true)
                    }
                }
                .onChange(of: reduceMotion) { _, _ in
                    resetPager(cancelRecognizer: true)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase != .active {
                        resetPager(cancelRecognizer: true)
                    }
                }
                .onChange(of: store.calendar != nil) { _, presented in
                    if presented {
                        resetPager(cancelRecognizer: true)
                    }
                }
                .onChange(of: latest.review) { _, review in
                    if review != nil {
                        resetPager(cancelRecognizer: true)
                    }
                }
                .onDisappear {
                    resetPager(cancelRecognizer: true)
                }
                .sensoryFeedback(.impact(weight: .light), trigger: pager.commitHapticTrigger)
                .sensoryFeedback(.impact(flexibility: .rigid), trigger: pager.todayClampTrigger)
            }
        }

        private var placeholderSections: [DiarySection] {
            diary.placeholderSlots
                .map { DiarySection(id: $0.rawValue, slot: $0, logs: []) }
        }

        private func errorView(message: String, requestDate: LocalDiaryDate) -> some View {
            let mascot = initialFailurePose(requestDate: requestDate)
            return ContentState(kind: .failed(
                message: message,
                retry: UiAction(
                    String(localized: "diary.retry"),
                    identifier: "diary.retry",
                ) { store.send(.diary(.retry)) },
                mascot: mascot,
                title: mascot.ringoErrorTitle,
            ))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding()
            .accessibilityIdentifier("diary.error")
        }

        /// The diary cache retains the typed failure that produced the phase,
        /// so Ringo can show the matching pose instead of a generic error.
        private func initialFailurePose(requestDate: LocalDiaryDate) -> RingoPose {
            guard case let .failure(error)? = diary.cache.cached(requestDate) else {
                return .serverError
            }
            return error.ringoPose ?? .serverError
        }

        private var sessionExpiredView: some View {
            ContentState(kind: .empty(
                title: String(localized: "diary.sessionExpired.title"),
                message: String(localized: "diary.error.sessionExpired"),
                systemImage: "person.crop.circle.badge.exclamationmark",
                action: nil,
                mascot: .signedOut,
            ))
            .accessibilityIdentifier("diary.sessionExpired")
        }

        private func headerSection(_ page: PageContext) -> some View {
            Section {
                headerRow(page) {
                    if page.mode == .live {
                        dateNavigationRow(page).id("diary.pageTop")
                    } else {
                        dateNavigationRow(page)
                    }
                }
                if let message = page.loadFailure {
                    headerRow(page) {
                        errorView(message: message, requestDate: page.date)
                    }
                } else {
                    headerRow(page) { summaryCard(page) }
                }
                if !page.isPlaceholder {
                    if page.loadFailure == nil, let message = page.refreshError {
                        headerRow(page) {
                            Notice(
                                message: message,
                                tone: .warning,
                                messageIdentifier: pageIdentifier(page, "diary.refreshError"),
                            )
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.refreshError"))
                        }
                    }
                    if let message = page.latestError {
                        headerRow(page) {
                            Notice(
                                message: message,
                                tone: .error,
                                messageIdentifier: pageIdentifier(page, "diary.latestError"),
                                dismiss: UiAction(
                                    String(localized: "diary.common.dismiss"),
                                    identifier: pageIdentifier(page, "diary.latestError.dismiss"),
                                ) {
                                    if latest.copyErrorMessage != nil {
                                        store.send(.latest(.dismissCopyError))
                                    } else {
                                        store.send(.latest(.dismissLatestError))
                                    }
                                },
                            )
                        }
                    }
                    if let failure = page.rowFailure {
                        headerRow(page) {
                            Notice(
                                message: failure.message,
                                tone: .error,
                                messageIdentifier: pageIdentifier(page, "diary.rowActionError"),
                                action: UiAction(
                                    String(localized: "diary.rowActionError.retry"),
                                    identifier: pageIdentifier(page, "diary.rowActionError.retry"),
                                ) { store.send(.retryRowFailure) },
                                dismiss: UiAction(
                                    String(localized: "diary.rowActionError.dismiss"),
                                    identifier: pageIdentifier(page, "diary.rowActionError.dismiss"),
                                ) { store.send(.dismissRowFailure) },
                            )
                        }
                    }
                }
            }
        }

        /// Identifiers are live-only: a preview must never expose a `diary.*`
        /// element, so every identifier in the page builders goes through here.
        private func pageIdentifier(_ page: PageContext, _ identifier: String?) -> String? {
            guard let identifier else { return nil }
            return page.mode == .live ? identifier : nil
        }

        private func headerRow(_: PageContext, @ViewBuilder content: () -> some View) -> some View {
            content()
                // The inset-grouped List already insets rows; zero horizontal
                // insets keep the summary as wide as the meal cards.
                .listRowInsets(EdgeInsets(top: Spacing.xs, leading: 0, bottom: Spacing.s, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }

        private func dateNavigationRow(_ page: PageContext) -> some View {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                DiaryEyebrow(
                    text: DiaryHeaderPresentation.eyebrowDate(page.date, compact: usesCompactWidth),
                )
                // Other days already have their date as the title. Keep the
                // line's height so paging between days never shifts the page.
                .opacity(page.date == page.today ? 1 : 0)
                .accessibilityHidden(page.date != page.today)
                if usesAccessibilityLayout {
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        dateButton(page)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 0) {
                            previousButton(page)
                            Spacer(minLength: Spacing.m)
                            nextButton(page)
                        }
                    }
                } else {
                    HStack(alignment: .center, spacing: 0) {
                        dateButton(page)
                        Spacer(minLength: Spacing.s)
                        HStack(spacing: Spacing.s) {
                            previousButton(page)
                            nextButton(page)
                        }
                    }
                }
            }
            // The List clips each row to its rounded corners, which cut into
            // the first letter of the date at the very edge.
            .padding(.leading, Spacing.l)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.dateNavigation"))
        }

        private func dateButton(_ page: PageContext) -> some View {
            Button {
                store.send(.calendarTapped)
            } label: {
                HStack(spacing: Spacing.s) {
                    Text(DiaryHeaderPresentation.title(page.date, today: page.today))
                        .font(.largeTitle.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(usesAccessibilityLayout ? 2 : 1)
                        .minimumScaleFactor(0.7)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                    if page.isChangingDate {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 14, height: 14)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                    }
                }
                .foregroundStyle(.primary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(valueTransition, value: page.date)
            .animation(valueTransition, value: page.isChangingDate)
            .disabled(diary.isSessionExpired)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.calendar"))
            .accessibilityValue(spokenDate(page))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    // `nextDay` is a no-op at Today.
                    store.send(.diary(.nextDay))
                case .decrement:
                    store.send(.diary(.previousDay))
                @unknown default:
                    break
                }
            }
        }

        private func previousButton(_ page: PageContext) -> some View {
            dayNavigationButton(
                page,
                systemImage: "chevron.left",
                label: String(localized: "diary.previousDay"),
                identifier: "diary.previousDay",
                disabled: diary.isSessionExpired,
            ) {
                store.send(.diary(.previousDay))
            }
        }

        private func nextDayDisabled(_ page: PageContext) -> Bool {
            switch page.mode {
            case .live:
                !diary.canGoNext || diary.isSessionExpired
            case .preview:
                // The preview's own date decides whether a later day exists.
                !(page.date < page.today)
            }
        }

        private func nextButton(_ page: PageContext) -> some View {
            let isDisabled = nextDayDisabled(page)
            return dayNavigationButton(
                page,
                systemImage: "chevron.right",
                label: String(localized: "diary.nextDay"),
                identifier: "diary.nextDay",
                disabled: isDisabled,
            ) {
                store.send(.diary(.nextDay))
            }
        }

        private func dayNavigationButton(
            _ page: PageContext,
            systemImage: String,
            label: String,
            identifier: String,
            disabled: Bool,
            action: @escaping () -> Void,
        ) -> some View {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(FamilyPalette.card))
                    .overlay(Circle().strokeBorder(FamilyPalette.divider, lineWidth: 1))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .opacity(disabled ? 0.55 : 1)
            .accessibilityLabel(label)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, identifier))
            .help(label)
        }

        @ViewBuilder
        private func summaryCard(_ page: PageContext) -> some View {
            let presentation = DiaryCaloriePresentation(
                eaten: totalCalories(page),
                target: page.day?.goal.calorieTarget ?? 0,
            )
            return VStack(alignment: .leading, spacing: Spacing.m) {
                HStack(alignment: .center, spacing: Spacing.s) {
                    DiaryEyebrow(text: String(localized: "diary.summary.caloriesEyebrow"))
                        .accessibilityHidden(true)
                    Spacer(minLength: Spacing.s)
                    if page.isPlaceholder {
                        // Same slot as the macro-mode button, no tap target.
                        Color.clear
                            .frame(minHeight: 44)
                            .accessibilityHidden(true)
                    } else {
                        macroModeButton(page)
                    }
                }
                summaryBody(page, presentation: presentation)
            }
            .padding(Spacing.l)
            .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
        }

        @ViewBuilder
        private func summaryBody(
            _ page: PageContext,
            presentation: DiaryCaloriePresentation,
        ) -> some View {
            let content = VStack(alignment: .leading, spacing: Spacing.m) {
                calorieSummary(page, presentation: presentation)
                Divider()
                macroRow(page)
            }

            if page.isPlaceholder {
                content
                    .redacted(reason: .placeholder)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "diary.loading"))
                    .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.skeleton"))
            } else if voiceOverEnabled {
                // VoiceOver reads one card; with it off the numeric children
                // stay addressable for the native UI tests' AX parsing.
                content
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(summaryAccessibilityLabel(page))
                    .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.summary.calories"))
            } else {
                content
                    .accessibilityElement(children: .contain)
            }
        }

        private func calorieSummary(
            _ page: PageContext,
            presentation: DiaryCaloriePresentation,
        ) -> some View {
            VStack(alignment: .leading, spacing: Spacing.m) {
                let layout = usesAccessibilityLayout
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xs))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.s))
                layout {
                    HeroNumeral(briefNumber(presentation.eaten))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .contentTransition(.opacity)
                        .animation(valueTransition, value: presentation.eaten)
                    if !usesAccessibilityLayout {
                        Spacer(minLength: Spacing.s)
                    }
                    remainingView(
                        page,
                        presentation: presentation,
                        identifier: page.isPlaceholder
                            ? nil
                            : pageIdentifier(page, "diary.summary.remaining"),
                    )
                }

                // The bar and goal line keep their height while placeholder so
                // the loaded card never changes size.
                ProgressView(value: presentation.barFraction)
                    .progressViewStyle(MacroBarStyle(
                        color: calorieFillColor(presentation.fill),
                        height: 12,
                    ))
                    .opacity(presentation.hasTarget ? 1 : 0)
                    .accessibilityHidden(!presentation.hasTarget)
                    .accessibilityIdentifier(
                        ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.progress"),
                    )
                if let caption = targetCaption(presentation) {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    // Keep the caption's line in the layout for a target-less day.
                    Text(verbatim: " ")
                        .font(.caption)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(
                ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.calories"),
            )
        }

        private func summaryAccessibilityLabel(_ page: PageContext) -> String {
            DiarySummaryPresentation.accessibilityLabel(
                eaten: totalCalories(page),
                target: page.day?.goal.calorieTarget ?? 0,
                protein: totalProteinG(page),
                carbs: totalCarbsG(page),
                fat: totalFatG(page),
                goal: page.day?.goal ?? DiaryGoalTargets(),
            )
        }

        @ViewBuilder
        private func remainingView(
            _ page: PageContext,
            presentation: DiaryCaloriePresentation,
            identifier: String?,
        ) -> some View {
            if page.isPlaceholder {
                Text("0")
                    .numeral(.subheadline, weight: .semibold)
                    .redacted(reason: .placeholder)
            } else if let statusText = presentation.statusText {
                Text(statusText)
                    .numeral(.subheadline, weight: .semibold)
                    .foregroundStyle(isOver(presentation) ? FamilyPalette.overText : FamilyPalette.accentInk)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .animation(valueTransition, value: presentation.eaten)
                    .accessibilityLabel(DiarySummaryPresentation.remainingAccessibilityLabel(presentation))
                    .accessibilityIdentifier(ifPresent: identifier)
            }
        }

        private func isOver(_ presentation: DiaryCaloriePresentation) -> Bool {
            if case .over = presentation.status {
                true
            } else {
                false
            }
        }

        private func targetCaption(_ presentation: DiaryCaloriePresentation) -> String? {
            guard presentation.hasTarget else { return nil }
            return String(
                format: String(localized: "diary.brief.ofGoal"),
                DiarySummaryPresentation.number(presentation.target),
            )
        }

        private func calorieFillColor(_ fill: DiaryCaloriePresentation.Fill) -> Color {
            switch fill {
            case let .level(level): FamilyPalette.level(level)
            case let .over(band): FamilyPalette.over(band: band)
            }
        }

        @ViewBuilder
        private func macroRow(_ page: PageContext) -> some View {
            let plate = summaryPlate(page)
            let legend = macroLegend(page)
            if usesAccessibilityLayout {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        plate
                        Spacer(minLength: 0)
                    }
                    legend
                }
            } else {
                HStack(alignment: .center, spacing: Spacing.m) {
                    plate
                    legend
                }
            }
        }

        private func summaryPlate(_ page: PageContext) -> some View {
            DiarySummaryPlate(size: usesAccessibilityLayout ? 116 : 136) {
                let ringoSize: CGFloat = usesAccessibilityLayout ? 88 : 120
                if page.isPlaceholder {
                    Circle()
                        .fill(FamilyPalette.track)
                        .frame(width: ringoSize, height: ringoSize)
                } else {
                    RingoView(
                        pose: summaryRingoPose(page),
                        size: ringoSize,
                        ring: summaryRingoRing(page),
                        body: summaryCalories(page).ringoBody,
                    )
                }
            }
        }

        private func summaryRingoPose(_ page: PageContext) -> RingoPose {
            if page.mode == .live, page.date == page.today, isCelebratingProteinGoal {
                return .celebrate
            }
            return page.day?.ringoPose(today: page.today) ?? .idle
        }

        private func summaryRingoRing(_ page: PageContext) -> RingoRing {
            let goal = page.day?.goal ?? DiaryGoalTargets()
            return .macros(
                fat: DiaryCaloriePresentation.macroFraction(totalFatG(page), target: goal.fatTargetG),
                protein: DiaryCaloriePresentation.macroFraction(
                    totalProteinG(page),
                    target: goal.proteinTargetG,
                ),
                carbs: DiaryCaloriePresentation.macroFraction(
                    totalCarbsG(page),
                    target: goal.carbsTargetG,
                ),
            )
        }

        private func summaryCalories(_ page: PageContext) -> DiaryCaloriePresentation {
            DiaryCaloriePresentation(
                eaten: totalCalories(page),
                target: page.day?.goal.calorieTarget ?? 0,
            )
        }

        private func macroLegend(_ page: PageContext) -> some View {
            VStack(alignment: .leading, spacing: Spacing.s) {
                macroLegendRow(
                    page,
                    .protein,
                    progress: proteinProgress(page),
                    identifier: "diary.summary.protein",
                )
                macroLegendRow(
                    page,
                    .carbs,
                    progress: carbsProgress(page),
                    identifier: "diary.summary.carbs",
                )
                macroLegendRow(
                    page,
                    .fat,
                    progress: fatProgress(page),
                    identifier: "diary.summary.fat",
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func macroLegendRow(
            _ page: PageContext,
            _ kind: DiaryMacroKind,
            progress: DiaryGoalProgress,
            identifier: String,
        ) -> some View {
            HStack(alignment: .center, spacing: Spacing.s) {
                Circle()
                    .fill(macroColor(kind))
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text(kind.fullLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(macroCurrentText(progress))
                        .numeral(.subheadline, weight: .bold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .accessibilityHidden(true)
                    Text(macroTargetText(progress))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityHidden(true)
                }
            }
            .redacted(reason: page.isPlaceholder ? .placeholder : [])
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(legendAccessibilityLabel(kind, progress: progress))
            .accessibilityIdentifier(ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, identifier))
        }

        private func legendAccessibilityLabel(
            _ kind: DiaryMacroKind,
            progress: DiaryGoalProgress,
        ) -> String {
            "\(kind.fullLabel), \(macroCurrentText(progress))\(macroTargetText(progress))"
        }

        private var macroModeText: String {
            diary.macroMode == .grams
                ? String(localized: "diary.macroMode.grams")
                : String(localized: "diary.macroMode.percent")
        }

        @ViewBuilder
        private func macroModeButton(_ page: PageContext) -> some View {
            let button = Button {
                store.send(.diary(.toggleMacroMode))
            } label: {
                HStack(spacing: Spacing.xs) {
                    Text(macroModeText)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption2.weight(.semibold))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.summary.macroMode"))
            .accessibilityLabel(
                String(format: String(localized: "diary.macroMode.accessibilityLabel"), macroModeText),
            )
            .accessibilityHint(String(localized: "diary.macroMode.hint"))

            if page.mode == .live {
                button.sensoryFeedback(.selection, trigger: diary.macroMode)
            } else {
                button
            }
        }

        private func macroCurrentText(_ progress: DiaryGoalProgress) -> String {
            switch diary.macroMode {
            case .grams: briefNumber(progress.current)
            case .percent: DiaryMacroDisplay.text(for: progress, mode: .percent)
            }
        }

        private func macroTargetText(_ progress: DiaryGoalProgress) -> String {
            guard diary.macroMode == .grams, progress.hasTarget else { return "" }
            return " / \(briefNumber(progress.target)) g"
        }

        @ViewBuilder
        private func mealSection(_ page: PageContext, section: DiarySection) -> some View {
            if let slot = section.slot {
                Section {
                    mealHeroRow(page, section, slot: slot)
                    if section.logs.isEmpty {
                        emptySlotRow(page, section)
                    } else {
                        ForEach(section.logs) { log in
                            logRow(page, log)
                        }
                    }
                    addFoodRow(page, slot)
                }
            } else {
                Section {
                    unslottedSectionHeader(section)
                    if section.logs.isEmpty {
                        emptySlotRow(page, section)
                    } else {
                        ForEach(section.logs) { log in
                            logRow(page, log)
                        }
                    }
                }
            }
        }

        @ViewBuilder
        private func placeholderMealSection(_ page: PageContext, section: DiarySection) -> some View {
            if let slot = section.slot {
                Section {
                    mealHeroRow(page, section, slot: slot, mode: .placeholder)
                        .accessibilityHidden(true)
                        .accessibilityRepresentation { EmptyView() }
                    placeholderLogRow
                    VStack(spacing: 0) {
                        Divider()
                        Text(String(localized: "diary.addFood"))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .redacted(reason: .placeholder)
                    .accessibilityHidden(true)
                    .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
                    .listRowBackground(FamilyPalette.card)
                    .listRowSeparator(.hidden)
                }
            }
        }

        private var placeholderLogRow: some View {
            NutritionSummaryRow(title: "", trailing: "0 kcal", trailingDetail: "0 g")
                .redacted(reason: .placeholder)
                .frame(minHeight: 44)
                .accessibilityHidden(true)
                .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
                .listRowBackground(FamilyPalette.card)
                .listRowSeparator(.hidden)
        }

        private var placeholderMacros: String {
            switch diary.macroMode {
            case .grams:
                String(format: String(localized: "diary.section.macros"), "0", "0", "0")
            case .percent:
                String(format: String(localized: "diary.section.macros.percent"), "0%", "0%", "0%")
            }
        }

        @ViewBuilder
        private func mealHeroRow(
            _ page: PageContext,
            _ section: DiarySection,
            slot: MealSlot,
            mode: MealHeroMode = .live,
        ) -> some View {
            let fullMacros = mode == .placeholder
                ? placeholderMacros
                : DiarySectionMacros.line(for: section.logs, mode: diary.macroMode, goal: page.day?.goal)
            let compactMacros = mode == .placeholder
                ? placeholderMacros
                : DiaryMealPresentation.macroLine(
                    for: section.logs,
                    mode: diary.macroMode,
                    goal: page.day?.goal,
                    compact: usesCompactWidth,
                )
            let hero = DiaryMealHeroText(
                mode: mode,
                slot: slot,
                title: DiaryLabels.mealSlotName(slot),
                calories: sectionCalories(section),
                macros: compactMacros,
                spokenMacros: fullMacros,
            )
            .accessibilityElement(children: mode == .placeholder ? .ignore : .contain)
            .accessibilityIdentifier(
                ifPresent: mode == .live && page.mode == .live ? "diary.section.\(slot.rawValue)" : nil,
            )
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)

            if usesAccessibilityLayout {
                VStack(spacing: 0) {
                    DiaryMealArt(slot: slot)
                        .frame(height: 88)
                        .clipped()
                    hero
                }
                .listRowBackground(FamilyPalette.card)
            } else {
                hero
                    .environment(\.colorScheme, slot.hasNightArt ? .dark : colorScheme)
                    .listRowBackground(
                        DiaryMealArtBackground(slot: slot)
                            .environment(\.colorScheme, slot.hasNightArt ? .dark : colorScheme),
                    )
            }
        }

        private func unslottedSectionHeader(_ section: DiarySection) -> some View {
            // The header is the first row of its section, so the inset-grouped
            // List masks its top corners with the same radius as meal hero rows.
            HStack(spacing: 0) {
                Text(String(localized: "diary.unslotted"))
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text(caloriesText(sectionCalories(section)))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }
            .padding(Spacing.l)
            .listRowInsets(EdgeInsets())
            .listRowBackground(briefSurfaceFill)
            .listRowSeparator(.hidden)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }

        @ViewBuilder
        private func logRow(_ page: PageContext, _ log: DiaryLog) -> some View {
            let isHighlighted = store.highlightedLogID == log.id
                && store.highlightTargetDate == page.date
            if page.mode == .live {
                logRowButton(page, log, isHighlighted: isHighlighted)
                    .id(log.id)
                    .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
                    .listRowBackground(FamilyPalette.card)
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if canActOnRow(page, log) {
                            Button(role: .destructive) {
                                store.send(.deleteRow(id: log.id))
                            } label: {
                                Label(String(localized: "diary.row.delete"), systemImage: "trash")
                            }
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("diary.log.delete.\(log.id)")
                        }
                    }
            } else {
                logRowButton(page, log, isHighlighted: isHighlighted)
                    .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
                    .listRowBackground(FamilyPalette.card)
                    .listRowSeparator(.hidden)
            }
        }

        private func logRowButton(
            _ page: PageContext,
            _ log: DiaryLog,
            isHighlighted: Bool,
        ) -> some View {
            let isBusy = store.busyLogIDs.contains(log.id)
            // Only the live page can be beside the open editor; previews
            // must not show a selection for a day they are not showing.
            let isSelected = page.mode == .live && selectedLogID == log.id
            let label = logRowLabel(log, isBusy: isBusy)
                .background {
                    if page.mode == .live {
                        // Fills the label; the pager rejects row touches by
                        // querying these markers live at touch time.
                        DiaryLogRowMarker()
                    }
                }
                .contentShape(Rectangle())
                .background {
                    RoundedRectangle(cornerRadius: CornerRadius.small)
                        .fill(Color.accentColor)
                        .opacity(isHighlighted ? 0.2 : 0)
                        .padding(.horizontal, -Spacing.s)
                }
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: CornerRadius.small)
                            .fill(Color.accentColor.opacity(0.12))
                            .padding(.horizontal, -Spacing.s)
                    }
                }
                .overlay {
                    if isHighlighted, differentiateWithoutColor {
                        RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                            .stroke(Color.accentColor, lineWidth: 1)
                            .padding(.horizontal, -Spacing.s)
                    }
                }
                .animation(valueTransition, value: isHighlighted)
                .opacity(canActOnRow(page, log) ? 1 : 0.55)
            return Group {
                if page.mode == .live {
                    ExpandingMenuRow {
                        store.send(.diary(.openLogEditor(log.id)))
                    } label: {
                        label
                    } menu: {
                        logRowMenu(page, log)
                    }
                } else {
                    Button {
                        store.send(.diary(.openLogEditor(log.id)))
                    } label: {
                        label
                    }
                    // Adds no dimming of its own, so a preview matches the
                    // live page that replaces it.
                    .buttonStyle(PressReportingButtonStyle(isPressed: .constant(false)))
                }
            }
            .disabled(!canActOnRow(page, log))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                [log.title, log.quantity?.described, caloriesText(log.calories)]
                    .compactMap(\.self)
                    .joined(separator: ", "),
            )
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.log.\(log.id)"))
            .accessibilityValue(
                isHighlighted ? String(localized: "diary.log.justLogged") : "",
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityActions {
                if page.mode == .live, canActOnRow(page, log) {
                    logRowTransferActions(page, log)
                }
            }
        }

        /// A logged row: an 8 pt dominant-macro dot, the food name and its
        /// quantity, and the kcal as a semibold numeral.
        private func logRowLabel(_ log: DiaryLog, isBusy: Bool) -> some View {
            let dominant = DiaryMealPresentation.dominantMacro(
                protein: log.proteinG,
                carbs: log.carbsG,
                fat: log.fatG,
            )
            return HStack(alignment: .center, spacing: Spacing.s) {
                Circle()
                    .fill(dominant.map(macroColor) ?? Color.clear)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(log.title)
                        .fixedSize(horizontal: false, vertical: true)
                    if let quantity = log.quantity?.described {
                        Text(quantity)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: Spacing.s)
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(caloriesText(log.calories))
                        .numeral(.subheadline, weight: .semibold)
                }
            }
            .frame(minHeight: 44)
        }

        @ViewBuilder
        private func logRowMenu(_ page: PageContext, _ log: DiaryLog) -> some View {
            if canActOnRow(page, log) {
                Button {
                    store.send(.diary(.openLogEditor(log.id)))
                } label: {
                    Label(String(localized: "diary.row.edit"), systemImage: "pencil")
                }
                .accessibilityIdentifier("diary.edit.\(log.id)")

                logRowTransferActions(page, log)

                Button(role: .destructive) {
                    store.send(.deleteRow(id: log.id))
                } label: {
                    Label(String(localized: "diary.row.delete"), systemImage: "trash")
                }
                .accessibilityIdentifier("diary.delete.\(log.id)")
            }
        }

        @ViewBuilder
        private func logRowTransferActions(_ page: PageContext, _ log: DiaryLog) -> some View {
            let moveTargets = DiaryRowActionRules.moveTargets(
                for: log,
                prefs: page.day?.prefs ?? DiaryPrefs(),
            )
            if !moveTargets.isEmpty {
                Section(String(localized: "diary.row.moveTo")) {
                    ForEach(moveTargets, id: \.rawValue) { slot in
                        Button {
                            store.send(.moveRow(id: log.id, toSlot: slot))
                        } label: {
                            Text(DiaryLabels.mealSlotName(slot))
                        }
                        .accessibilityLabel(String(
                            format: String(localized: "diary.row.moveTo.slot"),
                            DiaryLabels.mealSlotName(slot),
                        ))
                        .accessibilityIdentifier("diary.move.\(log.id).\(slot.rawValue)")
                    }
                }
            }

            if DiaryRowActionRules.canCopy(
                log,
                selectedDate: page.date,
                today: page.today,
            ) {
                Section(String(localized: "diary.row.copyTo")) {
                    Button(
                        String(localized: "diary.today"),
                        systemImage: "doc.on.doc",
                    ) {
                        store.send(.copyRow(id: log.id))
                    }
                    .accessibilityLabel(String(localized: "diary.row.copyToToday"))
                    .accessibilityIdentifier("diary.copy.\(log.id)")
                }
            }
        }

        private func canActOnRow(_ page: PageContext, _ log: DiaryLog) -> Bool {
            !diary.isSessionExpired && !page.isChangingDate && !store.rowWorkStopped
                && !store.rowMutationsBlocked && !store.busyLogIDs.contains(log.id)
        }

        private func emptySlotRow(_ page: PageContext, _ section: DiarySection) -> some View {
            Group {
                if let slot = section.slot, canLogLatest(page, for: slot) {
                    Button {
                        store.send(.latest(.prepareLatest(slot)))
                    } label: {
                        if latest.loadingSlot == slot {
                            HStack(spacing: Spacing.s) {
                                ProgressView()
                                Text(String(localized: "diary.latest.loading"))
                            }
                        } else {
                            Label(
                                String(localized: "diary.latest.button"),
                                systemImage: "clock.arrow.circlepath",
                            )
                        }
                    }
                    .disabled(
                        latest.loadingSlot != nil
                            || page.isChangingDate
                            || diary.isSessionExpired,
                    )
                    .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.latest.\(slot.rawValue)"))
                } else {
                    Text(String(localized: "diary.slot.empty"))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Spacing.xs)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
            .listRowBackground(FamilyPalette.card)
            .listRowSeparator(.hidden)
        }

        private func addFoodRow(_ page: PageContext, _ slot: MealSlot) -> some View {
            VStack(spacing: 0) {
                Divider()
                Button {
                    store.send(.diary(.addFood(slot)))
                } label: {
                    Label(String(localized: "diary.addFood"), systemImage: "plus")
                        .foregroundStyle(FamilyPalette.accentInk)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .disabled(diary.isSessionExpired || page.isChangingDate)
                .accessibilityLabel(DiaryLabels.addFood(for: slot))
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.addFood.\(slot.rawValue)"))
            }
            .listRowInsets(EdgeInsets(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m))
            .listRowBackground(FamilyPalette.card)
            .listRowSeparator(.hidden)
        }

        private func sectionCalories(_ section: DiarySection) -> Double {
            section.logs.reduce(0) { $0 + $1.calories }
        }

        private func caloriesText(_ value: Double) -> String {
            "\(DiaryValueFormat.amount(value)) kcal"
        }

        private func latestReviewSheet(_ review: DiaryLatestReview) -> some View {
            NavigationStack {
                List {
                    Section(String(localized: "diary.latest.sourceSection")) {
                        LabeledContent(
                            String(localized: "diary.latest.destination"),
                            value: "\(review.destinationDate.relativeDisplayTitle(today: diary.today)), "
                                + DiaryLabels.mealSlotName(review.destinationSlot),
                        )
                        .accessibilityIdentifier("diary.latest.review")
                        LabeledContent(
                            String(localized: "diary.latest.source"),
                            value: review.sourceDate.relativeDisplayTitle(today: diary.today),
                        )
                    }
                    Section(String(localized: "diary.latest.items")) {
                        ForEach(review.items) { item in
                            VStack(alignment: .leading, spacing: Spacing.xxs) {
                                Text(item.title)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let quantity = item.quantity {
                                    Text(quantity.described)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("diary.latest.item.\(item.id)")
                        }
                    }
                    if let message = displayedLatestError {
                        Section {
                            Notice(message: message, tone: .error, messageIdentifier: "diary.latest.error")
                        }
                    }
                }
                .navigationTitle(String(localized: "diary.latest.title"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.latest.cancel")) {
                            store.send(.latest(.cancelLatestReview))
                        }
                        .disabled(latest.isSubmitting)
                        .accessibilityIdentifier("diary.latest.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            store.send(.latest(.submitLatest))
                        } label: {
                            if latest.isSubmitting {
                                ProgressView()
                            } else {
                                Text(String(localized: "diary.latest.confirm"))
                            }
                        }
                        .disabled(latest.isSubmitting)
                        .accessibilityIdentifier("diary.latest.submit")
                    }
                }
                .interactiveDismissDisabled(latest.isSubmitting)
            }
        }
    }
}

// MARK: - Diary views

/// The small uppercase label above a title (design-spec.md §4).
private struct DiaryEyebrow: View {
    let text: String

    var body: some View {
        Text(text)
            .tracking(0.5)
            .textCase(.uppercase)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// Ringo's stage on the summary card: `plate`, radius 28 at 120+ and 20 below.
private struct DiarySummaryPlate<Content: View>: View {
    let size: CGFloat
    private let content: Content

    init(size: CGFloat, @ViewBuilder content: () -> Content) {
        self.size = size
        self.content = content()
    }

    private var radius: CGFloat {
        size >= 120 ? CornerRadius.plateLarge : CornerRadius.plateSmall
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(FamilyPalette.plate)
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.black.opacity(0.08), lineWidth: 0.5)
            content
        }
        .frame(width: size, height: size)
    }
}

private extension MealSlot {
    var hasNightArt: Bool {
        self == .dinner || self == .lateNightSnack
    }
}

/// The meal slot artwork drawn behind a meal hero row.
private struct DiaryMealArt: View {
    let slot: MealSlot

    private var assetName: String {
        switch slot {
        case .breakfast: "breakfast"
        case .lunch: "lunch"
        case .dinner: "dinner"
        case .snack: "snacks"
        case .lateNightSnack: "late-night-snack"
        }
    }

    private var imageAspect: CGFloat {
        switch slot {
        case .breakfast: 3432.0 / 364.0
        case .lunch: 3432.0 / 382.0
        case .dinner: 3432.0 / 380.0
        case .snack: 3434.0 / 374.0
        case .lateNightSnack: 3432.0 / 382.0
        }
    }

    private var focusX: CGFloat {
        switch slot {
        case .breakfast: 0.13
        case .lunch: 0.50
        case .dinner: 0.47
        case .snack: 0.82
        case .lateNightSnack: 0.73
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let containerWidth = geometry.size.width
            let containerHeight = geometry.size.height
            let overscan: CGFloat = 8
            let renderedHeight = max(containerHeight, containerWidth / imageAspect) + overscan
            let renderedWidth = renderedHeight * imageAspect
            let focusedLeading = containerWidth / 2 - focusX * renderedWidth
            let leadingOffset = min(0, max(focusedLeading, containerWidth - renderedWidth))
            let verticalOffset = (containerHeight - renderedHeight) / 2

            Image(decorative: assetName)
                .resizable()
                .scaledToFill()
                .frame(width: renderedWidth, height: renderedHeight)
                .offset(x: leadingOffset, y: verticalOffset)
                .frame(width: containerWidth, height: containerHeight, alignment: .topLeading)
                .clipped()
                .accessibilityHidden(true)
        }
        .accessibilityHidden(true)
    }
}

/// The meal art under the hero copy, fading into the card instead of the old
/// black scrim (design-spec.md §1).
private struct DiaryMealArtBackground: View {
    let slot: MealSlot

    var body: some View {
        DiaryMealArt(slot: slot)
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: FamilyPalette.card.opacity(0), location: 0),
                        .init(color: FamilyPalette.card.opacity(0.85), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom,
                )
                .allowsHitTesting(false)
            }
    }
}

private struct DiaryMealHeroText: View {
    let mode: MealHeroMode
    let slot: MealSlot
    let title: String
    let calories: Double
    let macros: String?
    let spokenMacros: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var caloriesText: String {
        "\(DiaryValueFormat.amount(calories)) kcal"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            AdaptiveLabeledRow(
                usesAccessibilityLayout,
                horizontal: {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        titleText
                        Spacer(minLength: Spacing.s)
                        caloriesLabel
                    }
                },
                vertical: {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        titleText
                        caloriesLabel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                },
            )
            if let macros {
                Text(macros)
                    .numeral(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityLabel(spokenMacros ?? macros)
                    .accessibilityIdentifier(
                        ifPresent: mode == .live ? "diary.section.macros.\(slot.rawValue)" : nil,
                    )
                    .accessibilityHidden(mode == .placeholder)
            }
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .bottomLeading)
        .redacted(reason: mode == .placeholder ? .placeholder : [])
    }

    private var titleText: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHidden(mode == .placeholder)
    }

    private var caloriesLabel: some View {
        Text(caloriesText)
            .numeral(.subheadline, weight: .semibold)
            .foregroundStyle(.primary)
            .accessibilityHidden(mode == .placeholder)
    }
}

#Preview {
    let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    let day = DiaryDaySnapshot(
        date: date,
        logs: [DiaryLog(
            id: "log-1",
            mealSlot: .breakfast,
            title: "Oats",
            calories: 250,
            proteinG: 8,
            carbsG: 40,
            fatG: 5,
        )],
        goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 200, fatTargetG: 70),
        prefs: DiaryPrefs(),
    )
    let diaryState = DiaryEntries.State(today: date, phase: .loaded(day: day, activity: .settled), sessionGeneration: 1)
    let latestState = DiaryLatest.State(today: date, phase: .idle(destinationDate: date), sessionGeneration: 1)
    let screenState = DiaryDay.State(diary: diaryState, latest: latestState)
    let store = Store(initialState: screenState) {
        DiaryDay()
    }
    return DiaryDay.Content(store: store)
}

/// A row that grows slightly while pressed, taps to `action` and opens `menu`
/// on a long press. `.contextMenu` would shrink the row as soon as a touch rests
/// on it, and a `Menu` hides its own label while open, so an invisible `Menu`
/// lies over the visible row.
private struct ExpandingMenuRow<Label: View, MenuItems: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @ViewBuilder let menu: MenuItems

    @SwiftUI.State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    private var showsPress: Bool {
        isPressed && isEnabled
    }

    var body: some View {
        label
            .background {
                if showsPress, reduceMotion {
                    RoundedRectangle(cornerRadius: CornerRadius.small)
                        .fill(Color.accentColor.opacity(0.12))
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .scaleEffect(showsPress && !reduceMotion ? 1.02 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: Motion.standard), value: showsPress)
            .accessibilityHidden(true)
            .overlay {
                Menu {
                    menu
                } label: {
                    Color.clear.contentShape(Rectangle())
                } primaryAction: {
                    action()
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .menuOrder(.fixed)
                .buttonStyle(PressReportingButtonStyle(isPressed: $isPressed))
            }
    }
}

private struct PressReportingButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in isPressed = pressed }
    }
}
