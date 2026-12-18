import ComposableArchitecture
import Foundation
import SwiftUI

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
    }

    public var body: some ReducerOf<Self> {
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
                        guard sessionGeneration == state.sessionGeneration else { return .none }
                        guard !state.diary.isSessionExpired else { return .none }
                        guard state.sessionExpiryForwarded != sessionGeneration else { return .none }
                        guard !state.copiedRequestIDs.contains(requestID) else { return .none }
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
                guard generation == state.sessionGeneration else { return .none }
                guard !state.diary.isSessionExpired else { return .none }
                return .send(.delegate(.addFood(slot: slot, date: date, generation: generation)))
            case let .openLogEditor(id, date, generation):
                guard !state.busyLogIDs.contains(id), !state.rowWorkStopped else { return .none }
                guard generation == state.sessionGeneration else { return .none }
                guard !state.diary.isSessionExpired else { return .none }
                return .send(.delegate(.openLogEditor(id: id, date: date, generation: generation)))
            case let .openMeals(date, mealSlot, generation):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.diary.isSessionExpired else { return .none }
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
}

import UIKit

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
        }

        enum PreviewDirection {
            case previous
            case next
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

        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.layoutDirection) private var layoutDirection

        @SwiftUI.State private var pager = PagerState()
        @SwiftUI.State private var pagerHandle = DiaryPagerGestureHandle()

        private let onOpenSettings: (SettingsDestination) -> Void
        private let onOpenNutrition: (() -> Void)?
        /// The row open beside the day in the two-pane layout, if any.
        private let selectedLogID: String?

        private var valueTransition: Animation? {
            reduceMotion ? nil : .easeInOut(duration: 0.18)
        }

        @ScaledMetric(relativeTo: .largeTitle) private var loggedFontSize: CGFloat = 52
        @ScaledMetric(relativeTo: .title) private var remainingFontSize: CGFloat = 32
        @ScaledMetric(relativeTo: .title3) private var dateFontSize: CGFloat = 21
        @ScaledMetric(relativeTo: .body) private var macroValueFontSize: CGFloat = 18

        private var usesAccessibilityLayout: Bool {
            dynamicTypeSize.isAccessibilitySize
        }

        private var briefSurfaceFill: Color {
            // Grouped variant: the Diary is an inset-grouped List, whose
            // background is the plain secondary colour.
            Color(uiColor: .secondarySystemGroupedBackground)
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

        private func compactDateTitle(_ page: PageContext) -> String {
            if let date = DiaryDateConversion.date(from: page.date) {
                return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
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

        private var showsDayPlaceholder: Bool {
            switch phase {
            case .idle, .initialLoading:
                true
            case .loaded(_, .changingDate):
                // T4b seeds a cached target into this phase; only show the
                // placeholder when the retained day is not the selected day.
                visibleDay?.date != diary.selectedDate
            default:
                false
            }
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

        private func isOverGoal(_ page: PageContext) -> Bool {
            let progress = calorieProgress(page)
            return progress.hasTarget && progress.current > progress.target
        }

        private func calorieProgress(_ page: PageContext) -> DiaryGoalProgress {
            DiaryGoalProgress(current: totalCalories(page), target: page.day?.goal.calorieTarget ?? 0)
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
                  page.day?.prefs.isEnabled(slot) ?? true else { return false }
            guard let day = page.day else { return false }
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
                case let .initialFailed(_, _, message):
                    errorView(message: message)
                case .sessionExpired:
                    sessionExpiredView
                case .loaded:
                    dayList(showsPlaceholder: showsDayPlaceholder)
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
                } else {
                    ForEach(page.sections) { section in
                        mealSection(page, section: section)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .contentMargins(.top, 0, for: .scrollContent)
        }

        /// Non-interactive neighbour page behind a drag. The container carries
        /// the only identifier; everything inside it is hidden from
        /// accessibility so no `diary.*` element of the preview leaks out.
        private func previewPageView(_ page: PageContext, direction: PreviewDirection) -> some View {
            ZStack {
                Color(uiColor: .systemGroupedBackground)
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
                withAnimation(.easeOut(duration: 0.2)) {
                    pager.progress = 1
                } completion: {
                    guard pager.generation == generation else { return }
                    finishCommitPager()
                }
            } else {
                withAnimation(.easeOut(duration: 0.24)) {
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
                withAnimation(.easeOut(duration: 0.2)) {
                    pager.progress = 0
                } completion: {
                    clearPreviews()
                }
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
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

        private func errorView(message: String) -> some View {
            ContentState(kind: .failed(
                message: message,
                retry: UiAction(
                    String(localized: "diary.retry"),
                    identifier: "diary.retry",
                    prominence: .prominent,
                ) { store.send(.diary(.retry)) },
            ))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding()
            .accessibilityIdentifier("diary.error")
        }

        private var sessionExpiredView: some View {
            ContentState(kind: .empty(
                title: String(localized: "diary.sessionExpired.title"),
                message: String(localized: "diary.error.sessionExpired"),
                systemImage: "person.crop.circle.badge.exclamationmark",
                action: nil,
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
                headerRow(page) { summaryCard(page) }
                if !page.isPlaceholder {
                    if let message = page.refreshError {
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
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }

        private func dateNavigationRow(_ page: PageContext) -> some View {
            Group {
                if usesAccessibilityLayout {
                    VStack(spacing: 8) {
                        dateButton(page)
                            .frame(maxWidth: .infinity)
                        HStack {
                            previousButton(page)
                            Spacer(minLength: 12)
                            nextButton(page)
                        }
                    }
                } else {
                    HStack(spacing: 12) {
                        previousButton(page)
                        Spacer(minLength: 8)
                        dateButton(page)
                        Spacer(minLength: 8)
                        nextButton(page)
                    }
                }
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.dateNavigation"))
        }

        private func dateButton(_ page: PageContext) -> some View {
            Button {
                store.send(.calendarTapped)
            } label: {
                HStack(spacing: 4) {
                    Text(page.date == page.today
                        ? String(localized: "diary.today")
                        : compactDateTitle(page))
                        .contentTransition(.opacity)
                        .fixedSize(horizontal: false, vertical: true)
                    if page.isChangingDate {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 14, height: 14)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .frame(width: 14, height: 14)
                    }
                }
                .font(.system(size: dateFontSize, weight: .bold))
                .foregroundStyle(.primary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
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
            Button {
                store.send(.diary(.previousDay))
            } label: {
                Image(systemName: "arrow.left")
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Circle().fill(briefSurfaceFill))
                    .contentShape(Rectangle())
            }
            .disabled(diary.isSessionExpired)
            .opacity(diary.isSessionExpired ? 0.4 : 1)
            .accessibilityLabel(String(localized: "diary.previousDay"))
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.previousDay"))
            .help(String(localized: "diary.previousDay"))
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
            return Button {
                store.send(.diary(.nextDay))
            } label: {
                Image(systemName: "arrow.right")
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Circle().fill(briefSurfaceFill))
                    .contentShape(Rectangle())
            }
            .disabled(isDisabled)
            .opacity(isDisabled ? 0.4 : 1)
            .accessibilityLabel(String(localized: "diary.nextDay"))
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.nextDay"))
            .help(String(localized: "diary.nextDay"))
        }

        @ViewBuilder
        private func summaryCard(_ page: PageContext) -> some View {
            let card = VStack(alignment: .leading, spacing: 10) {
                calorieBrief(page)
                Divider()
                macroBrief(page)
            }
            .padding(14)
            .background(briefSurfaceFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if page.isPlaceholder {
                card
                    .redacted(reason: .placeholder)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "diary.loading"))
                    .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.skeleton"))
            } else {
                card.accessibilityElement(children: .contain)
            }
        }

        private func calorieBrief(_ page: PageContext) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                let progress = calorieProgress(page)
                let layout = usesAccessibilityLayout
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    : AnyLayout(HStackLayout(alignment: .top))
                layout {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(briefNumber(progress.current))
                            .font(.system(size: loggedFontSize, weight: .bold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(.primary)
                            .contentTransition(.opacity)
                            .animation(valueTransition, value: progress.current)
                        Text(String(localized: "diary.brief.kcalLogged"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !usesAccessibilityLayout {
                        Spacer(minLength: 8)
                    }
                    remainingView(
                        page,
                        identifier: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.remaining"),
                    )
                }

                // The progress track and goal line stay in the tree while
                // placeholder/loading so the loaded card never changes height.
                ProgressView(value: progress.fraction ?? 0)
                    .progressViewStyle(MacroBarStyle(
                        color: isOverGoal(page) ? Color.red : Color.accentColor,
                        height: 10,
                    ))
                    .opacity(progress.fraction == nil ? 0 : 1)
                    .accessibilityHidden(progress.fraction == nil)
                    .accessibilityIdentifier(
                        ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.progress"),
                    )
                Text(String(format: String(localized: "diary.brief.ofGoal"), progress.targetText ?? ""))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(progress.targetText == nil ? 0 : 1)
                    .accessibilityHidden(progress.targetText == nil)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(ifPresent: page.isPlaceholder ? nil : pageIdentifier(
                page,
                "diary.summary.calories",
            ))
        }

        private func remainingView(_ page: PageContext, identifier: String?) -> some View {
            let progress = calorieProgress(page)
            return VStack(alignment: usesAccessibilityLayout ? .leading : .trailing, spacing: 2) {
                if progress.hasTarget {
                    Text(remainingNumberText(progress))
                        .font(.system(size: remainingFontSize, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(.primary)
                        .contentTransition(.opacity)
                        .animation(valueTransition, value: progress.current)
                    Text(remainingCaptionText(progress))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44, alignment: usesAccessibilityLayout ? .leading : .trailing)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(ifPresent: identifier)
        }

        private func remainingNumberText(_ progress: DiaryGoalProgress) -> String {
            guard let calorieDifference = difference(progress) else { return "—" }
            return briefNumber(abs(calorieDifference))
        }

        private func remainingCaptionText(_ progress: DiaryGoalProgress) -> String {
            guard let calorieDifference = difference(progress) else {
                return String(localized: "diary.brief.remaining")
            }
            if calorieDifference > 0 {
                return String(localized: "diary.brief.remaining")
            }
            if calorieDifference < 0 {
                return String(localized: "diary.brief.overGoal")
            }
            return String(localized: "diary.brief.onTarget")
        }

        private func difference(_ progress: DiaryGoalProgress) -> Double? {
            guard progress.hasTarget else { return nil }
            let difference = progress.target - progress.current
            return difference.isFinite ? difference : nil
        }

        private func macroBrief(_ page: PageContext) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer(minLength: 0)
                    if page.isPlaceholder {
                        // Same slot as the macro-mode button, no tap target.
                        Color.clear
                            .frame(minHeight: 44)
                            .accessibilityHidden(true)
                    } else {
                        macroModeButton(page)
                    }
                }
                if usesAccessibilityLayout {
                    VStack(alignment: .leading, spacing: 12) {
                        macroColumns(page)
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        macroColumns(page)
                    }
                }
            }
        }

        @ViewBuilder
        private func macroColumns(_ page: PageContext) -> some View {
            macroColumn(
                page,
                .protein,
                progress: proteinProgress(page),
                identifier: page.isPlaceholder ? nil : "diary.summary.protein",
            )
            macroColumn(
                page,
                .carbs,
                progress: carbsProgress(page),
                identifier: page.isPlaceholder ? nil : "diary.summary.carbs",
            )
            macroColumn(
                page,
                .fat,
                progress: fatProgress(page),
                identifier: page.isPlaceholder ? nil : "diary.summary.fat",
            )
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
                HStack(spacing: 4) {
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

        private func macroColumn(
            _ page: PageContext,
            _ kind: DiaryMacroKind,
            progress: DiaryGoalProgress,
            identifier: String?,
        ) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                Text(kind.fullLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(macroCurrentText(progress))
                        .font(.system(size: macroValueFontSize, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(macroTargetText(progress))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                ProgressView(value: progress.fraction ?? 0)
                    .progressViewStyle(MacroBarStyle(color: macroColor(kind), height: 7))
                    .opacity(progress.fraction == nil ? 0 : 1)
                    .accessibilityHidden(progress.fraction == nil)
                    .accessibilityLabel(
                        kind.voiceOverLabel(progress: progress, mode: diary.macroMode),
                    )
            }
            .frame(maxWidth: usesAccessibilityLayout ? nil : .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                kind.voiceOverLabel(progress: progress, mode: diary.macroMode),
            )
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, identifier))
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
                    .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                    .listRowSeparator(.hidden)
                }
            }
        }

        private var placeholderLogRow: some View {
            NutritionSummaryRow(title: "", trailing: "0 kcal", trailingDetail: "0 g")
                .redacted(reason: .placeholder)
                .frame(minHeight: 44)
                .accessibilityHidden(true)
                .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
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
            let hero = MealHeroRow(
                mode: mode,
                surfaceFill: briefSurfaceFill,
                slot: slot,
                title: DiaryLabels.mealSlotName(slot),
                calories: sectionCalories(section),
                macros: mode == .placeholder ? placeholderMacros : sectionMacros(page, section),
            )
            .accessibilityElement(children: mode == .placeholder ? .ignore : .contain)
            .accessibilityIdentifier(
                ifPresent: mode == .live && page.mode == .live ? "diary.section.\(slot.rawValue)" : nil,
            )
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)

            if usesAccessibilityLayout {
                hero
            } else {
                hero.listRowBackground(MealArtBackground(slot: slot))
            }
        }

        private func unslottedSectionHeader(_ section: DiarySection) -> some View {
            // The header is the first row of its section, so the inset-grouped
            // List masks its top corners with the same radius as meal hero rows.
            HStack {
                Text(String(localized: "diary.unslotted"))
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text(caloriesText(sectionCalories(section)))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }
            .padding(16)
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
                    .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        if canActOnRow(page, log) {
                            Button(role: .destructive) {
                                store.send(.deleteRow(id: log.id))
                            } label: {
                                Label(String(localized: "diary.row.delete"), systemImage: "trash")
                            }
                            .accessibilityIdentifier("diary.log.delete.\(log.id)")
                        }
                    }
                    .contentShape(.contextMenuPreview, Rectangle())
                    .contextMenu {
                        logRowContextMenu(page, log)
                    }
            } else {
                logRowButton(page, log, isHighlighted: isHighlighted)
                    .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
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
            return Button {
                store.send(.diary(.openLogEditor(log.id)))
            } label: {
                NutritionSummaryRow(
                    title: log.title,
                    trailing: isBusy ? nil : caloriesText(log.calories),
                    trailingDetail: log.quantity?.described,
                    trailingProgress: isBusy,
                    emphasizeTrailing: true,
                )
                .frame(minHeight: 44)
                .background {
                    if page.mode == .live {
                        // Fills the label; the pager rejects row touches by
                        // querying these markers live at touch time.
                        DiaryLogRowMarker()
                    }
                }
                .contentShape(Rectangle())
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor)
                        .opacity(isHighlighted ? 0.2 : 0)
                        .padding(.horizontal, -6)
                }
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.accentColor.opacity(0.12))
                            .padding(.horizontal, -6)
                    }
                }
                .overlay {
                    if isHighlighted, differentiateWithoutColor {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.accentColor, lineWidth: 1)
                    }
                }
                .animation(valueTransition, value: isHighlighted)
            }
            .buttonStyle(.plain)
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
        }

        @ViewBuilder
        private func logRowContextMenu(_ page: PageContext, _ log: DiaryLog) -> some View {
            if canActOnRow(page, log) {
                Button {
                    store.send(.diary(.openLogEditor(log.id)))
                } label: {
                    Label(String(localized: "diary.row.edit"), systemImage: "pencil")
                }
                .accessibilityIdentifier("diary.edit.\(log.id)")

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

                Button(role: .destructive) {
                    store.send(.deleteRow(id: log.id))
                } label: {
                    Label(String(localized: "diary.row.delete"), systemImage: "trash")
                }
                .accessibilityIdentifier("diary.delete.\(log.id)")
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
                            HStack(spacing: 8) {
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
                        .padding(.vertical, 4)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            .listRowSeparator(.hidden)
        }

        private func addFoodRow(_ page: PageContext, _ slot: MealSlot) -> some View {
            VStack(spacing: 0) {
                Divider()
                Button(String(localized: "diary.addFood")) {
                    store.send(.diary(.addFood(slot)))
                }
                .disabled(diary.isSessionExpired || page.isChangingDate)
                .accessibilityLabel(DiaryLabels.addFood(for: slot))
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.addFood.\(slot.rawValue)"))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            .listRowSeparator(.hidden)
        }

        private func sectionCalories(_ section: DiarySection) -> Double {
            section.logs.reduce(0) { $0 + $1.calories }
        }

        private func sectionMacros(_ page: PageContext, _ section: DiarySection) -> String? {
            DiarySectionMacros.line(
                for: section.logs,
                mode: diary.macroMode,
                goal: page.day?.goal,
            )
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
                            value: "\(review.destinationDate.formatted), "
                                + DiaryLabels.mealSlotName(review.destinationSlot),
                        )
                        .accessibilityIdentifier("diary.latest.review")
                        LabeledContent(
                            String(localized: "diary.latest.source"),
                            value: review.sourceDate.formatted,
                        )
                    }
                    Section(String(localized: "diary.latest.items")) {
                        ForEach(review.items) { item in
                            VStack(alignment: .leading, spacing: 2) {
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
