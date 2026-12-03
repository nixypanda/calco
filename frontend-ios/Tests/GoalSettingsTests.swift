@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class GoalSettingsTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let nextDay = LocalDiaryDate(year: 2026, month: 11, day: 25)
    private let generation = UInt64(42)
    private let accountID = "user-1"
    private let settingsID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    private let locale = Locale(identifier: "en_US_POSIX")

    private var context: DiarySettings.RequestContext {
        DiarySettings.RequestContext(
            accountID: accountID,
            generation: generation,
            settingsID: settingsID,
        )
    }

    private func goalSnapshot(
        date: LocalDiaryDate? = nil,
        calories: Double = 2000,
        protein: Double = 150,
        carbs: Double = 200,
        fat: Double = 70,
    ) -> GoalSnapshot {
        GoalSnapshot(
            requestedDate: date ?? today,
            effectiveFrom: nil,
            source: .saved,
            targets: GoalTargets(
                calorieTarget: calories,
                proteinTargetG: protein,
                carbsTargetG: carbs,
                fatTargetG: fat,
            ),
            exactTargets: GoalTargetsDecimal(
                calorieTarget: Decimal(Int(calories)),
                proteinTargetG: Decimal(Int(protein)),
                carbsTargetG: Decimal(Int(carbs)),
                fatTargetG: Decimal(Int(fat)),
            ),
        )
    }

    private func allSlots() -> Set<MealSlot> {
        Set(MealSlot.allCases)
    }

    private func texts(
        calories: String = "2000",
        protein: String = "150",
        carbs: String = "200",
        fat: String = "70",
    ) -> GoalSettings.GoalTexts {
        var value = GoalSettings.GoalTexts()
        value[.calories] = calories
        value[.protein] = protein
        value[.carbs] = carbs
        value[.fat] = fat
        return value
    }

    private func loadedBaseline(_ snapshot: GoalSnapshot) -> [GoalSettings.GoalField: String] {
        let exact = snapshot.exactTargets!
        return [
            .calories: DiaryGoalForm.text(forDecimal: exact.calorieTarget, locale: locale),
            .protein: DiaryGoalForm.text(forDecimal: exact.proteinTargetG, locale: locale),
            .carbs: DiaryGoalForm.text(forDecimal: exact.carbsTargetG, locale: locale),
            .fat: DiaryGoalForm.text(forDecimal: exact.fatTargetG, locale: locale),
        ]
    }

    private func initialState() -> GoalSettings.State {
        var state = GoalSettings.State(
            accountID: accountID,
            today: today,
            timeZone: TimeZone(identifier: "America/New_York")!,
            sessionGeneration: generation,
            id: settingsID,
            locale: locale,
        )
        state.goalLoadToken = 1
        return state
    }

    private func loadedGoalState(
        snapshot: GoalSnapshot? = nil,
        texts edited: GoalSettings.GoalTexts? = nil,
    ) -> GoalSettings.State {
        let snapshot = snapshot ?? goalSnapshot()
        var state = initialState()
        state.goalPhase = .loaded(snapshot)
        state.loadedGoalTexts = loadedBaseline(snapshot)
        state.goalTexts = edited ?? texts()
        return state
    }

    private func makeStore(
        state: GoalSettings.State,
        fetchGoal: @escaping @Sendable (DiarySettings.RequestContext, LocalDiaryDate) async throws
            -> GoalSnapshot = { _, _ in
                XCTFail("unexpected fetchGoal")
                throw DiarySettingsServiceError.unknown
            },
        saveGoal: @escaping @Sendable (DiarySettings.RequestContext, SaveGoalRequest) async throws
            -> GoalSnapshot = { _, _ in
                XCTFail("unexpected saveGoal")
                throw DiarySettingsServiceError.unknown
            },
        fetchPreferences: @escaping @Sendable (DiarySettings.RequestContext) async throws -> DiaryPreferences = { _ in
            XCTFail("unexpected fetchPreferences")
            throw DiarySettingsServiceError.unknown
        },
        updatePreferences: @escaping @Sendable (DiarySettings.RequestContext, DiaryPreferences) async throws
            -> DiaryPreferences = { _, _ in
                XCTFail("unexpected updatePreferences")
                throw DiarySettingsServiceError.unknown
            },
    ) -> TestStore<GoalSettings.State, GoalSettings.Action> {
        TestStore(initialState: state) {
            GoalSettings()
        } withDependencies: {
            $0.diarySettingsClient = DiarySettings.Client(
                fetchGoal: fetchGoal,
                saveGoal: saveGoal,
                fetchPreferences: fetchPreferences,
                updatePreferences: updatePreferences,
            )
        }
    }

    func testTaskLoadsOnlyGoalsOnce() async {
        let goal = goalSnapshot()
        let calls = LockIsolated(0)
        let store = makeStore(state: initialState(), fetchGoal: { _, _ in
            calls.withValue { $0 += 1 }
            return goal
        })
        await store.send(.task)
        await store.receive(.load) {
            $0.goalLoadToken = 2
            $0.goalPhase = .loading
        }
        await store.receive(.goalReceived(context: context, token: 2, date: today, result: .success(goal))) {
            $0.goalPhase = .loaded(goal)
            $0.goalTexts = self.texts()
            $0.loadedGoalTexts = self.loadedBaseline(goal)
        }
        await store.send(.task)
        XCTAssertEqual(calls.value, 1)
        await store.send(.load) {
            $0.goalLoadToken = 3
            $0.goalPhase = .loading
        }
        await store.receive(.goalReceived(context: context, token: 3, date: today, result: .success(goal))) {
            $0.goalPhase = .loaded(goal)
        }
        XCTAssertEqual(calls.value, 2)
    }

    func testStaleLoadCompletionCannotClobberNewerToken() async {
        let goal = goalSnapshot()
        var loading = initialState()
        loading.goalPhase = .loading
        let loadingStore = makeStore(state: loading)

        await loadingStore.send(.goalReceived(context: context, token: 0, date: today, result: .success(goal)))
        XCTAssertEqual(loadingStore.state.goalPhase, .loading)
        await loadingStore.send(.goalReceived(context: context, token: 1, date: today, result: .success(goal))) {
            $0.goalPhase = .loaded(goal)
            $0.goalTexts = self.texts()
            $0.loadedGoalTexts = self.loadedBaseline(goal)
        }
    }

    func testGoalSaveUsesExactDecimalAndDelegatesMappedTargets() async {
        let baseline = goalSnapshot()
        let authoritative = goalSnapshot(calories: 2075, protein: 150, carbs: 200, fat: 75)
        let captured = SaveCapture()
        let edited = texts(calories: "2075", fat: "75")

        let store = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            saveGoal: { _, request in
                await captured.record(request)
                return authoritative
            },
        )
        XCTAssertTrue(store.state.canSaveGoals)

        await store.send(.saveGoals) {
            $0.goalSave = .saving
        }
        await captured.wait()
        let savedRequest = await captured.snapshot()
        XCTAssertEqual(savedRequest?.localDate, today)
        XCTAssertEqual(savedRequest?.deviceTimeZone, "America/New_York")
        XCTAssertEqual(savedRequest?.exactTargets?.calorieTarget, Decimal(2075))
        XCTAssertEqual(savedRequest?.exactTargets?.proteinTargetG, Decimal(150))
        XCTAssertEqual(savedRequest?.exactTargets?.carbsTargetG, Decimal(200))
        XCTAssertEqual(savedRequest?.exactTargets?.fatTargetG, Decimal(75))

        await store.receive(.goalSaveReceived(context: context, token: 1, result: .success(authoritative))) {
            $0.goalPhase = .loaded(authoritative)
            $0.goalTexts = self.texts(calories: "2075", fat: "75")
            $0.loadedGoalTexts = self.loadedBaseline(authoritative)
            $0.goalSave = .savedPendingDelivery
            $0.goalDayReview = .none
        }
        await store.receive(.delegate(.goalSaved(
            settingsID: settingsID,
            generation: generation,
            targets: CalCoStoreMapping.diaryGoal(from: authoritative),
            effectiveDate: today,
        )))
        XCTAssertTrue(store.state.isAwaitingSavedDelivery)
        XCTAssertTrue(store.state.isLeaveGuarded)
        XCTAssertFalse(store.state.hasUnsavedGoalChanges)
        XCTAssertFalse(store.state.canEditForm)
        await store.send(.closeTapped)
        await store.send(.load)
        await store.send(.retryGoals)
        await store.send(.goalFieldChanged(.fat, "1"))
    }

    func testAmbiguousGoalSaveReconcilesFromFrozenAttempt() async {
        let baseline = goalSnapshot()
        let authoritative = goalSnapshot(calories: 2075, protein: 150, carbs: 200, fat: 75)
        let edited = texts(calories: "2075", fat: "75")
        let freeze = GoalSettings.GoalReconciliation(
            context: context,
            attempted: GoalTargetsDecimal(
                calorieTarget: Decimal(2075),
                proteinTargetG: Decimal(150),
                carbsTargetG: Decimal(200),
                fatTargetG: Decimal(75),
            ),
            previous: baseline,
            requestedDate: today,
        )

        let store = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            fetchGoal: { _, _ in authoritative },
            saveGoal: { _, _ in throw DiarySettingsServiceError.server("timeout") },
        )

        await store.send(.saveGoals) {
            $0.goalSave = .saving
        }
        await store.receive(.goalSaveReceived(
            context: context,
            token: 1,
            result: .failure(.ambiguous("timeout")),
        )) {
            $0.goalSave = .reconciling("timeout", freeze)
        }
        await store.receive(.goalReconcileReceived(context: context, token: 1, result: .success(authoritative))) {
            $0.goalPhase = .loaded(authoritative)
            $0.goalTexts = self.texts(calories: "2075", fat: "75")
            $0.loadedGoalTexts = self.loadedBaseline(authoritative)
            $0.goalSave = .savedPendingDelivery
            $0.goalDayReview = .none
        }
        await store.receive(.delegate(.goalSaved(
            settingsID: settingsID,
            generation: generation,
            targets: CalCoStoreMapping.diaryGoal(from: authoritative),
            effectiveDate: today,
        )))
    }

    func testDayChangePreservesDraftAndGatesSaveUntilReview() async {
        let baseline = goalSnapshot()
        let changedDay = nextDay
        let newDay = goalSnapshot(date: changedDay)
        let edited = texts(calories: "2075", fat: "75")
        let store = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            fetchGoal: { _, _ in newDay },
        )

        await store.send(.todayChanged(changedDay)) {
            $0.today = changedDay
        }
        await store.send(.saveGoals) {
            $0.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
            $0.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
            $0.goalLoadToken = 2
        }
        await store.receive(.goalReloadedForNewDay(
            context: context,
            token: 2,
            preserveDraft: true,
            result: .success(newDay),
        )) {
            $0.goalPhase = .loaded(newDay)
            $0.goalDayReview = .required(String(localized: "settings.goals.error.dayChanged"))
            $0.goalSave = .failed(String(localized: "settings.goals.error.dayChanged"))
        }
        XCTAssertEqual(store.state.goalTexts, edited)
        XCTAssertFalse(store.state.canSaveGoals)

        await store.send(.reviewNewDayGoal) {
            $0.goalDayReview = .none
            $0.goalSave = .idle
        }
        XCTAssertTrue(store.state.canSaveGoals)
    }

    func testUnauthorizedSaveExpiresSessionOnce() async {
        let baseline = goalSnapshot()
        let edited = texts(calories: "2075", fat: "75")
        let message = String(localized: "diary.error.sessionExpired")
        let store = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            saveGoal: { _, _ in throw DiarySettingsServiceError.unauthorized },
        )

        await store.send(.saveGoals) {
            $0.goalSave = .saving
        }
        await store.receive(.goalSaveReceived(context: context, token: 1, result: .failure(.unauthorized))) {
            $0.goalSave = .failed(message)
            $0.goalPhase = .failed(message)
            $0.lifecycle = .expired
        }
        await store.receive(.delegate(.sessionExpired(settingsID: settingsID, generation: generation)))
        await store.send(.goalReceived(context: context, token: 1, date: today, result: .success(baseline)))
    }

    func testStaleAccountContextCannotClobberNewerGoalSave() async {
        let baseline = goalSnapshot()
        let authoritative = goalSnapshot(calories: 2075, protein: 150, carbs: 200, fat: 75)
        let edited = texts(calories: "2075", fat: "75")
        let foreign = DiarySettings.RequestContext(
            accountID: "other-account",
            generation: generation,
            settingsID: settingsID,
        )
        let gate = Gate()
        let store = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            saveGoal: { _, _ in
                await gate.wait()
                return authoritative
            },
        )

        await store.send(.saveGoals) {
            $0.goalSave = .saving
        }
        let staleSnapshot = goalSnapshot(calories: 1, protein: 1, carbs: 1, fat: 1)
        await store.send(.goalSaveReceived(context: foreign, token: 1, result: .success(staleSnapshot)))
        XCTAssertEqual(store.state.goalSave, .saving)
        XCTAssertEqual(store.state.goalPhase, .loaded(baseline))

        await gate.release()
        await store.receive(.goalSaveReceived(context: context, token: 1, result: .success(authoritative))) {
            $0.goalPhase = .loaded(authoritative)
            $0.goalTexts = self.texts(calories: "2075", fat: "75")
            $0.loadedGoalTexts = self.loadedBaseline(authoritative)
            $0.goalSave = .savedPendingDelivery
            $0.goalDayReview = .none
        }
        await store.receive(.delegate(.goalSaved(
            settingsID: settingsID,
            generation: generation,
            targets: CalCoStoreMapping.diaryGoal(from: authoritative),
            effectiveDate: today,
        )))
    }

    func testLiveClientRejectsStaleGenerationBeforeTransport() async throws {
        let flag = Flag()
        let acceptedGeneration = generation + 1
        let service = ProbeService { await flag.mark() }
        let live = DiarySettings.Client.live(
            service: service,
            isCurrent: { $0.generation == acceptedGeneration },
        )
        let edited = texts(calories: "2075", fat: "75")
        let message = String(localized: "diary.error.sessionExpired")

        let store = TestStore(initialState: loadedGoalState(texts: edited)) {
            GoalSettings()
        } withDependencies: {
            $0.diarySettingsClient = live
        }

        await store.send(.saveGoals) {
            $0.goalSave = .saving
        }
        await store.receive(.goalSaveReceived(context: context, token: 1, result: .failure(.unauthorized))) {
            $0.goalSave = .failed(message)
            $0.goalPhase = .failed(message)
            $0.lifecycle = .expired
        }
        await store.receive(.delegate(.sessionExpired(settingsID: settingsID, generation: generation)))
        let reachedTransport = await flag.value
        XCTAssertFalse(reachedTransport, "Stale generation must be rejected before PUT")
        let date = today
        let request = try SaveGoalRequest(localDate: date, deviceTimeZone: "UTC",
                                          exactTargets: XCTUnwrap(goalSnapshot().exactTargets))
        let prefs = DiaryPreferences(enabledSlots: [.breakfast])
        for operation in 0 ..< 4 {
            do {
                switch operation {
                case 0: _ = try await live.fetchGoal(context, date)
                case 1: _ = try await live.saveGoal(context, request)
                case 2: _ = try await live.fetchPreferences(context)
                default: _ = try await live.updatePreferences(context, prefs)
                }
                XCTFail("Stale request accepted")
            } catch {
                XCTAssertTrue(isUnauthorizedDiarySettingsError(error))
            }
        }
        let staleReachedTransport = await flag.value
        XCTAssertFalse(staleReachedTransport)
        let valid = DiarySettings.RequestContext(
            accountID: accountID,
            generation: acceptedGeneration,
            settingsID: settingsID,
        )
        _ = try? await live.fetchGoal(valid, date)
        let validReachedTransport = await flag.value
        XCTAssertTrue(validReachedTransport, "The probe must be reachable for a current context")
    }

    private actor Flag {
        private var marked = false
        func mark() {
            marked = true
        }

        var value: Bool {
            marked
        }
    }

    private struct ProbeService: DiarySettingsServicing {
        let mark: @Sendable () async -> Void

        func fetchGoal(on _: LocalDiaryDate) async throws -> GoalSnapshot {
            await mark()
            throw DiarySettingsServiceError.unknown
        }

        func saveGoal(_: SaveGoalRequest) async throws -> GoalSnapshot {
            await mark()
            throw DiarySettingsServiceError.unknown
        }

        func fetchDiaryPreferences() async throws -> DiaryPreferences {
            await mark()
            throw DiarySettingsServiceError.unknown
        }

        func updateDiaryPreferences(_: DiaryPreferences) async throws -> DiaryPreferences {
            await mark()
            throw DiarySettingsServiceError.unknown
        }
    }

    private actor Gate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            if isOpen {
                return
            }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    private actor SaveCapture {
        private var request: SaveGoalRequest?
        private var recorded = false
        private var continuation: CheckedContinuation<Void, Never>?

        func record(_ request: SaveGoalRequest) {
            self.request = request
            recorded = true
            continuation?.resume()
            continuation = nil
        }

        func wait() async {
            if recorded {
                return
            }
            await withCheckedContinuation { continuation = $0 }
        }

        func snapshot() -> SaveGoalRequest? {
            request
        }
    }
}
