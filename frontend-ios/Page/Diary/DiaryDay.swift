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
        case deletionStarted(id: UUID, foodName: String, logID: String, date: LocalDiaryDate)
        case deletionRestored(id: UUID, intent: DiaryDeleteIntent)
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
        case mutationNoticeReady(generation: UInt64, date: LocalDiaryDate, notice: DiaryMutationNotice)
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
            case let .deleteRow(id):
                guard canStartRowWork(state), !state.busyLogIDs.contains(id),
                      let day = state.displayedDay,
                      let log = day.logs.first(where: { $0.id == id }) else { return .none }
                var effects: [Effect<Action>] = []
                if state.highlightedLogID == id {
                    clearHighlight(&state)
                    effects.append(.cancel(id: CancelID.highlight))
                }
                effects.append(.send(.deletions(.delete(DiaryDeleteIntent(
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
                case let .started(id, foodName, logID, date):
                    return .send(.delegate(.deletionStarted(
                        id: id, foodName: foodName, logID: logID, date: date,
                    )))
                case let .restored(id, intent):
                    return .send(.delegate(.deletionRestored(id: id, intent: intent)))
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
                    case let .mutationNoticeReady(generation, date, notice):
                        guard generation == state.sessionGeneration else { return .none }
                        guard date == state.diary.selectedDate else { return .none }
                        return .send(.delegate(.mutationNoticeReady(
                            generation: generation,
                            date: date,
                            notice: notice,
                        )))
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
    }

    private func canStartRowWork(_ state: State) -> Bool {
        guard !state.rowWorkStopped, !state.diary.isSessionExpired else { return false }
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
        private let store: StoreOf<DiaryDay>

        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

        @SwiftUI.State private var isDatePickerPresented = false
        @SwiftUI.State private var headerBottom: CGFloat = 0

        private let onOpenSettings: (SettingsDestination) -> Void
        private let onOpenNutrition: (() -> Void)?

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

        private var compactDateTitle: String {
            if let date = DiaryDateConversion.date(from: store.diary.selectedDate) {
                return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            }
            return store.diary.selectedDate.formatted
        }

        public init(
            store: StoreOf<DiaryDay>,
            onOpenSettings: @escaping (SettingsDestination) -> Void = { _ in },
            onOpenNutrition: (() -> Void)? = nil,
        ) {
            self.store = store
            self.onOpenSettings = onOpenSettings
            self.onOpenNutrition = onOpenNutrition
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

        private var isOverGoal: Bool {
            let progress = calorieProgress
            return progress.hasTarget && progress.current > progress.target
        }

        private var calorieProgress: DiaryGoalProgress {
            DiaryGoalProgress(current: totalCalories, target: visibleDay?.goal.calorieTarget ?? 0)
        }

        private var proteinProgress: DiaryGoalProgress {
            DiaryGoalProgress(current: totalProteinG, target: visibleDay?.goal.proteinTargetG ?? 0)
        }

        private var carbsProgress: DiaryGoalProgress {
            DiaryGoalProgress(current: totalCarbsG, target: visibleDay?.goal.carbsTargetG ?? 0)
        }

        private var fatProgress: DiaryGoalProgress {
            DiaryGoalProgress(current: totalFatG, target: visibleDay?.goal.fatTargetG ?? 0)
        }

        private var totalCalories: Double {
            visibleDay?.logs.reduce(0) { $0 + $1.calories } ?? 0
        }

        private var totalProteinG: Double {
            visibleDay?.logs.reduce(0) { $0 + $1.proteinG } ?? 0
        }

        private var totalCarbsG: Double {
            visibleDay?.logs.reduce(0) { $0 + $1.carbsG } ?? 0
        }

        private var totalFatG: Double {
            visibleDay?.logs.reduce(0) { $0 + $1.fatG } ?? 0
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

        private func canLogLatest(for slot: MealSlot) -> Bool {
            guard !diary.isSessionExpired,
                  !isChangingDate,
                  visibleDay?.prefs.isEnabled(slot) ?? true else { return false }
            guard let day = visibleDay else { return false }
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
            .sheet(isPresented: $isDatePickerPresented) {
                DiaryCalendar(
                    selection: diary.selectedDate,
                    today: diary.today,
                    onSelect: { date in
                        await store.send(.diary(.selectDate(date))).finish()
                    },
                )
            }
            .sheet(item: latestReviewBinding) { review in
                latestReviewSheet(review)
            }
            .task {
                store.send(.diary(.loadIfNeeded))
            }
            // The root already refreshes on foreground and day changes; doing it here would double-fetch.
        }

        private func dayList(showsPlaceholder: Bool) -> some View {
            ScrollViewReader { proxy in
                applyDaySwipe(
                    List {
                        headerSection(isPlaceholder: showsPlaceholder)
                        if showsPlaceholder {
                            ForEach(placeholderSections) { section in
                                placeholderMealSection(section)
                            }
                        } else {
                            ForEach(groupedSections) { section in
                                mealSection(section)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .contentMargins(.top, 0, for: .scrollContent)
                    .accessibilityIdentifier(showsPlaceholder ? "diary.loading" : "diary.list")
                    .coordinateSpace(name: "diaryList")
                    .onPreferenceChange(DiaryHeaderBottomKey.self) { headerBottom = $0 },
                )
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

        private func headerSection(isPlaceholder: Bool) -> some View {
            Section {
                headerRow { dateNavigationRow }
                headerRow { summaryCard(isPlaceholder: isPlaceholder) }
                if !isPlaceholder {
                    if let message = refreshErrorMessage {
                        headerRow {
                            Notice(message: message, tone: .warning, messageIdentifier: "diary.refreshError")
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("diary.refreshError")
                        }
                    }
                    if let notice = diary.mutationNotice {
                        headerRow {
                            Notice(
                                message: notice.message,
                                tone: .success,
                                messageIdentifier: "diary.mutationNotice",
                                dismiss: UiAction(
                                    String(localized: "diary.common.dismiss"),
                                    identifier: "diary.mutationNotice.dismiss",
                                ) { store.send(.diary(.clearMutationNotice)) },
                            )
                            .accessibilityValue(notice.title)
                        }
                    }
                    if let message = displayedLatestError, latest.review == nil {
                        headerRow {
                            Notice(
                                message: message,
                                tone: .error,
                                messageIdentifier: "diary.latestError",
                                dismiss: UiAction(
                                    String(localized: "diary.common.dismiss"),
                                    identifier: "diary.latestError.dismiss",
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
                    if let failure = store.rowFailure {
                        headerRow {
                            Notice(
                                message: failure.message,
                                tone: .error,
                                messageIdentifier: "diary.rowActionError",
                                action: UiAction(
                                    String(localized: "diary.rowActionError.retry"),
                                    identifier: "diary.rowActionError.retry",
                                ) { store.send(.retryRowFailure) },
                                dismiss: UiAction(
                                    String(localized: "diary.rowActionError.dismiss"),
                                    identifier: "diary.rowActionError.dismiss",
                                ) { store.send(.dismissRowFailure) },
                            )
                        }
                    }
                }
            }
        }

        private func headerRow(@ViewBuilder content: () -> some View) -> some View {
            content()
                // The inset-grouped List already insets rows; zero horizontal
                // insets keep the summary as wide as the meal cards.
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: DiaryHeaderBottomKey.self,
                            value: geometry.frame(in: .named("diaryList")).maxY,
                        )
                    }
                }
        }

        private func applyDaySwipe(_ content: some View) -> some View {
            // `.gesture` blocks vertical List scrolling; `.simultaneousGesture` does not.
            content.simultaneousGesture(daySwipeGesture)
        }

        private var daySwipeGesture: some Gesture {
            DragGesture(minimumDistance: 40).onEnded { gesture in
                guard headerBottom > 0, gesture.startLocation.y >= 0,
                      gesture.startLocation.y <= headerBottom else { return }
                let horizontal = gesture.translation.width
                guard abs(horizontal) > 80,
                      abs(horizontal) > abs(gesture.translation.height) * 1.5
                else { return }
                if horizontal > 0 {
                    store.send(.diary(.previousDay))
                } else {
                    store.send(.diary(.nextDay))
                }
            }
        }

        private var dateNavigationRow: some View {
            Group {
                if usesAccessibilityLayout {
                    VStack(spacing: 8) {
                        dateButton
                            .frame(maxWidth: .infinity)
                        HStack {
                            previousButton
                            Spacer(minLength: 12)
                            nextButton
                        }
                    }
                } else {
                    HStack(spacing: 12) {
                        previousButton
                        Spacer(minLength: 8)
                        dateButton
                        Spacer(minLength: 8)
                        nextButton
                    }
                }
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("diary.dateNavigation")
        }

        private var dateButton: some View {
            Button {
                isDatePickerPresented = true
            } label: {
                HStack(spacing: 4) {
                    Text(diary.selectedDate == diary.today
                        ? String(localized: "diary.today")
                        : compactDateTitle)
                        .contentTransition(.opacity)
                        .fixedSize(horizontal: false, vertical: true)
                    if isChangingDate {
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
            .animation(valueTransition, value: diary.selectedDate)
            .animation(valueTransition, value: isChangingDate)
            .disabled(diary.isSessionExpired)
            .accessibilityIdentifier("diary.calendar")
        }

        private var previousButton: some View {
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
            .accessibilityIdentifier("diary.previousDay")
            .help(String(localized: "diary.previousDay"))
        }

        private var nextDayDisabled: Bool {
            !diary.canGoNext || diary.isSessionExpired
        }

        private var nextButton: some View {
            Button {
                store.send(.diary(.nextDay))
            } label: {
                Image(systemName: "arrow.right")
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Circle().fill(briefSurfaceFill))
                    .contentShape(Rectangle())
            }
            .disabled(nextDayDisabled)
            .opacity(nextDayDisabled ? 0.4 : 1)
            .accessibilityLabel(String(localized: "diary.nextDay"))
            .accessibilityIdentifier("diary.nextDay")
            .help(String(localized: "diary.nextDay"))
        }

        @ViewBuilder
        private func summaryCard(isPlaceholder: Bool) -> some View {
            let card = VStack(alignment: .leading, spacing: 10) {
                calorieBrief(isPlaceholder: isPlaceholder)
                Divider()
                macroBrief(isPlaceholder: isPlaceholder)
            }
            .padding(14)
            .background(briefSurfaceFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if isPlaceholder {
                card
                    .redacted(reason: .placeholder)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "diary.loading"))
                    .accessibilityIdentifier("diary.skeleton")
            } else {
                card.accessibilityElement(children: .contain)
            }
        }

        private func calorieBrief(isPlaceholder: Bool) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                let layout = usesAccessibilityLayout
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    : AnyLayout(HStackLayout(alignment: .top))
                layout {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(briefNumber(calorieProgress.current))
                            .font(.system(size: loggedFontSize, weight: .bold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(.primary)
                            .contentTransition(.opacity)
                            .animation(valueTransition, value: calorieProgress.current)
                        Text(String(localized: "diary.brief.kcalLogged"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if !usesAccessibilityLayout {
                        Spacer(minLength: 8)
                    }
                    remainingView(identifier: isPlaceholder ? nil : "diary.summary.remaining")
                }

                // The progress track and goal line stay in the tree while
                // placeholder/loading so the loaded card never changes height.
                ProgressView(value: calorieProgress.fraction ?? 0)
                    .progressViewStyle(MacroBarStyle(color: isOverGoal ? Color.red : Color.accentColor, height: 10))
                    .opacity(calorieProgress.fraction == nil ? 0 : 1)
                    .accessibilityHidden(calorieProgress.fraction == nil)
                    .accessibilityIdentifier(ifPresent: isPlaceholder ? nil : "diary.summary.progress")
                Text(String(format: String(localized: "diary.brief.ofGoal"), calorieProgress.targetText ?? ""))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(calorieProgress.targetText == nil ? 0 : 1)
                    .accessibilityHidden(calorieProgress.targetText == nil)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(ifPresent: isPlaceholder ? nil : "diary.summary.calories")
        }

        private func remainingView(identifier: String?) -> some View {
            VStack(alignment: usesAccessibilityLayout ? .leading : .trailing, spacing: 2) {
                if calorieProgress.hasTarget {
                    Text(remainingNumberText)
                        .font(.system(size: remainingFontSize, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(.primary)
                        .contentTransition(.opacity)
                        .animation(valueTransition, value: calorieProgress.current)
                    Text(remainingCaptionText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 44, alignment: usesAccessibilityLayout ? .leading : .trailing)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(ifPresent: identifier)
        }

        private var calorieDifference: Double? {
            let progress = calorieProgress
            guard progress.hasTarget else { return nil }
            let difference = progress.target - progress.current
            return difference.isFinite ? difference : nil
        }

        private var remainingNumberText: String {
            guard let calorieDifference else { return "—" }
            return briefNumber(abs(calorieDifference))
        }

        private var remainingCaptionText: String {
            guard let calorieDifference else {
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

        private func macroBrief(isPlaceholder: Bool) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer(minLength: 0)
                    if isPlaceholder {
                        // Same slot as the macro-mode button, no tap target.
                        Color.clear
                            .frame(minHeight: 44)
                            .accessibilityHidden(true)
                    } else {
                        macroModeButton
                    }
                }
                if usesAccessibilityLayout {
                    VStack(alignment: .leading, spacing: 12) {
                        macroColumns(isPlaceholder: isPlaceholder)
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        macroColumns(isPlaceholder: isPlaceholder)
                    }
                }
            }
        }

        @ViewBuilder
        private func macroColumns(isPlaceholder: Bool) -> some View {
            macroColumn(
                .protein,
                progress: proteinProgress,
                identifier: isPlaceholder ? nil : "diary.summary.protein",
            )
            macroColumn(
                .carbs,
                progress: carbsProgress,
                identifier: isPlaceholder ? nil : "diary.summary.carbs",
            )
            macroColumn(
                .fat,
                progress: fatProgress,
                identifier: isPlaceholder ? nil : "diary.summary.fat",
            )
        }

        private var macroModeText: String {
            diary.macroMode == .grams
                ? String(localized: "diary.macroMode.grams")
                : String(localized: "diary.macroMode.percent")
        }

        private var macroModeButton: some View {
            Button {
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
            .accessibilityIdentifier("diary.summary.macroMode")
            .accessibilityLabel(
                String(format: String(localized: "diary.macroMode.accessibilityLabel"), macroModeText),
            )
            .accessibilityHint(String(localized: "diary.macroMode.hint"))
            .sensoryFeedback(.selection, trigger: diary.macroMode)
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
            .accessibilityIdentifier(ifPresent: identifier)
        }

        @ViewBuilder
        private func mealSection(_ section: DiarySection) -> some View {
            if let slot = section.slot {
                Section {
                    mealHeroRow(section, slot: slot)
                    if section.logs.isEmpty {
                        emptySlotRow(section)
                    } else {
                        ForEach(section.logs) { log in
                            logRow(log)
                        }
                    }
                    addFoodRow(slot)
                }
            } else {
                Section {
                    if section.logs.isEmpty {
                        emptySlotRow(section)
                    } else {
                        ForEach(section.logs) { log in
                            logRow(log)
                        }
                    }
                } header: {
                    unslottedSectionHeader(section)
                }
            }
        }

        @ViewBuilder
        private func placeholderMealSection(_ section: DiarySection) -> some View {
            if let slot = section.slot {
                Section {
                    mealHeroRow(section, slot: slot, mode: .placeholder)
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
                macros: mode == .placeholder ? placeholderMacros : sectionMacros(section),
            )
            .accessibilityElement(children: mode == .placeholder ? .ignore : .contain)
            .accessibilityIdentifier(ifPresent: mode == .live ? "diary.section.\(slot.rawValue)" : nil)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)

            if usesAccessibilityLayout {
                hero
            } else {
                hero.listRowBackground(MealArtBackground(slot: slot))
            }
        }

        @ViewBuilder
        private func unslottedSectionHeader(_ section: DiarySection) -> some View {
            let corner = UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 16,
                style: .continuous,
            )
            // Section headers add the grouped inset on top of listRowInsets;
            // zero horizontal insets keep the banner flush with the card body.
            let headerInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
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
            .background(briefSurfaceFill)
            .clipShape(corner)
            .listRowInsets(headerInsets)
        }

        private func logRow(_ log: DiaryLog) -> some View {
            let isHighlighted = store.highlightedLogID == log.id
                && store.highlightTargetDate == diary.selectedDate
            let isBusy = store.busyLogIDs.contains(log.id)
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
                .contentShape(Rectangle())
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.accentColor)
                        .opacity(isHighlighted ? 0.2 : 0)
                        .padding(.horizontal, -6)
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
            .disabled(!canActOnRow(log))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                [log.title, log.quantity?.described, caloriesText(log.calories)]
                    .compactMap(\.self)
                    .joined(separator: ", "),
            )
            .accessibilityIdentifier("diary.log.\(log.id)")
            .accessibilityValue(
                isHighlighted ? String(localized: "diary.log.justLogged") : "",
            )
            .id(log.id)
            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            .listRowSeparator(.hidden)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if canActOnRow(log) {
                    Button(role: .destructive) {
                        store.send(.deleteRow(id: log.id))
                    } label: {
                        Label(String(localized: "diary.row.delete"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("diary.log.delete.\(log.id)")
                }
            }
            .contextMenu {
                if canActOnRow(log) {
                    Button {
                        store.send(.diary(.openLogEditor(log.id)))
                    } label: {
                        Label(String(localized: "diary.row.edit"), systemImage: "pencil")
                    }
                    .accessibilityIdentifier("diary.edit.\(log.id)")

                    let moveTargets = DiaryRowActionRules.moveTargets(
                        for: log,
                        prefs: visibleDay?.prefs ?? DiaryPrefs(),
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
                        selectedDate: diary.selectedDate,
                        today: diary.today,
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
        }

        private func canActOnRow(_ log: DiaryLog) -> Bool {
            !diary.isSessionExpired && !isChangingDate && !store.rowWorkStopped
                && !store.busyLogIDs.contains(log.id)
        }

        private func emptySlotRow(_ section: DiarySection) -> some View {
            Group {
                if let slot = section.slot, canLogLatest(for: slot) {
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
                            || isChangingDate
                            || diary.isSessionExpired,
                    )
                    .accessibilityIdentifier("diary.latest.\(slot.rawValue)")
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

        private func addFoodRow(_ slot: MealSlot) -> some View {
            VStack(spacing: 0) {
                Divider()
                Button(String(localized: "diary.addFood")) {
                    store.send(.diary(.addFood(slot)))
                }
                .disabled(diary.isSessionExpired || isChangingDate)
                .accessibilityLabel(DiaryLabels.addFood(for: slot))
                .accessibilityIdentifier("diary.addFood.\(slot.rawValue)")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            .listRowSeparator(.hidden)
        }

        private func sectionCalories(_ section: DiarySection) -> Double {
            section.logs.reduce(0) { $0 + $1.calories }
        }

        private func sectionMacros(_ section: DiarySection) -> String? {
            DiarySectionMacros.line(
                for: section.logs,
                mode: diary.macroMode,
                goal: visibleDay?.goal,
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

private struct DiaryHeaderBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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
