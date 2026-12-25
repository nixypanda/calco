@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class GoalSettingsTests {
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
                Issue.record("unexpected fetchGoal")
                throw DiarySettingsServiceError.unknown
            },
        saveGoal: @escaping @Sendable (DiarySettings.RequestContext, SaveGoalRequest) async throws
            -> GoalSnapshot = { _, _ in
                Issue.record("unexpected saveGoal")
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
                    Issue.record("unexpected fetchPreferences")
                    throw DiarySettingsServiceError.unknown
                },
                updatePreferences: { _, _ in
                    Issue.record("unexpected updatePreferences")
                    throw DiarySettingsServiceError.unknown
                },
            )
        }
    }

    @Test func taskLoadsOnceAndIgnoresStaleCompletions() async {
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
        #expect(calls.value == 1)

        await store.send(.load) {
            $0.goalLoadToken = 3
            $0.goalPhase = .loading
        }
        await store.send(.goalReceived(context: context, token: 2, date: today, result: .success(goal)))
        #expect(store.state.goalPhase == .loading)
        await loadGate.release()
        await store.receive(.goalReceived(context: context, token: 3, date: today, result: .success(goal))) {
            $0.goalPhase = .loaded(goal)
        }
        #expect(calls.value == 2)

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
        #expect(saveStore.state.goalSave == .saving)
        #expect(saveStore.state.goalPhase == .loaded(baseline))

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

    @Test func goalSaveUsesExactTargetsThenReconcilesAmbiguousFailure() async {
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
        #expect(store.state.canSaveGoals)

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
        #expect(store.state.isAwaitingSavedDelivery)
        #expect(store.state.isLeaveGuarded)
        #expect(!store.state.hasUnsavedGoalChanges)
        #expect(!store.state.canEditForm)
        let savedRequest = captured.value
        #expect(savedRequest?.localDate == today)
        #expect(savedRequest?.deviceTimeZone == "America/New_York")
        #expect(savedRequest?.exactTargets?.calorieTarget == Decimal(2075))
        #expect(savedRequest?.exactTargets?.proteinTargetG == Decimal(150))
        #expect(savedRequest?.exactTargets?.carbsTargetG == Decimal(200))
        #expect(savedRequest?.exactTargets?.fatTargetG == Decimal(75))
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
        #expect(retryStore.state.goalTexts == edited, "A loser reconcile keeps the user's draft")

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

    @Test func validationMessagesGateSaveAndClearOnEdit() async {
        let validation = DiaryGoalForm.validate(
            calories: "",
            protein: "150",
            carbs: "200",
            fat: "70",
            locale: locale,
        )
        guard case let .failure(invalid) = validation else {
            Issue.record("Blank input must be rejected")
            return
        }
        #expect(invalid.message == String(localized: "settings.goals.error.invalidNumbers"))
        let cases: [(String, String, String, String, String)] = [
            ("0", "0", "0", "0", String(localized: "settings.goals.error.caloriesPositive")),
            ("4", "-1", "0", "0", String(localized: "settings.goals.error.macrosNonNegative")),
            ("1", "0", "0", "0", String(localized: "settings.goals.formula")),
            ("1000", "150", "-57.5", "70", DiaryGoalValidationError.macrosExceedCalories(used: 1230).message),
        ]
        for (calories, protein, carbs, fat, message) in cases {
            guard case let .failure(error) = DiaryGoalForm.validate(
                calories: calories, protein: protein, carbs: carbs, fat: fat, locale: locale,
            ) else {
                Issue.record("Expected a validation failure for \(calories)/\(protein)/\(carbs)/\(fat)")
                return
            }
            #expect(error.message == message)
        }

        let formula = String(localized: "settings.goals.formula")
        let store = makeStore(state: loadedGoalState(texts: texts(calories: "1")))
        #expect(store.state.goalValidationMessage == formula)
        #expect(store.state.hasUnsavedGoalChanges)

        #expect(!store.state.canSaveGoals)

        await store.send(.goalFieldChanged(.calories, "2030")) {
            $0.goalTexts.calories = "2030"
            $0.goalTexts.carbs = "200"
        }
        #expect(store.state.goalValidationMessage == nil)
        #expect(store.state.goalSave.errorMessage == nil)
    }

    @Test func everyEditRefillsCarbsSoTheGoalAddsUp() async {
        let store = makeStore(state: loadedGoalState(snapshot: goalSnapshot(calories: 2030)))
        store.exhaustivity = .off

        await store.send(.goalFieldChanged(.calories, "2000"))
        #expect(store.state.goalTexts == texts(calories: "2000", carbs: "192.5"))
        #expect(store.state.canSaveGoals)

        await store.send(.goalFieldChanged(.fat, "66.66666"))
        #expect(store.state.goalTexts == texts(calories: "2000", carbs: "200.00015", fat: "66.6666"))
        #expect(store.state.goalValidationMessage == nil)

        await store.send(.goalFieldChanged(.carbs, "1"))
        #expect(store.state.goalTexts.carbs == "200.00015")

        await store.send(.goalStepped(.protein, .increase))
        await store.send(.goalStepped(.fat, .decrease))
        #expect(store.state.goalTexts == texts(
            calories: "2000", protein: "155", carbs: "197.25015", fat: "65.6666",
        ))

        await store.send(.goalFieldChanged(.protein, "150."))
        #expect(store.state.goalValidationMessage == nil)
        await store.send(.goalStepped(.protein, .increase))
        #expect(store.state.goalTexts.protein == "155")

        await store.send(.goalFieldChanged(.calories, "1000"))
        #expect(!store.state.canSaveGoals)
        #expect(store.state.goalValidationMessage?.contains("1,211") == true)
        #expect(store.state.carbsDisplay == "0")

        await store.send(.goalFieldChanged(.calories, ""))
        #expect(store.state.carbsDisplay == "—")
        #expect(store.state.goalValidationMessage == String(localized: "settings.goals.error.invalidNumbers"))

        await store.send(.goalStepped(.calories, .decrease))
        #expect(store.state.goalTexts.calories == "50")
    }

    @Test func sixDecimalGoalTargetsAreSupportedAndSevenRejected() throws {
        #expect(DiaryGoalForm.maximumFractionDigits == 6)
        #expect(DiaryGoalForm.decimal("10.123456", locale: locale) != nil)
        #expect(DiaryGoalForm.decimal("10.1234567", locale: locale) == nil)
        #expect(try DiaryGoalForm.isSupportedDecimal(#require(Decimal(string: "1.123456", locale: locale))))
        #expect(try !DiaryGoalForm.isSupportedDecimal(#require(Decimal(string: "1.1234567", locale: locale))))

        let result = DiaryGoalForm.validate(
            calories: "40.493824",
            protein: "10.123456",
            carbs: "0",
            fat: "0",
            locale: locale,
        )
        switch result {
        case let .success(targets):
            #expect(targets.calorieTarget == Decimal(string: "40.493824", locale: locale))
            #expect(targets.proteinTargetG == Decimal(string: "10.123456", locale: locale))
            #expect(DiaryGoalForm.text(forDecimal: targets.proteinTargetG, locale: locale) == "10.123456")
        case let .failure(error):
            Issue.record("Six-decimal targets must validate, got \(error)")
        }

        let rejected = DiaryGoalForm.validate(
            calories: "40.493824",
            protein: "10.1234567",
            carbs: "0",
            fat: "0",
            locale: locale,
        )
        guard case .failure(.invalidNumbers) = rejected else {
            Issue.record("Seven-decimal input must be rejected as invalid numbers")
            return
        }
    }

    @Test func dayChangePreservesDraftAndGatesSaveUntilReview() async {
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
        #expect(store.state.goalTexts == edited)
        #expect(!store.state.canSaveGoals)

        await store.send(.reviewNewDayGoal) {
            $0.goalDayReview = .none
            $0.goalSave = .idle
        }
        #expect(store.state.canSaveGoals)
    }

    @Test func liveClientRejectsStaleGenerationBeforeTransport() async throws {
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
        #expect(!reachedTransport, "Stale generation must be rejected before PUT")
        let date = today
        let request = try SaveGoalRequest(localDate: date, deviceTimeZone: "UTC",
                                          exactTargets: #require(goalSnapshot().exactTargets))
        let prefs = DiaryPreferences(enabledSlots: [.breakfast])
        for operation in 0 ..< 4 {
            do {
                switch operation {
                case 0: _ = try await live.fetchGoal(context, date)
                case 1: _ = try await live.saveGoal(context, request)
                case 2: _ = try await live.fetchPreferences(context)
                default: _ = try await live.updatePreferences(context, prefs)
                }
                Issue.record("Stale request accepted")
            } catch {
                #expect(isUnauthorizedDiarySettingsError(error))
            }
        }
        let staleReachedTransport = await flag.value
        #expect(!staleReachedTransport)
        let valid = DiarySettings.RequestContext(
            accountID: accountID,
            generation: acceptedGeneration,
            settingsID: settingsID,
        )
        _ = try? await live.fetchGoal(valid, date)
        let validReachedTransport = await flag.value
        #expect(validReachedTransport, "The probe must be reachable for a current context")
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
