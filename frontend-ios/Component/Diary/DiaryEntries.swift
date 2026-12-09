import ComposableArchitecture
import Foundation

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
        /// Last known slot structure. Drives the loading placeholder's section
        /// count so it matches the loaded page before the first response.
        public var knownPrefs: DiaryPrefs?
        /// Tracked neighbour prefetches. Token-conditional; cleared on session reset.
        public var prefetching: [LocalDiaryDate: Token] = [:]
        /// Set by a prefetch 401; cleared by the next accepted authoritative read.
        public var prefetchBackoff: Bool = false

        public var placeholderPrefs: DiaryPrefs {
            knownPrefs ?? DiaryPrefs()
        }

        /// Enabled slots in diary order; the placeholder uses this so its
        /// section count cannot drift from the loaded page.
        public var placeholderSlots: [MealSlot] {
            MealSlot.allCases.filter { placeholderPrefs.isEnabled($0) }
        }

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
            knownPrefs: DiaryPrefs? = nil,
            prefetching: [LocalDiaryDate: Token] = [:],
            prefetchBackoff: Bool = false,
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
            self.knownPrefs = knownPrefs
            self.prefetching = prefetching
            self.prefetchBackoff = prefetchBackoff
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
            knownPrefs: DiaryPrefs? = nil,
            prefetching: [LocalDiaryDate: Token] = [:],
            prefetchBackoff: Bool = false,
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
            self.knownPrefs = knownPrefs
            self.prefetching = prefetching
            self.prefetchBackoff = prefetchBackoff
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
        /// Starts background reads for the neighbours of the selected day.
        case prefetchNeighbours
        case prefetchReceived(date: LocalDiaryDate, token: Token, day: DiaryDaySnapshot)
        case prefetchFailed(date: LocalDiaryDate, token: Token, error: DiaryServiceError)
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
        case prefetch(LocalDiaryDate)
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
                    throw DiaryServiceError.cancelled
                }
                do {
                    let day = try await base(date, expectedGeneration)
                    let currentAfter = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                    guard currentAfter else {
                        throw DiaryServiceError.cancelled
                    }
                    return day
                } catch {
                    if error is CancellationError {
                        throw error
                    }
                    let currentAfter = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                    guard currentAfter else {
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
    @Dependency(\.diaryPrefetch) private var diaryPrefetch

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
                guard !state.isSessionExpired else { return .none }
                return startRequest(state: &state, requestDate: state.selectedDate, mode: .refresh)

            case let .pullRefresh(id):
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

                // C9: only a settle that begins with no retained day or a date
                // change may prefetch. Refresh-driven reads (pull, retry from a
                // loaded failure, foreground refresh) keep the current window.
                let settlesFromInitialOrChange = switch state.phase {
                case .initialLoading, .loaded(_, .changingDate):
                    true
                default:
                    false
                }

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
                let reconciliation = DiaryDayReconciler.reconcile(
                    day: day,
                    savedLogOverrides: state.savedLogOverrides[requestDate] ?? [:],
                    deletedIDs: state.deletedIDs[requestDate] ?? [],
                    hiddenLogIDs: [],
                )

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
                    date: reconciliation.day.date,
                    logs: reconciliation.day.logs,
                    goal: resolvedGoal,
                    prefs: resolvedPrefs,
                )

                guard let newCache = state.cache.settling(requestDate, token: token, result: .success(reconciledDay))
                else {
                    return .none
                }

                state.savedLogOverrides[requestDate] = reconciliation.savedLogOverrides.isEmpty
                    ? nil : reconciliation.savedLogOverrides
                state.deletedIDs[requestDate] = reconciliation.deletedIDs.isEmpty
                    ? nil : reconciliation.deletedIDs
                if hasPendingGoal {
                    state.pendingGoalOverride = nil
                }
                if hasPendingPrefs {
                    state.pendingPrefsOverride = nil
                }
                state.cache = newCache
                state.knownPrefs = reconciledDay.prefs
                state.completedFetchCount += 1
                // A successful authoritative read is the only thing that
                // clears a prefetch 401 backoff.
                state.prefetchBackoff = false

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

                let noticeEffect: Effect<Action>
                if let pending = state.pendingMutationNotice,
                   pending.generation == generation,
                   pending.date == requestDate,
                   state.selectedDate == requestDate
                {
                    state.pendingMutationNotice = nil
                    noticeEffect = .send(.delegate(.mutationNoticeReady(
                        generation: generation,
                        date: pending.date,
                        notice: pending.notice,
                    )))
                } else {
                    noticeEffect = .none
                }
                let prefetchEffect: Effect<Action> =
                    (settlesFromInitialOrChange && diaryPrefetch.isEnabled)
                        ? .send(.prefetchNeighbours) : .none
                return .merge(noticeEffect, prefetchEffect)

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
                    let cancelPrefetchesEffect = cancelPrefetches(state: &state, keeping: [])
                    state.prefetchBackoff = false
                    state.cache = state.cache.reset()
                    state.savedLogOverrides = [:]
                    state.deletedIDs = [:]
                    state.pendingGoalOverride = nil
                    state.pendingPrefsOverride = nil
                    state.mutationNotice = nil
                    state.knownPrefs = nil
                    state.phase = .sessionExpired(requestDate: requestDate)
                    return .merge(
                        cancelPrefetchesEffect,
                        .send(.delegate(.sessionExpired(
                            selectedDate: requestDate,
                            generation: state.sessionGeneration,
                        ))),
                    )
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

                // A late prefetch for this date must not overwrite or prune
                // the local intent written below.
                let retireEffect = retirePrefetch(state: &state, date: onDate)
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

                return retireEffect

            case let .applyDeletedLog(generation, id, onDate):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }

                let retireEffect = retirePrefetch(state: &state, date: onDate)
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

                return retireEffect

            case let .invalidateCachedDay(generation, date):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                let retireEffect = retirePrefetch(state: &state, date: date)
                let pruneEffect = cancelPrefetches(state: &state, keeping: window(state.selectedDate))
                state.cache = state.cache.invalidate(date)
                return .merge(retireEffect, pruneEffect)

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

                // Only rewrite a settled success. A refresh can be in flight
                // for the same date; seeding over its token would park the
                // authoritative read forever.
                if case let .settled(.success(cachedDay)) = state.cache.entry(for: effectiveDate),
                   cachedDay.date == effectiveDate
                {
                    state.cache = state.cache.seed(
                        effectiveDate,
                        value: DiaryDaySnapshot(
                            date: cachedDay.date,
                            logs: cachedDay.logs,
                            goal: targets,
                            prefs: cachedDay.prefs,
                        ),
                    )
                }

                return .none

            case let .applySavedPreferences(generation, prefs):
                guard generation == state.sessionGeneration else { return .none }
                guard !state.isSessionExpired else { return .none }
                guard !prefs.enabledSlots.isEmpty else { return .none }
                state.knownPrefs = prefs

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

                // Every cached day shares the account's slot structure, so a
                // saved preference set must write through all settled days
                // without disturbing in-flight or failed entries.
                state.cache = state.cache.mapSettled { day in
                    DiaryDaySnapshot(
                        date: day.date,
                        logs: day.logs,
                        goal: day.goal,
                        prefs: prefs,
                    )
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
                let cancelPrefetchesEffect = cancelPrefetches(state: &state, keeping: [])
                state.prefetchBackoff = false
                state.cache = state.cache.reset()
                state.savedLogOverrides = [:]
                state.deletedIDs = [:]
                state.pendingGoalOverride = nil
                state.pendingPrefsOverride = nil
                state.mutationNotice = nil
                state.knownPrefs = nil
                state.phase = .sessionExpired(requestDate: state.selectedDate)
                return .merge(cancelPrefetchesEffect, .cancel(id: CancelID.diary))

            case .prefetchNeighbours:
                guard diaryPrefetch.isEnabled,
                      !state.isSessionExpired,
                      !state.prefetchBackoff
                else { return .none }

                var effects: [Effect<Action>] = []
                for target in prefetchTargets(selected: state.selectedDate, today: state.today) {
                    guard state.prefetching[target] == nil,
                          case .notRequested = state.cache.entry(for: target),
                          !isDirty(state, target),
                          let (cache, token) = state.cache.request(target)
                    else { continue }
                    state.cache = cache
                    state.prefetching[target] = token

                    let generation = state.sessionGeneration
                    let client = diaryClient
                    effects.append(
                        .run { send in
                            do {
                                let day = try await client.fetchDay(target, generation)
                                await send(.prefetchReceived(date: target, token: token, day: day))
                            } catch {
                                // A cancelled prefetch is silent: no action, no backoff.
                                if isCancelledDiaryError(error) {
                                    return
                                }
                                await send(.prefetchFailed(
                                    date: target, token: token, error: Self.diaryServiceError(from: error),
                                ))
                            }
                        }
                        .cancellable(id: CancelID.prefetch(target), cancelInFlight: true),
                    )
                }
                return effects.isEmpty ? .none : .merge(effects)

            case let .prefetchReceived(date, token, day):
                guard state.prefetching[date] == token else { return .none }
                state.prefetching[date] = nil

                guard day.date == date else {
                    // A mismatched payload is a silent, retryable failure:
                    // release the token without caching another day's snapshot.
                    if case let .inFlight(pending) = state.cache.entry(for: date), pending == token {
                        state.cache = state.cache.invalidate(date)
                    }
                    return .none
                }

                let reconciliation = DiaryDayReconciler.reconcile(
                    day: day,
                    savedLogOverrides: state.savedLogOverrides[date] ?? [:],
                    deletedIDs: state.deletedIDs[date] ?? [],
                    hiddenLogIDs: [],
                )
                // knownPrefs is the newest account-wide slot structure; never write it here.
                let resolved = DiaryDaySnapshot(
                    date: reconciliation.day.date,
                    logs: reconciliation.day.logs,
                    goal: reconciliation.day.goal,
                    prefs: state.knownPrefs ?? reconciliation.day.prefs,
                )
                guard let newCache = state.cache.settling(
                    date, token: token, result: .success(resolved),
                ) else { return .none }
                state.cache = newCache
                // Deliberately discard reconciliation.savedLogOverrides/deletedIDs:
                // a background read must not retire local intent.
                return .none

            case let .prefetchFailed(date, token, error):
                guard state.prefetching[date] == token else { return .none }
                state.prefetching[date] = nil
                if case let .inFlight(pending) = state.cache.entry(for: date), pending == token {
                    state.cache = state.cache.invalidate(date)
                }
                if isUnauthorizedDiaryError(error) {
                    // Never expire the session from a background read.
                    state.prefetchBackoff = true
                }
                return .none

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

    /// The cache window around a date: the date itself plus both neighbours.
    /// The selected day is included so a cached date change stays instant.
    private func window(_ date: LocalDiaryDate) -> Set<LocalDiaryDate> {
        [date.addingDays(-1), date, date.addingDays(1)]
    }

    /// The previous day always; the next day only while it is not beyond Today.
    private func prefetchTargets(
        selected: LocalDiaryDate,
        today: LocalDiaryDate,
    ) -> [LocalDiaryDate] {
        var targets: [LocalDiaryDate] = []
        let previous = selected.addingDays(-1)
        // Same Today rule as the forward target: never build beyond Today.
        if previous <= today {
            targets.append(previous)
        }
        if selected < today {
            targets.append(selected.addingDays(1))
        }
        return targets
    }

    /// A target with local intent must not be re-read behind the mutation.
    private func isDirty(_ state: State, _ date: LocalDiaryDate) -> Bool {
        if let overrides = state.savedLogOverrides[date], !overrides.isEmpty {
            return true
        }
        if let deletions = state.deletedIDs[date], !deletions.isEmpty {
            return true
        }
        return false
    }

    private static func diaryServiceError(from error: Error) -> DiaryServiceError {
        if let typed = error as? DiaryServiceError {
            typed
        } else if isUnauthorizedDiaryError(error) {
            .unauthorized
        } else if isCancelledDiaryError(error) {
            .cancelled
        } else {
            .server(diaryErrorMessage(error))
        }
    }

    /// Cancels every tracked prefetch outside `keeping`, token-conditionally
    /// invalidates its entry, clears its token, then prunes the cache to
    /// `keeping`. With the switch off the cache is left exactly as it was
    /// before T6b, so `CALCO_DIARY_PREFETCH=0` is a true control.
    private func cancelPrefetches(
        state: inout State,
        keeping: Set<LocalDiaryDate>,
    ) -> Effect<Action> {
        var effects: [Effect<Action>] = []
        // Array(...) snapshot: retirePrefetch mutates the dictionary.
        for date in Array(state.prefetching.keys) where !keeping.contains(date) {
            effects.append(retirePrefetch(state: &state, date: date))
        }
        if diaryPrefetch.isEnabled {
            state.cache = state.cache.invalidateWhere { !keeping.contains($0) }
        }
        return effects.isEmpty ? .none : .merge(effects)
    }

    /// Forgets one tracked prefetch, releasing its cache entry only when the
    /// entry still belongs to that exact token.
    private func retirePrefetch(state: inout State, date: LocalDiaryDate) -> Effect<Action> {
        guard let token = state.prefetching.removeValue(forKey: date) else { return .none }
        if case let .inFlight(pending) = state.cache.entry(for: date), pending == token {
            state.cache = state.cache.invalidate(date)
        }
        return .cancel(id: CancelID.prefetch(date))
    }

    private func startRequest(
        state: inout State,
        requestDate: LocalDiaryDate,
        mode: RequestMode,
        pullID: UUID? = nil,
    ) -> Effect<Action> {
        guard !state.isSessionExpired else {
            return settlePull(pullID)
        }

        state.pendingGoalOverride = nil
        state.pendingPrefsOverride = nil

        // Retire the target's prefetch before the duplicate guard below: its
        // in-flight entry would otherwise silently coalesce this visible read.
        let retireEffect = retirePrefetch(state: &state, date: requestDate)
        let pruneEffect = cancelPrefetches(state: &state, keeping: window(requestDate))

        if case .inFlight = state.cache.entry(for: requestDate) {
            return .merge(retireEffect, pruneEffect, settlePull(pullID))
        }

        // A date change must show the cached day immediately. Capture the
        // settled target before invalidation clears it for the authoritative
        // revalidation read.
        let cachedTarget: DiaryDaySnapshot? = if case let .settled(.success(day)) =
            state.cache.entry(for: requestDate),
            day.date == requestDate
        {
            day
        } else {
            nil
        }

        state.cache = state.cache.invalidate(requestDate)
        guard let (newCache, token) = state.cache.request(requestDate) else {
            return .merge(retireEffect, pruneEffect, settlePull(pullID))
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
            if let day = cachedTarget ?? retainedDay {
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
        let requestEffect: Effect<Action> = .run { send in
            await withTaskCancellationHandler {
                // Success, failure and cancellation all release the pull's
                // wait. SwiftUI's caller task never carries cancellation into
                // this effect; only the store's domain cancellations do.
                defer {
                    if let pullID {
                        DiaryRefreshWaiter.shared.settle(id: pullID)
                    }
                }
                do {
                    let day = try await client.fetchDay(requestDate, generation)
                    await send(.diaryReceived(generation: generation, requestDate: requestDate, token: token, day: day))
                } catch {
                    await send(.diaryFailed(
                        generation: generation,
                        requestDate: requestDate,
                        token: token,
                        error: Self.diaryServiceError(from: error),
                    ))
                }
            } onCancel: {
                if let pullID {
                    DiaryRefreshWaiter.shared.settle(id: pullID)
                }
            }
        }
        .cancellable(id: CancelID.diary, cancelInFlight: true)
        return .merge(retireEffect, pruneEffect, requestEffect)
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
