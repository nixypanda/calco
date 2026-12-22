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
    ) -> TestStore<GoalSettings.State, GoalSettings.Action> {
        TestStore(initialState: state) {
            GoalSettings()
        } withDependencies: {
            $0.diarySettingsClient = DiarySettings.Client(
                fetchGoal: fetchGoal,
                saveGoal: saveGoal,
                fetchPreferences: { _ in
                    XCTFail("unexpected fetchPreferences")
                    throw DiarySettingsServiceError.unknown
                },
                updatePreferences: { _, _ in
                    XCTFail("unexpected updatePreferences")
                    throw DiarySettingsServiceError.unknown
                },
            )
        }
    }

    func testTaskLoadsOnceAndIgnoresStaleCompletions() async {
        let goal = goalSnapshot()
        let calls = LockIsolated(0)
        let loadGate = Gate()
        let store = makeStore(state: initialState(), fetchGoal: { _, _ in
            let call = calls.withValue { value in
                value += 1
                return value
            }
            if call > 1 {
                await loadGate.wait()
            }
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
        await store.send(.goalReceived(context: context, token: 2, date: today, result: .success(goal)))
        XCTAssertEqual(store.state.goalPhase, .loading)
        await loadGate.release()
        await store.receive(.goalReceived(context: context, token: 3, date: today, result: .success(goal))) {
            $0.goalPhase = .loaded(goal)
        }
        XCTAssertEqual(calls.value, 2)

        let baseline = goalSnapshot()
        let authoritative = goalSnapshot(calories: 2075, protein: 150, carbs: 200, fat: 75)
        let edited = texts(calories: "2075", fat: "75")
        let foreign = DiarySettings.RequestContext(
            accountID: "other-account",
            generation: generation,
            settingsID: settingsID,
        )
        let gate = Gate()
        let saveStore = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            saveGoal: { _, _ in
                await gate.wait()
                return authoritative
            },
        )
        await saveStore.send(.saveGoals) {
            $0.goalSave = .saving
        }
        let staleSnapshot = goalSnapshot(calories: 1, protein: 1, carbs: 1, fat: 1)
        await saveStore.send(.goalSaveReceived(context: foreign, token: 1, result: .success(staleSnapshot)))
        XCTAssertEqual(saveStore.state.goalSave, .saving)
        XCTAssertEqual(saveStore.state.goalPhase, .loaded(baseline))

        await gate.release()
        await saveStore.receive(.goalSaveReceived(context: context, token: 1, result: .success(authoritative))) {
            $0.goalPhase = .loaded(authoritative)
            $0.goalTexts = self.texts(calories: "2075", fat: "75")
            $0.loadedGoalTexts = self.loadedBaseline(authoritative)
            $0.goalSave = .savedPendingDelivery
            $0.goalDayReview = .none
        }
        await saveStore.receive(.delegate(.goalSaved(
            settingsID: settingsID,
            generation: generation,
            targets: CalCoStoreMapping.diaryGoal(from: authoritative),
            effectiveDate: today,
        )))
    }

    func testGoalSaveUsesExactTargetsThenReconcilesAmbiguousFailure() async {
        let baseline = goalSnapshot()
        let authoritative = goalSnapshot(calories: 2075, protein: 150, carbs: 200, fat: 75)
        let captured = LockIsolated<SaveGoalRequest?>(nil)
        let edited = texts(calories: "2075", fat: "75")

        let store = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            saveGoal: { _, request in
                captured.setValue(request)
                return authoritative
            },
        )
        XCTAssertTrue(store.state.canSaveGoals)

        await store.send(.saveGoals) {
            $0.goalSave = .saving
        }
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
        let savedRequest = captured.value
        XCTAssertEqual(savedRequest?.localDate, today)
        XCTAssertEqual(savedRequest?.deviceTimeZone, "America/New_York")
        XCTAssertEqual(savedRequest?.exactTargets?.calorieTarget, Decimal(2075))
        XCTAssertEqual(savedRequest?.exactTargets?.proteinTargetG, Decimal(150))
        XCTAssertEqual(savedRequest?.exactTargets?.carbsTargetG, Decimal(200))
        XCTAssertEqual(savedRequest?.exactTargets?.fatTargetG, Decimal(75))
        await store.send(.closeTapped)
        await store.send(.load)
        await store.send(.retryGoals)
        await store.send(.goalFieldChanged(.fat, "1"))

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
        let reconcileStore = makeStore(
            state: loadedGoalState(snapshot: baseline, texts: edited),
            fetchGoal: { _, _ in authoritative },
            saveGoal: { _, _ in throw DiarySettingsServiceError.server("timeout") },
        )
        await reconcileStore.send(.saveGoals) {
            $0.goalSave = .saving
        }
        await reconcileStore.receive(.goalSaveReceived(
            context: context,
            token: 1,
            result: .failure(.ambiguous("timeout")),
        )) {
            $0.goalSave = .reconciling("timeout", freeze)
        }
        await reconcileStore.receive(.goalReconcileReceived(
            context: context,
            token: 1,
            result: .success(authoritative),
        )) {
            $0.goalPhase = .loaded(authoritative)
            $0.goalTexts = self.texts(calories: "2075", fat: "75")
            $0.loadedGoalTexts = self.loadedBaseline(authoritative)
            $0.goalSave = .savedPendingDelivery
            $0.goalDayReview = .none
        }
        await reconcileStore.receive(.delegate(.goalSaved(
            settingsID: settingsID,
            generation: generation,
            targets: CalCoStoreMapping.diaryGoal(from: authoritative),
            effectiveDate: today,
        )))

        var retryState = loadedGoalState(snapshot: baseline, texts: edited)
        retryState.goalSave = .needsReconciliation("offline", freeze)
        let retryStore = makeStore(state: retryState, fetchGoal: { _, _ in baseline })
        await retryStore.send(.checkSavedGoal) {
            $0.goalSave = .reconciling("offline", freeze)
        }
        await retryStore.receive(.goalReconcileReceived(context: context, token: 1, result: .success(baseline))) {
            $0.goalPhase = .loaded(baseline)
            $0.goalSave = .failed(String(localized: "settings.goals.error.reconciled"))
        }
        XCTAssertEqual(retryStore.state.goalTexts, edited, "A loser reconcile keeps the user's draft")

        let changedBaseline = goalSnapshot(calories: 2100, protein: 160, carbs: 210, fat: 80)
        var changedState = loadedGoalState(snapshot: baseline, texts: edited)
        changedState.goalSave = .needsReconciliation("offline", freeze)
        let changedStore = makeStore(state: changedState, fetchGoal: { _, _ in changedBaseline })
        await changedStore.send(.checkSavedGoal) {
            $0.goalSave = .reconciling("offline", freeze)
        }
        await changedStore.receive(.goalReconcileReceived(
            context: context, token: 1, result: .success(changedBaseline),
        )) {
            $0.goalPhase = .loaded(changedBaseline)
            $0.goalSave = .failed(String(localized: "settings.goals.error.reconciledChanged"))
        }

        let closeStore = makeStore(state: loadedGoalState())
        await closeStore.send(.closeTapped)
        await closeStore.receive(.delegate(.close(settingsID: settingsID)))
    }

    func testValidationMessagesGateSaveAndClearOnEdit() async {
        let validation = DiaryGoalForm.validate(
            calories: "",
            protein: "150",
            carbs: "200",
            fat: "70",
            locale: locale,
        )
        guard case let .failure(invalid) = validation else {
            return XCTFail("Blank input must be rejected")
        }
        XCTAssertEqual(invalid.message, String(localized: "settings.goals.error.invalidNumbers"))
        let cases: [(String, String, String, String, String)] = [
            ("0", "0", "0", "0", String(localized: "settings.goals.error.caloriesPositive")),
            ("4", "-1", "0", "0", String(localized: "settings.goals.error.macrosNonNegative")),
            ("1", "0", "0", "0", String(localized: "settings.goals.error.formula")),
        ]
        for (calories, protein, carbs, fat, message) in cases {
            guard case let .failure(error) = DiaryGoalForm.validate(
                calories: calories, protein: protein, carbs: carbs, fat: fat, locale: locale,
            ) else {
                return XCTFail("Expected a validation failure for \(calories)/\(protein)/\(carbs)/\(fat)")
            }
            XCTAssertEqual(error.message, message)
        }

        let formula = String(localized: "settings.goals.error.formula")
        let store = makeStore(state: loadedGoalState(texts: texts(calories: "1")))
        XCTAssertEqual(store.state.goalValidationMessage, formula)
        XCTAssertTrue(store.state.hasUnsavedGoalChanges)

        await store.send(.saveGoals) {
            $0.goalSave = .failed(formula)
        }
        XCTAssertEqual(store.state.goalValidationMessage, formula)
        XCTAssertNil(store.state.goalSaveErrorMessage, "The same message must not render twice")

        await store.send(.goalFieldChanged(.calories, "2030")) {
            $0.goalTexts.calories = "2030"
            $0.goalSave = .idle
        }
        XCTAssertNil(store.state.goalValidationMessage)
        XCTAssertNil(store.state.goalSave.errorMessage)
    }

    func testSixDecimalGoalTargetsAreSupportedAndSevenRejected() throws {
        XCTAssertEqual(DiaryGoalForm.maximumFractionDigits, 6)
        XCTAssertNotNil(DiaryGoalForm.decimal("10.123456", locale: locale))
        XCTAssertNil(DiaryGoalForm.decimal("10.1234567", locale: locale))
        XCTAssertTrue(
            try DiaryGoalForm.isSupportedDecimal(XCTUnwrap(Decimal(string: "1.123456", locale: locale))),
        )
        XCTAssertFalse(
            try DiaryGoalForm.isSupportedDecimal(XCTUnwrap(Decimal(string: "1.1234567", locale: locale))),
        )

        let result = DiaryGoalForm.validate(
            calories: "40.493824",
            protein: "10.123456",
            carbs: "0",
            fat: "0",
            locale: locale,
        )
        switch result {
        case let .success(targets):
            XCTAssertEqual(targets.calorieTarget, Decimal(string: "40.493824", locale: locale))
            XCTAssertEqual(targets.proteinTargetG, Decimal(string: "10.123456", locale: locale))
            XCTAssertEqual(
                DiaryGoalForm.text(forDecimal: targets.proteinTargetG, locale: locale),
                "10.123456",
            )
        case let .failure(error):
            XCTFail("Six-decimal targets must validate, got \(error)")
        }

        let rejected = DiaryGoalForm.validate(
            calories: "40.493824",
            protein: "10.1234567",
            carbs: "0",
            fat: "0",
            locale: locale,
        )
        guard case .failure(.invalidNumbers) = rejected else {
            return XCTFail("Seven-decimal input must be rejected as invalid numbers")
        }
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
            $0.goalPhase = .failed(message, pose: .signedOut)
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
}
