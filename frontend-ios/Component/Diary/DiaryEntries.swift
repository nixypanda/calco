import ComposableArchitecture
import Foundation
import os

private let diaryFeatureRefreshLogger = Logger(
    subsystem: "dev.calco.CalCo",
    category: "DiaryRefresh",
)

@Reducer
public struct DiaryEntries {
    public typealias Cache = ResourceCache<LocalDiaryDate, DiaryDaySnapshot, DiaryServiceError>
    public typealias Token = Cache.RequestToken

    public struct PendingGoalOverride: Equatable, Sendable {
        public let targets: DiaryGoalTargets
        public let date: LocalDiaryDate
        public let activeToken: Token
    }

    public struct PendingPrefsOverride: Equatable, Sendable {
        public let prefs: DiaryPrefs
        public let activeToken: Token
    }

    public struct PendingMutationNotice: Equatable, Sendable {
        public let generation: UInt64
        public let date: LocalDiaryDate
        public let notice: DiaryMutationNotice
    }

    public enum Activity: Equatable, Sendable {
        case settled
        case refreshing(requestDate: LocalDiaryDate, token: Token)
        case changingDate(from: LocalDiaryDate, requestDate: LocalDiaryDate, token: Token)
        case failure(requestDate: LocalDiaryDate, token: Token, message: String)
    }

    public enum Phase: Equatable, Sendable {
        case idle(requestDate: LocalDiaryDate)
        case initialLoading(requestDate: LocalDiaryDate, token: Token)
        case loaded(day: DiaryDaySnapshot, activity: Activity)
        case initialFailed(requestDate: LocalDiaryDate, token: Token, message: String)
        case sessionExpired(requestDate: LocalDiaryDate)

        public var requestDate: LocalDiaryDate {
            switch self {
            case let .idle(requestDate),
                 let .initialLoading(requestDate, _),
                 let .initialFailed(requestDate, _, _),
                 let .sessionExpired(requestDate):
                requestDate
            case let .loaded(day, activity):
                switch activity {
                case .settled:
                    day.date
                case let .refreshing(requestDate, _),
                     let .changingDate(_, requestDate, _),
                     let .failure(requestDate, _, _):
                    requestDate
                }
            }
        }
    }

    @ObservableState
    public struct State: Equatable {
        public var today: LocalDiaryDate
        public var phase: Phase
        public let sessionGeneration: UInt64
        public var cache: Cache
        public var macroMode: DiaryMacroDisplayMode
        public var savedLogOverrides: [LocalDiaryDate: [String: DiaryLog]] = [:]
        public var deletedIDs: [LocalDiaryDate: Set<String>] = [:]
        public var pendingGoalOverride: PendingGoalOverride?
        public var pendingPrefsOverride: PendingPrefsOverride?
        public var mutationNotice: DiaryMutationNotice?
        public var pendingMutationNotice: PendingMutationNotice?
        public var completedFetchCount: Int = 0

        public var selectedDate: LocalDiaryDate {
            switch phase {
            case let .idle(requestDate),
                 let .initialLoading(requestDate, _),
                 let .initialFailed(requestDate, _, _),
                 let .sessionExpired(requestDate):
                requestDate
            case let .loaded(day, activity):
                switch activity {
                case .settled:
                    day.date
                case let .refreshing(requestDate, _),
                     let .changingDate(_, requestDate, _),
                     let .failure(requestDate, _, _):
                    requestDate
                }
            }
        }

        public var visibleDay: DiaryDaySnapshot? {
            if case let .loaded(day, _) = phase {
                day
            } else {
                nil
            }
        }

        public var isSessionExpired: Bool {
            if case .sessionExpired = phase {
                true
            } else {
                false
            }
        }

        public var canGoNext: Bool {
            selectedDate < today && !isSessionExpired
        }

        public init(
            date: LocalDiaryDate,
            today: LocalDiaryDate,
            sessionGeneration: UInt64,
            macroMode: DiaryMacroDisplayMode = .grams,
            cache: Cache = Cache(),
            savedLogOverrides: [LocalDiaryDate: [String: DiaryLog]] = [:],
            deletedIDs: [LocalDiaryDate: Set<String>] = [:],
            pendingGoalOverride: PendingGoalOverride? = nil,
            pendingPrefsOverride: PendingPrefsOverride? = nil,
            mutationNotice: DiaryMutationNotice? = nil,
        ) {
            self.today = today
            phase = .idle(requestDate: min(date, today))
            self.sessionGeneration = sessionGeneration
            self.macroMode = macroMode
            self.cache = cache
            self.savedLogOverrides = savedLogOverrides
            self.deletedIDs = deletedIDs
            self.pendingGoalOverride = pendingGoalOverride
            self.pendingPrefsOverride = pendingPrefsOverride
            self.mutationNotice = mutationNotice
        }

        init(
            today: LocalDiaryDate,
            phase: Phase,
            sessionGeneration: UInt64 = 0,
            macroMode: DiaryMacroDisplayMode = .grams,
            cache: Cache = Cache(),
            savedLogOverrides: [LocalDiaryDate: [String: DiaryLog]] = [:],
            deletedIDs: [LocalDiaryDate: Set<String>] = [:],
            pendingGoalOverride: PendingGoalOverride? = nil,
            pendingPrefsOverride: PendingPrefsOverride? = nil,
            mutationNotice: DiaryMutationNotice? = nil,
        ) {
            self.today = today
            self.phase = phase
            self.sessionGeneration = sessionGeneration
            self.macroMode = macroMode
            self.cache = cache
            self.savedLogOverrides = savedLogOverrides
            self.deletedIDs = deletedIDs
            self.pendingGoalOverride = pendingGoalOverride
            self.pendingPrefsOverride = pendingPrefsOverride
            self.mutationNotice = mutationNotice
        }
    }

    public enum Action: Equatable, Sendable {
        case loadIfNeeded
        case load
        case retry
        case refresh
        /// A user pull-to-refresh. `id` is the plain identity of the caller's
        /// wait; the exclusive continuation lives in `DiaryRefreshWaiter`.
        case pullRefresh(id: UUID)
        case previousDay
        case nextDay
        case selectDate(LocalDiaryDate)
        case todayChanged(LocalDiaryDate)
        case foregroundRefresh(newToday: LocalDiaryDate)
        case toggleMacroMode
        case addFood(MealSlot)
        case openLogEditor(String)
        case openMeals
        case diaryReceived(generation: UInt64, requestDate: LocalDiaryDate, token: Token, day: DiaryDaySnapshot)
        case diaryFailed(generation: UInt64, requestDate: LocalDiaryDate, token: Token, error: DiaryServiceError)
        case applySavedLog(generation: UInt64, log: DiaryLog, replacingID: String, onDate: LocalDiaryDate)
        case applyDeletedLog(generation: UInt64, id: String, onDate: LocalDiaryDate)
        case invalidateCachedDay(generation: UInt64, date: LocalDiaryDate)
        case applySavedGoal(generation: UInt64, targets: DiaryGoalTargets, effectiveDate: LocalDiaryDate)
        case applySavedPreferences(generation: UInt64, prefs: DiaryPrefs)
        case showMutationNotice(generation: UInt64, date: LocalDiaryDate, notice: DiaryMutationNotice)
        case queueMutationNotice(generation: UInt64, date: LocalDiaryDate, notice: DiaryMutationNotice)
        case clearMutationNotice
        case expireSession
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case sessionExpired(selectedDate: LocalDiaryDate, generation: UInt64)
        case addFood(slot: MealSlot, date: LocalDiaryDate, generation: UInt64)
        case openLogEditor(id: String, date: LocalDiaryDate, generation: UInt64)
        case openMeals(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case mutationNoticeReady(
            generation: UInt64,
            date: LocalDiaryDate,
            notice: DiaryMutationNotice,
        )
    }

    private enum CancelID: Hashable {
        case diary
    }

    public struct Client: Sendable {
        public var fetchDay: @Sendable (LocalDiaryDate, UInt64) async throws -> DiaryDaySnapshot
        /// Wraps `self` so generation validity is checked before and after the
        /// underlying read. Stale generations surface as `.cancelled` (never
        /// `.unauthorized`) so a stale read cannot trigger session expiry.
        public func guarded(
            isCurrentGeneration: @escaping @MainActor @Sendable (UInt64) -> Bool,
        ) -> Self {
            let base = fetchDay
            return Self { date, expectedGeneration in
                let currentBefore = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                guard currentBefore else {
                    diaryFeatureRefreshLogger.notice("DiaryClient guarded precheck generationRejected")
                    throw DiaryServiceError.cancelled
                }
                diaryFeatureRefreshLogger.notice("DiaryClient guarded calling base")
                do {
                    let day = try await base(date, expectedGeneration)
                    let currentAfter = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                    guard currentAfter else {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded postcheck generationRejected")
                        throw DiaryServiceError.cancelled
                    }
                    return day
                } catch {
                    // Classify the ORIGINAL error here: the guarded wrapper can
                    // rewrite it to `.cancelled` below, erasing the source.
                    if error is CancellationError {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded caught swiftCancellation")
                    } else if let serviceError = error as? DiaryServiceError, serviceError == .cancelled {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded caught serviceCancelled")
                    } else if let urlError = error as? URLError, urlError.code == .cancelled {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded caught urlCancelled")
                    } else if let apiError = error as? CalCoAPIError, case .cancelled = apiError {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded caught apiCancelled")
                    } else if error is CalCoAPIError {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded caught apiError")
                    } else {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded caught otherError")
                    }
                    if error is CancellationError {
                        throw error
                    }
                    let currentAfter = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                    guard currentAfter else {
                        diaryFeatureRefreshLogger.notice("DiaryClient guarded catchpost generationRejected")
                        throw DiaryServiceError.cancelled
                    }
                    throw error
                }
            }
        }

        public static func guarded(
            base: @escaping @Sendable (LocalDiaryDate, UInt64) async throws -> DiaryDaySnapshot,
            isCurrentGeneration: @escaping @MainActor @Sendable (UInt64) -> Bool,
        ) -> Self {
            Self(fetchDay: base).guarded(isCurrentGeneration: isCurrentGeneration)
        }
    }

    @Dependency(\.diaryClient) private var diaryClient

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .loadIfNeeded:
                guard !state.isSessionExpired else { return .none }
                guard case .idle = state.phase else { return .none }
                return startRequest(state: &state, requestDate: state.selectedDate, mode: .initial)

            case .load:
                guard !state.isSessionExpired else { return .none }
                return startRequest(state: &state, requestDate: state.selectedDate, mode: .initial)

            case .retry:
                guard !state.isSessionExpired else { return .none }
                let requestDate = state.selectedDate
                if case let .loaded(day, .failure) = state.phase {
                    _ = day
                }
                return startRequest(state: &state, requestDate: requestDate, mode: .retry)

            case .refresh:
                diaryFeatureRefreshLogger.notice("DiaryEntries refresh action received")
                guard !state.isSessionExpired else { return .none }
                return startRequest(state: &state, requestDate: state.selectedDate, mode: .refresh)

            case let .pullRefresh(id):
                diaryFeatureRefreshLogger.notice("DiaryEntries pull refresh action received")
                guard !state.isSessionExpired else {
                    // No read will start, so release the caller's wait here.
                    return settlePull(id)
                }
                // A pull owns its read. Retire an in-flight read for this date
                // so the pull gets a fresh token and a completion of its own.
                if case .inFlight = state.cache.entry(for: state.selectedDate) {
                    state.cache = state.cache.invalidate(state.selectedDate)
                }
                return startRequest(
                    state: &state,
                    requestDate: state.selectedDate,
                    mode: .refresh,
                    pullID: id,
                )

            case .previousDay:
                guard !state.isSessionExpired else { return .none }
                let target = state.selectedDate.addingDays(-1)
                return .send(.selectDate(target))

            case .nextDay:
                guard state.canGoNext else { return .none }
                let target = state.selectedDate.addingDays(1)
                return .send(.selectDate(target))

            case let .selectDate(date):
                guard !state.isSessionExpired else { return .none }
                let clamped = min(date, state.today)
                let current = state.selectedDate

                if clamped == current {
                    switch state.phase {
                    case .initialFailed, .idle:
                        return startRequest(state: &state, requestDate: clamped, mode: .initial)
                    case .loaded(_, .failure):
                        return startRequest(state: &state, requestDate: clamped, mode: .retry)
                    default:
                        return .none
                    }
                }

                // A real date change retires any mutation notice tied to the
                // previous day, including one still awaiting read completion.
                // Same-date refreshes/retries preserve it.
                state.mutationNotice = nil
                state.pendingMutationNotice = nil

                if case .inFlight = state.cache.entry(for: current) {
                    state.cache = state.cache.invalidate(current)
                }

                return startRequest(state: &state, requestDate: clamped, mode: .change(from: current))

            case let .todayChanged(changed):
                state.today = changed
                return .none

            case let .foregroundRefresh(newToday):
                let oldToday = state.today
                let wasViewingToday = (state.selectedDate == oldToday)

                if newToday == oldToday {
                    state.today = newToday
                    guard !state.isSessionExpired else { return .none }
                    guard wasViewingToday else { return .none }
                    return startRequest(state: &state, requestDate: state.selectedDate, mode: .refresh)
                }

                state.today = newToday

                if wasViewingToday || state.selectedDate > newToday {
                    state.mutationNotice = nil
                    if state.isSessionExpired {
                        state.phase = .sessionExpired(requestDate: newToday)
                        return .none
                    }
                    // Force a fresh target read even when that date is already
                    // in flight; otherwise rollover would leave the old day.
                    state.cache = state.cache.invalidate(newToday)
                    return startRequest(state: &state, requestDate: newToday, mode: .initial)
                }

                return .none

            case .toggleMacroMode: state.macroMode = (state.macroMode == .grams) ? .percent : .grams
                return .none

            case let .addFood(slot):
                guard !state.isSessionExpired else { return .none }
                guard !isChangingDate(state.phase) else { return .none }
                return .send(.delegate(.addFood(
                    slot: slot,
                    date: state.selectedDate,
                    generation: state.sessionGeneration,
                )))

            case let .openLogEditor(id):
                guard !state.isSessionExpired else { return .none }
                guard !isChangingDate(state.phase) else { return .none }
                guard let day = state.visibleDay, day.logs.contains(where: { $0.id == id }) else {
                    return .none
                }
                return .send(.delegate(.openLogEditor(
                    id: id,
                    date: state.selectedDate,
                    generation: state.sessionGeneration,
                )))

            case .openMeals:
                guard !state.isSessionExpired else { return .none }
                guard !isChangingDate(state.phase) else { return .none }
                return .send(.delegate(.openMeals(
                    date: state.selectedDate,
                    mealSlot: nil,
                    generation: state.sessionGeneration,
                )))

            case let .diaryReceived(generation, requestDate, token, day):
                guard generation == state.sessionGeneration else { return .none }
                guard requestDate == state.selectedDate else { return .none }
                guard isTokenActive(state.phase, requestDate: requestDate, token: token) else { return .none }

                if day.date != requestDate {
                    if state.pendingGoalOverride?.activeToken == token {
                        state.pendingGoalOverride = nil
                    }
                    if state.pendingPrefsOverride?.activeToken == token {
                        state.pendingPrefsOverride = nil
                    }
                    guard let newCache = state.cache.settling(
                        requestDate,
                        token: token,
                        result: .failure(.server("")),
                    ) else {
                        return .none
                    }
                    state.cache = newCache
                    return applyFailure(
                        state: &state,
                        requestDate: requestDate,
                        token: token,
                        message: String(localized: "diary.error.generic"),
                    )
                }

                // Fresh fetch reconciliation: prune stale overrides/tombstones
                // and let local saved rows win until the server catches up.
                // Compute all local results first; commit them only after the
                // cache accepts this completion.
                let fetchedIDs = Set(day.logs.map(\.id))
                var overrides = state.savedLogOverrides[requestDate] ?? [:]
                overrides = overrides.filter { fetchedIDs.contains($0.key) }
                let tombstones = state.deletedIDs[requestDate] ?? []
                let stillStale = tombstones.intersection(fetchedIDs)

                let resolvedLogs = day.logs
                    .filter { !tombstones.contains($0.id) }
                    .map { row -> DiaryLog in
                        guard let saved = overrides[row.id] else { return row }
                        if saved == row {
                            var mutableOverrides = overrides
                            mutableOverrides.removeValue(forKey: row.id)
                            overrides = mutableOverrides
                            return row
                        }
                        return saved
                    }

                let hasPendingGoal = state.pendingGoalOverride?.activeToken == token
                    && state.pendingGoalOverride?.date == requestDate
                let hasPendingPrefs = state.pendingPrefsOverride?.activeToken == token

                var resolvedGoal = day.goal
                if let pending = state.pendingGoalOverride, hasPendingGoal {
                    resolvedGoal = pending.targets
                }
                var resolvedPrefs = day.prefs
                if let pending = state.pendingPrefsOverride, hasPendingPrefs {
                    resolvedPrefs = pending.prefs
                }

                let reconciledDay = DiaryDaySnapshot(
                    date: day.date,
                    logs: resolvedLogs,
                    goal: resolvedGoal,
                    prefs: resolvedPrefs,
                )

                guard let newCache = state.cache.settling(requestDate, token: token, result: .success(reconciledDay))
                else {
                    return .none
                }

                state.savedLogOverrides[requestDate] = overrides.isEmpty ? nil : overrides
                state.deletedIDs[requestDate] = stillStale.isEmpty ? nil : stillStale
                if hasPendingGoal {
                    state.pendingGoalOverride = nil
                }
                if hasPendingPrefs {
                    state.pendingPrefsOverride = nil
                }
                state.cache = newCache
                state.completedFetchCount += 1

                switch state.phase {
                case .initialLoading, .idle:
                    state.phase = .loaded(day: reconciledDay, activity: .settled)
                case let .loaded(retainedDay, .refreshing):
                    state.phase = .loaded(day: reconciledDay, activity: .settled)
                    _ = retainedDay
                case .loaded(_, .changingDate):
                    state.phase = .loaded(day: reconciledDay, activity: .settled)
                case .loaded(_, .failure):
                    state.phase = .loaded(day: reconciledDay, activity: .settled)
                case .initialFailed:
                    state.phase = .loaded(day: reconciledDay, activity: .settled)
                default:
                    state.phase = .loaded(day: reconciledDay, activity: .settled)
                }

                guard let pending = state.pendingMutationNotice,
                      pending.generation == generation,
                      pending.date == requestDate,
                      state.selectedDate == requestDate
                else {
                    return .none
                }
                state.pendingMutationNotice = nil
                return .send(.delegate(.mutationNoticeReady(
                    generation: generation,
                    date: pending.date,
                    notice: pending.notice,
                )))

            case let .diaryFailed(generation, requestDate, token, error):
                guard generation == state.sessionGeneration else { return .none }
                guard requestDate == state.selectedDate else { return .none }
                guard isTokenActive(state.phase, requestDate: requestDate, token: token) else { return .none }

                if isCancelledDiaryError(error) {
                    // A cancelled/superseded read must release its own cache
                    // slot. Otherwise the token stays `.inFlight` forever and
                    // the ordinary duplicate guard in `startRequest` silently
                    // coalesces every later explicit refresh on this date, so
                    // a user pull never reaches the service. Release only the
                    // exact token that failed; a newer in-flight request keeps
                    // its entry and cannot be settled by this stale completion.
                    if case let .inFlight(pending) = state.cache.entry(for: requestDate),
                       pending == token
                    {
                        state.cache = state.cache.invalidate(requestDate)
                        if case let .loaded(day, _) = state.phase {
                            state.phase = .loaded(day: day, activity: .settled)
                        }
                    }
                    if state.pendingGoalOverride?.activeToken == token {
                        state.pendingGoalOverride = nil
                    }
                    if state.pendingPrefsOverride?.activeToken == token {
                        state.pendingPrefsOverride = nil
                    }
                    return .none
                }

                if isUnauthorizedDiaryError(error) {
                    state.cache = state.cache.reset()
                    state.savedLogOverrides = [:]
                    state.deletedIDs = [:]
                    state.pendingGoalOverride = nil
                    state.pendingPrefsOverride = nil
                    state.mutationNotice = nil
                    state.phase = .sessionExpired(requestDate: requestDate)
                    return .send(.delegate(.sessionExpired(
                        selectedDate: requestDate,
                        generation: state.sessionGeneration,
                    )))
                }

                if state.pendingGoalOverride?.activeToken == token {
                    state.pendingGoalOverride = nil
                }
                if state.pendingPrefsOverride?.activeToken == token {
                    state.pendingPrefsOverride = nil
                }

                let message = diaryErrorMessage(error)
                guard let newCache = state.cache.settling(requestDate, token: token, result: .failure(error)) else {
                    return .none
                }
                state.cache = newCache
                let failureEffect = applyFailure(
                    state: &state,
                    requestDate: requestDate,
                    token: token,
                    message: message,
                )
                guard let pending = state.pendingMutationNotice,
                      pending.generation == generation,
                      pending.date == requestDate,
                      state.selectedDate == requestDate
                else {
                    return failureEffect
                }
                state.pendingMutationNotice = nil
                return .merge(
                    failureEffect,
                    .send(.delegate(.mutationNoticeReady(
                        generation: generation,
                        date: pending.date,
                        notice: pending.notice,
                    ))),
                )

            case let .applySavedLog(generation, log, replacingID, onDate):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }

                let effectiveID = log.id.isEmpty ? replacingID : log.id

                var overrides = state.savedLogOverrides[onDate] ?? [:]
                overrides.removeValue(forKey: replacingID)
                overrides[effectiveID] = log
                state.savedLogOverrides[onDate] = overrides

                if var tombstones = state.deletedIDs[onDate] {
                    tombstones.remove(effectiveID)
                    state.deletedIDs[onDate] = tombstones.isEmpty ? nil : tombstones
                }

                if state.selectedDate == onDate,
                   let visible = state.visibleDay,
                   visible.date == onDate
                {
                    var logs = visible.logs
                    if let index = logs.firstIndex(where: { $0.id == replacingID || $0.id == effectiveID }) {
                        logs[index] = log
                    } else {
                        logs.append(log)
                    }
                    let updatedDay = DiaryDaySnapshot(
                        date: visible.date,
                        logs: logs,
                        goal: visible.goal,
                        prefs: visible.prefs,
                    )
                    if case let .loaded(_, activity) = state.phase {
                        state.phase = .loaded(day: updatedDay, activity: activity)
                    }
                }

                switch state.cache.entry(for: onDate) {
                case let .settled(.success(cachedDay)):
                    var logs = cachedDay.logs
                    if let index = logs.firstIndex(where: { $0.id == replacingID || $0.id == effectiveID }) {
                        logs[index] = log
                    } else {
                        logs.append(log)
                    }
                    let updatedCacheDay = DiaryDaySnapshot(
                        date: cachedDay.date,
                        logs: logs,
                        goal: cachedDay.goal,
                        prefs: cachedDay.prefs,
                    )
                    state.cache = state.cache.invalidate(onDate)
                    state.cache = state.cache.seed(onDate, value: updatedCacheDay)
                default:
                    break
                }

                return .none

            case let .applyDeletedLog(generation, id, onDate):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }

                state.savedLogOverrides[onDate]?.removeValue(forKey: id)
                if state.savedLogOverrides[onDate]?.isEmpty == true {
                    state.savedLogOverrides[onDate] = nil
                }
                var tombstones = state.deletedIDs[onDate] ?? []
                tombstones.insert(id)
                state.deletedIDs[onDate] = tombstones

                if state.selectedDate == onDate,
                   let visible = state.visibleDay,
                   visible.date == onDate
                {
                    let logs = visible.logs.filter { $0.id != id }
                    let updatedDay = DiaryDaySnapshot(
                        date: visible.date,
                        logs: logs,
                        goal: visible.goal,
                        prefs: visible.prefs,
                    )
                    if case let .loaded(_, activity) = state.phase {
                        state.phase = .loaded(day: updatedDay, activity: activity)
                    }
                }

                switch state.cache.entry(for: onDate) {
                case let .settled(.success(cachedDay)):
                    let logs = cachedDay.logs.filter { $0.id != id }
                    let updatedCacheDay = DiaryDaySnapshot(
                        date: cachedDay.date,
                        logs: logs,
                        goal: cachedDay.goal,
                        prefs: cachedDay.prefs,
                    )
                    state.cache = state.cache.invalidate(onDate)
                    state.cache = state.cache.seed(onDate, value: updatedCacheDay)
                default:
                    break
                }

                return .none

            case let .invalidateCachedDay(generation, date):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                state.cache = state.cache.invalidate(date)
                return .none

            case let .applySavedGoal(generation, targets, effectiveDate):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                guard state.selectedDate == effectiveDate else { return .none }

                let activeToken: Token? = switch state.phase {
                case let .initialLoading(requestDate, token) where requestDate == effectiveDate:
                    token
                case let .loaded(_, .refreshing(requestDate, token)) where requestDate == effectiveDate:
                    token
                case let .loaded(_, .changingDate(_, requestDate, token)) where requestDate == effectiveDate:
                    token
                default:
                    nil
                }

                if let token = activeToken {
                    state.pendingGoalOverride = PendingGoalOverride(
                        targets: targets,
                        date: effectiveDate,
                        activeToken: token,
                    )
                }

                if let visible = state.visibleDay, visible.date == effectiveDate {
                    let updatedDay = DiaryDaySnapshot(
                        date: visible.date,
                        logs: visible.logs,
                        goal: targets,
                        prefs: visible.prefs,
                    )
                    if case let .loaded(_, activity) = state.phase {
                        state.phase = .loaded(day: updatedDay, activity: activity)
                    }
                }

                return .none

            case let .applySavedPreferences(generation, prefs):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                guard !prefs.enabledSlots.isEmpty else { return .none }

                let activeToken: Token? = switch state.phase {
                case let .initialLoading(requestDate, token) where requestDate == state.selectedDate:
                    token
                case let .loaded(_, .refreshing(requestDate, token)) where requestDate == state.selectedDate:
                    token
                case let .loaded(_, .changingDate(_, requestDate, token)) where requestDate == state.selectedDate:
                    token
                default:
                    nil
                }

                if let visible = state.visibleDay {
                    let updatedDay = DiaryDaySnapshot(
                        date: visible.date,
                        logs: visible.logs,
                        goal: visible.goal,
                        prefs: prefs,
                    )
                    if case let .loaded(_, activity) = state.phase {
                        state.phase = .loaded(day: updatedDay, activity: activity)
                    }
                }

                if let token = activeToken {
                    state.pendingPrefsOverride = PendingPrefsOverride(prefs: prefs, activeToken: token)
                }

                return .none

            case let .showMutationNotice(generation, date, notice):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                guard date == state.selectedDate else { return .none }
                state.mutationNotice = notice
                return .none

            case let .queueMutationNotice(generation, date, notice):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                guard date == state.selectedDate else { return .none }
                state.pendingMutationNotice = PendingMutationNotice(
                    generation: generation,
                    date: date,
                    notice: notice,
                )
                return .none

            case .clearMutationNotice:
                state.mutationNotice = nil
                return .none

            case .expireSession:
                guard !state.isSessionExpired else { return .none }
                state.cache = state.cache.reset()
                state.savedLogOverrides = [:]
                state.deletedIDs = [:]
                state.pendingGoalOverride = nil
                state.pendingPrefsOverride = nil
                state.mutationNotice = nil
                state.phase = .sessionExpired(requestDate: state.selectedDate)
                return .cancel(id: CancelID.diary)

            case .delegate:
                return .none
            }
        }
    }

    private enum RequestMode {
        case initial
        case refresh
        case retry
        case change(from: LocalDiaryDate)
    }

    /// Releases a pull observer when no read will run (early exits in
    /// `startRequest`). Delivered as an effect so the reducer itself performs
    /// no runtime side effect.
    private func settlePull(_ pullID: UUID?) -> Effect<Action> {
        guard let pullID else { return .none }
        return .run { _ in DiaryRefreshWaiter.shared.settle(id: pullID) }
    }

    private func startRequest(
        state: inout State,
        requestDate: LocalDiaryDate,
        mode: RequestMode,
        pullID: UUID? = nil,
    ) -> Effect<Action> {
        diaryFeatureRefreshLogger.notice("DiaryEntries startRequest invoked")
        guard !state.isSessionExpired else {
            diaryFeatureRefreshLogger.notice("DiaryEntries startRequest skipped sessionExpired")
            return settlePull(pullID)
        }

        state.pendingGoalOverride = nil
        state.pendingPrefsOverride = nil

        if case .inFlight = state.cache.entry(for: requestDate) {
            diaryFeatureRefreshLogger.notice("DiaryEntries startRequest skipped cacheInFlight")
            return settlePull(pullID)
        }

        state.cache = state.cache.invalidate(requestDate)
        guard let (newCache, token) = state.cache.request(requestDate) else {
            diaryFeatureRefreshLogger.notice("DiaryEntries startRequest skipped requestTokenUnavailable")
            return settlePull(pullID)
        }
        state.cache = newCache

        let retainedDay: DiaryDaySnapshot? = if case let .loaded(day, _) = state.phase {
            day
        } else {
            nil
        }

        switch mode {
        case .initial:
            state.phase = .initialLoading(requestDate: requestDate, token: token)
        case .refresh:
            if let day = retainedDay {
                state.phase = .loaded(day: day, activity: .refreshing(requestDate: requestDate, token: token))
            } else {
                state.phase = .initialLoading(requestDate: requestDate, token: token)
            }
        case .retry:
            if let day = retainedDay {
                state.phase = .loaded(day: day, activity: .refreshing(requestDate: requestDate, token: token))
            } else {
                state.phase = .initialLoading(requestDate: requestDate, token: token)
            }
        case let .change(from):
            if let day = retainedDay {
                state.phase = .loaded(
                    day: day,
                    activity: .changingDate(from: from, requestDate: requestDate, token: token),
                )
            } else {
                state.phase = .initialLoading(requestDate: requestDate, token: token)
            }
        }

        let generation = state.sessionGeneration
        let client = diaryClient
        return .run { send in
            await withTaskCancellationHandler {
                // Success, failure and cancellation all release the pull's
                // wait. SwiftUI's caller task never carries cancellation into
                // this effect; only the store's domain cancellations do.
                defer {
                    if let pullID {
                        DiaryRefreshWaiter.shared.settle(id: pullID)
                    }
                }
                diaryFeatureRefreshLogger.notice("DiaryEntries refresh effect entered")
                do {
                    let day = try await client.fetchDay(requestDate, generation)
                    diaryFeatureRefreshLogger.notice("DiaryEntries refresh effect client success")
                    await send(.diaryReceived(generation: generation, requestDate: requestDate, token: token, day: day))
                } catch {
                    if isCancelledDiaryError(error) {
                        diaryFeatureRefreshLogger.notice("DiaryEntries refresh effect client cancelled")
                    } else {
                        diaryFeatureRefreshLogger.notice("DiaryEntries refresh effect client failed")
                    }
                    let serviceError: DiaryServiceError = if let typed = error as? DiaryServiceError {
                        typed
                    } else if isUnauthorizedDiaryError(error) {
                        .unauthorized
                    } else if isCancelledDiaryError(error) {
                        .cancelled
                    } else {
                        .server(diaryErrorMessage(error))
                    }
                    await send(.diaryFailed(
                        generation: generation,
                        requestDate: requestDate,
                        token: token,
                        error: serviceError,
                    ))
                }
            } onCancel: {
                if let pullID {
                    DiaryRefreshWaiter.shared.settle(id: pullID)
                }
            }
        }
        .cancellable(id: CancelID.diary, cancelInFlight: true)
    }

    private func applyFailure(
        state: inout State,
        requestDate: LocalDiaryDate,
        token: Token,
        message: String,
    ) -> Effect<Action> {
        switch state.phase {
        case let .loaded(day, _):
            state.phase = .loaded(
                day: day,
                activity: .failure(requestDate: requestDate, token: token, message: message),
            )
        case .initialLoading:
            state.phase = .initialFailed(requestDate: requestDate, token: token, message: message)
        case .idle:
            state.phase = .initialFailed(requestDate: requestDate, token: token, message: message)
        default:
            state.phase = .initialFailed(requestDate: requestDate, token: token, message: message)
        }
        return .none
    }

    private func isChangingDate(_ phase: Phase) -> Bool {
        if case .loaded(_, .changingDate) = phase {
            true
        } else {
            false
        }
    }

    private func isTokenActive(_ phase: Phase, requestDate: LocalDiaryDate, token: Token) -> Bool {
        switch phase {
        case let .initialLoading(activeDate, activeToken):
            activeDate == requestDate && activeToken == token
        case let .initialFailed(activeDate, activeToken, _):
            activeDate == requestDate && activeToken == token
        case let .loaded(_, .refreshing(activeDate, activeToken)):
            activeDate == requestDate && activeToken == token
        case let .loaded(_, .changingDate(_, activeDate, activeToken)):
            activeDate == requestDate && activeToken == token
        case let .loaded(_, .failure(activeDate, activeToken, _)):
            activeDate == requestDate && activeToken == token
        default:
            false
        }
    }
}

public extension DependencyValues {
    var diaryClient: DiaryEntries.Client {
        get { self[DiaryClientKey.self] }
        set { self[DiaryClientKey.self] = newValue }
    }
}

private enum DiaryClientKey: DependencyKey {
    static let liveValue: DiaryEntries.Client = .init { _, _ in
        throw DiaryServiceError.unknown
    }

    static let testValue: DiaryEntries.Client = .init { _, _ in
        throw DiaryServiceError.unknown
    }
}
