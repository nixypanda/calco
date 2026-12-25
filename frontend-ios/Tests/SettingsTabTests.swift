@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class SettingsTabTests {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func root() -> SettingsTab.State {
        SettingsTab.State(sessionGeneration: 7, accountID: "acct-1", today: today)
    }

    private func snapshot(date: LocalDiaryDate? = nil, saved: Bool = false) -> GoalSnapshot {
        GoalSnapshot(
            requestedDate: date ?? today, effectiveFrom: nil, source: .saved,
            targets: GoalTargets(calorieTarget: saved ? 2275 : 2230, proteinTargetG: 150,
                                 carbsTargetG: 250, fatTargetG: saved ? 75 : 70),
            exactTargets: GoalTargetsDecimal(calorieTarget: saved ? 2275 : 2230, proteinTargetG: 150,
                                             carbsTargetG: 250, fatTargetG: saved ? 75 : 70),
        )
    }

    private func apply(_ snapshot: GoalSnapshot, to state: inout GoalSettings.State) {
        let exact = snapshot.exactTargets!
        let baseline: [GoalSettings.GoalField: String] = [
            .calories: DiaryGoalForm.text(forDecimal: exact.calorieTarget, locale: state.locale),
            .protein: DiaryGoalForm.text(forDecimal: exact.proteinTargetG, locale: state.locale),
            .carbs: DiaryGoalForm.text(forDecimal: exact.carbsTargetG, locale: state.locale),
            .fat: DiaryGoalForm.text(forDecimal: exact.fatTargetG, locale: state.locale),
        ]
        state.goalPhase = .loaded(snapshot)
        state.loadedGoalTexts = baseline
        for (field, text) in baseline {
            state.goalTexts[field] = text
        }
    }

    private func goals(_ id: UUID = UUID(20)) -> GoalSettings.State {
        var state = GoalSettings.State(accountID: "acct-1", today: today,
                                       timeZone: TimeZone(secondsFromGMT: 0)!, sessionGeneration: 7,
                                       id: id, locale: Locale(identifier: "en_US_POSIX"))
        apply(snapshot(), to: &state)
        return state
    }

    private func slots(_ id: UUID = UUID(21)) -> MealSlotSettings.State {
        var state = MealSlotSettings.State(accountID: "acct-1", sessionGeneration: 7, id: id)
        state.prefsPhase = .loaded(DiaryPreferences(enabledSlots: Set(MealSlot.allCases)))
        state.selectedSlots = Set(MealSlot.allCases)
        return state
    }

    private func makeStore(_ state: SettingsTab.State? = nil) -> TestStore<SettingsTab.State, SettingsTab.Action> {
        let authoritative = snapshot(saved: true)
        return TestStore(initialState: state ?? root()) {
            SettingsTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.date = .constant(now)
            $0.diarySettingsClient = DiarySettings.Client(
                fetchGoal: { _, _ in Issue.record("Unexpected goal GET"); return authoritative },
                saveGoal: { _, _ in authoritative },
                fetchPreferences: { _ in
                    Issue.record("Unexpected preferences GET"); return DiaryPreferences(enabledSlots: [.breakfast])
                },
                updatePreferences: { _, prefs in prefs },
            )
        }
    }

    private func receiveGoal(
        _ store: TestStore<SettingsTab.State, SettingsTab.Action>, id: StackElementID,
        _ action: GoalSettings.Action, update: ((inout SettingsTab.State) -> Void)? = nil,
    ) async {
        let matches: (SettingsTab.Action) -> Bool = {
            if case let .goalEditor(owner, actual) = $0 {
                return store.state.path[id: id, case: \.goals]?.id == owner && actual == action
            }
            guard case let .path(.element(actualID, .goals(actual))) = $0 else { return false }
            return actualID == id && actual == action
        }
        if let update {
            await store.receive(matches) { update(&$0) }
        } else {
            await store.receive(matches)
        }
    }

    private func receiveSlots(
        _ store: TestStore<SettingsTab.State, SettingsTab.Action>, id: StackElementID,
        _ action: MealSlotSettings.Action, update: ((inout SettingsTab.State) -> Void)? = nil,
    ) async {
        let matches: (SettingsTab.Action) -> Bool = {
            if case let .mealSlotEditor(owner, actual) = $0 {
                return store.state.path[id: id, case: \.mealSlots]?.id == owner && actual == action
            }
            guard case let .path(.element(actualID, .mealSlots(actual))) = $0 else { return false }
            return actualID == id && actual == action
        }
        if let update {
            await store.receive(matches) { update(&$0) }
        } else {
            await store.receive(matches)
        }
    }

    private func editGoals(_ store: TestStore<SettingsTab.State, SettingsTab.Action>, id: StackElementID) async {
        await store.send(.path(.element(id: id, action: .goals(.goalFieldChanged(.calories, "2275"))))) {
            $0.path[id: id, case: \.goals]?.goalTexts.calories = "2275"
            $0.path[id: id, case: \.goals]?.goalTexts.carbs = "261.25"
            $0.path[id: id, case: \.goals]?.goalSave = .idle
        }
        await store.send(.path(.element(id: id, action: .goals(.goalFieldChanged(.fat, "75"))))) {
            $0.path[id: id, case: \.goals]?.goalTexts.fat = "75"
            $0.path[id: id, case: \.goals]?.goalTexts.carbs = "250"
        }
    }

    @Test func accountSettingsEntryIsIdempotentAndPopClearsClipboardReceipt() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 9)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        let store = makeStore()
        store.dependencies.apiKeyClient.clearSecret = { receipt in cleared.withValue { $0.append(receipt) } }

        await store.send(.openAPIKeys) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: self.now)))
        }
        await store.send(.openAPIKeys)
        #expect(store.state.path.count == 1)
        await store.send(.path(.popFrom(id: 0))) { $0.path[id: 0] = nil }

        var account = SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: now)
        account.clipboardReceipt = receipt
        await store.send(.path(.push(id: 1, state: .accountSettings(account)))) {
            $0.path[id: 1] = .accountSettings(account)
        }
        #expect(store.state.apiKeysClipboardReceipt == receipt)
        await store.send(.path(.popFrom(id: 1))) { $0.path[id: 1] = nil }
        #expect(cleared.value == [receipt])
        #expect(store.state.apiKeysClipboardReceipt == nil)

        await store.send(.openAPIKeys) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: self.now)))
        }
        await store.send(.path(.element(id: 2, action: .accountSettings(.delegate(.sessionExpired(generation: 7))))))
        await store.receive(\.delegate, .sessionExpired)
    }

    @Test func saveOutcomesCommitOnceOrKeepEditorOpen() async throws {
        enum Outcome: CaseIterable, Sendable {
            case confirmed
            case rejected
            case readFailed
        }

        for destination in [SettingsDestination.goals, .mealSlots] {
            for outcome in Outcome.allCases {
                var initial = root()
                initial.path.append(destination == .goals ? .goals(goals()) : .mealSlots(slots()))
                let id = try #require(initial.path.ids.last)
                let store = makeStore(initial)
                let writes = LockIsolated(0)

                if destination == .goals {
                    let authoritative = snapshot(saved: true)
                    await editGoals(store, id: id)
                    let child = try #require(store.state.path[id: id, case: \.goals])
                    let pending = try GoalSettings.GoalReconciliation(
                        context: child.requestContext,
                        attempted: #require(authoritative.exactTargets),
                        previous: snapshot(),
                        requestedDate: today,
                    )
                    store.dependencies.diarySettingsClient.saveGoal = { _, _ in
                        writes.withValue { $0 += 1 }
                        if outcome == .rejected {
                            throw DiarySettingsServiceError.rejected("rejected")
                        }
                        throw DiarySettingsServiceError.server("timeout")
                    }
                    store.dependencies.diarySettingsClient.fetchGoal = { _, _ in
                        if outcome == .readFailed {
                            throw DiarySettingsServiceError.server("offline")
                        }
                        return authoritative
                    }
                    await store.send(.path(.element(id: id, action: .goals(.saveGoals)))) {
                        $0.path[id: id, case: \.goals]?.goalSave = .saving
                    }
                    await receiveGoal(store, id: id, .goalSaveReceived(
                        context: child.requestContext, token: 0,
                        result: .failure(outcome == .rejected ? .rejected("rejected") : .ambiguous("timeout")),
                    )) {
                        $0.path[id: id, case: \.goals]?.goalSave = outcome == .rejected
                            ? .failed("rejected") : .reconciling("timeout", pending)
                    }
                    if outcome != .rejected {
                        await receiveGoal(store, id: id, .goalReconcileReceived(
                            context: child.requestContext, token: 0,
                            result: outcome == .readFailed
                                ? .failure(.ambiguous("offline")) : .success(authoritative),
                        )) {
                            if outcome == .readFailed {
                                $0.path[id: id, case: \.goals]?.goalSave = .needsReconciliation(
                                    String(localized: "settings.goals.error.reconcileFailed"), pending,
                                )
                            } else {
                                guard var saved = $0.path[id: id, case: \.goals] else {
                                    Issue.record("Expected the goals page to be open")
                                    return
                                }
                                self.apply(authoritative, to: &saved)
                                saved.goalSave = .savedPendingDelivery
                                $0.path[id: id] = .goals(saved)
                            }
                        }
                    }
                    if outcome == .confirmed {
                        let target = CalCoStoreMapping.diaryGoal(from: authoritative)
                        await receiveGoal(store, id: id, .delegate(.goalSaved(
                            settingsID: child.id, generation: 7, targets: target, effectiveDate: today,
                        ))) {
                            $0.path[id: id] = nil
                            $0.savedNotice = .goals
                        }
                        await store.receive(\.delegate, .goalSaved(targets: target, effectiveDate: today))
                    }
                } else {
                    await store.send(.path(.element(id: id, action: .mealSlots(.toggleSlot(.snack, false))))) {
                        $0.path[id: id, case: \.mealSlots]?.selectedSlots.remove(.snack)
                    }
                    let child = try #require(store.state.path[id: id, case: \.mealSlots])
                    let selected = DiaryPreferences(enabledSlots: child.selectedSlots)
                    let original = DiaryPreferences(enabledSlots: Set(MealSlot.allCases))
                    let pending = MealSlotSettings.PreferencesReconciliation(
                        context: child.requestContext, requested: selected, previous: original,
                    )
                    store.dependencies.diarySettingsClient.updatePreferences = { _, _ in
                        writes.withValue { $0 += 1 }
                        if outcome == .rejected {
                            throw DiarySettingsServiceError.rejected("rejected")
                        }
                        throw DiarySettingsServiceError.server("timeout")
                    }
                    store.dependencies.diarySettingsClient.fetchPreferences = { _ in
                        if outcome == .readFailed {
                            throw DiarySettingsServiceError.server("offline")
                        }
                        return selected
                    }
                    await store.send(.path(.element(id: id, action: .mealSlots(.savePreferences)))) {
                        $0.path[id: id, case: \.mealSlots]?.prefsSave = .saving
                    }
                    await receiveSlots(store, id: id, .prefsSaveReceived(
                        context: child.requestContext, token: 0,
                        result: .failure(outcome == .rejected ? .rejected("rejected") : .ambiguous("timeout")),
                    )) {
                        $0.path[id: id, case: \.mealSlots]?.prefsSave = outcome == .rejected
                            ? .failed("rejected") : .reconciling("timeout", pending)
                    }
                    if outcome != .rejected {
                        await receiveSlots(store, id: id, .prefsReconcileReceived(
                            context: child.requestContext, token: 0,
                            result: outcome == .readFailed
                                ? .failure(.ambiguous("offline")) : .success(selected),
                        )) {
                            if outcome == .readFailed {
                                $0.path[id: id, case: \.mealSlots]?.prefsSave = .needsReconciliation(
                                    String(localized: "settings.slots.error.reconcileFailed"), pending,
                                )
                            } else {
                                $0.path[id: id, case: \.mealSlots]?.prefsPhase = .loaded(selected)
                                $0.path[id: id, case: \.mealSlots]?.prefsSave = .savedPendingDelivery
                            }
                        }
                    }
                    if outcome == .confirmed {
                        let prefs = CalCoStoreMapping.diaryPrefs(from: selected)
                        await receiveSlots(store, id: id, .delegate(.preferencesSaved(
                            settingsID: child.id, generation: 7, prefs: prefs,
                        ))) {
                            $0.path[id: id] = nil
                            $0.savedNotice = .mealSlots
                        }
                        await store.receive(\.delegate, .preferencesSaved(prefs))
                    }
                }

                #expect(store.state.path.count == (outcome == .confirmed ? 0 : 1))
                #expect(store.state.savedNotice == (outcome == .confirmed ? destination : nil))
                #expect(writes.value == 1)
            }
        }
    }

    @Test func staleSavedDelegatesRejectWrongOwnerGenerationAndElement() async {
        // A queued old delegate can reach a live replacement element. Never send
        // actions to a removed stack ID: the replacement has its own live ID.
        let target = CalCoStoreMapping.diaryGoal(from: snapshot(saved: true))
        let prefs = DiaryPrefs(enabledSlots: [.breakfast])
        for destination in [SettingsDestination.goals, .mealSlots] {
            var state = root()
            state.path.append(.goals(goals(UUID(90))))
            state.path.append(.mealSlots(slots(UUID(91))))
            let store = makeStore(state)
            let goalID = state.path.ids[0]
            let slotsID = state.path.ids[1]
            if destination == .goals {
                for (id, owner, generation) in [(goalID, UUID(20), UInt64(7)), (goalID, UUID(90), 8),
                                                (slotsID, UUID(90), 7)]
                {
                    await store.send(.path(.element(id: id, action: .goals(.delegate(
                        .goalSaved(
                            settingsID: owner,
                            generation: generation,
                            targets: target,
                            effectiveDate: today,
                        ),
                    )))))
                }
                await store.send(.path(.element(id: goalID, action: .goals(.delegate(.goalSaved(
                    settingsID: UUID(90), generation: 7, targets: target, effectiveDate: today,
                )))))) {
                    $0.path[id: goalID] = nil
                    $0.savedNotice = .goals
                }
                await store.receive(\.delegate, .goalSaved(targets: target, effectiveDate: today))
                #expect(store.state.path[id: slotsID] == state.path[id: slotsID])
            } else {
                for (owner, generation) in [(UUID(21), UInt64(7)), (UUID(91), 8)] {
                    await store.send(.path(.element(id: slotsID, action: .mealSlots(.delegate(.preferencesSaved(
                        settingsID: owner, generation: generation, prefs: prefs,
                    ))))))
                }
                await store.send(.path(.element(id: goalID, action: .mealSlots(.delegate(.preferencesSaved(
                    settingsID: UUID(91), generation: 7, prefs: prefs,
                ))))))
                await store.send(.path(.element(id: slotsID, action: .mealSlots(.delegate(.preferencesSaved(
                    settingsID: UUID(91), generation: 7, prefs: prefs,
                )))))) {
                    $0.path[id: slotsID] = nil
                    $0.savedNotice = .mealSlots
                }
                await store.receive(\.delegate, .preferencesSaved(prefs))
                #expect(store.state.path[id: goalID] == state.path[id: goalID])
            }
        }
    }

    @Test func routingReplacesCleanPathAndPreservesProtectedDrafts() async throws {
        var clean = root()
        clean.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7)))
        clean.path.append(.goals(goals()))
        clean.savedNotice = .goals
        let cleanStore = makeStore(clean)
        for (index, destination) in [SettingsDestination.goals, .mealSlots, .goals].enumerated() {
            await cleanStore.send(.open(destination)) {
                $0.path = StackState()
                $0.savedNotice = nil
                if destination == .goals {
                    $0.path.append(.goals(GoalSettings.State(
                        accountID: "acct-1", today: self.today, sessionGeneration: 7, id: UUID(index),
                    )))
                } else {
                    $0.path.append(.mealSlots(MealSlotSettings.State(
                        accountID: "acct-1", sessionGeneration: 7, id: UUID(index),
                    )))
                }
            }
            #expect(cleanStore.state.path.count == 1)
        }

        var initial = root()
        initial.path.append(.goals(goals()))
        initial.path.append(.mealSlots(slots()))
        initial.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7)))
        let firstID = initial.path.ids[0]
        let secondID = initial.path.ids[1]
        let thirdID = initial.path.ids[2]
        let store = makeStore(initial)
        await store.send(.path(.element(id: firstID, action: .goals(.goalFieldChanged(.fat, "75"))))) {
            $0.path[id: firstID, case: \.goals]?.goalTexts.fat = "75"
            $0.path[id: firstID, case: \.goals]?.goalTexts.carbs = "238.75"
        }
        await store.send(.path(.element(id: secondID, action: .mealSlots(.toggleSlot(.snack, false))))) {
            $0.path[id: secondID, case: \.mealSlots]?.selectedSlots.remove(.snack)
        }
        let goal = try #require(store.state.path[id: firstID, case: \.goals])
        let slot = try #require(store.state.path[id: secondID, case: \.mealSlots])
        await store.send(.open(.goals)) {
            $0.path[id: thirdID] = nil
            $0.path[id: firstID] = nil
            $0.path.append(.goals(goal))
        }
        #expect(store.state.path.count == 2)
        let upper = try #require(store.state.path.ids.last)
        await store.send(.open(.goals))
        await store.send(.path(.popFrom(id: upper)))
        await store.send(.path(.element(id: upper, action: .goals(.delegate(.close(settingsID: UUID(99)))))))
        await store.send(.path(.element(id: upper, action: .goals(.delegate(.close(settingsID: UUID(20))))))) {
            $0.path[id: upper] = nil
        }
        #expect(store.state.path.count == 1)
        #expect(store.state.path.last == .mealSlots(slot))
    }

    @Test func editorSessionExpiryForwardsOnlyMatchingIdentity() async {
        for destination in [SettingsDestination.goals, .mealSlots] {
            var state = root()
            let goal = GoalSettings.State(accountID: "acct-1", today: today, sessionGeneration: 7, id: UUID(20))
            let slot = MealSlotSettings.State(accountID: "acct-1", sessionGeneration: 7, id: UUID(21))
            state.path.append(destination == .goals ? .goals(goal) : .mealSlots(slot))
            let firstID = state.path.ids[0]
            let store = makeStore(state)
            for (owner, generation) in [(UUID(99), UInt64(7)), (destination == .goals ? goal.id : slot.id, 8)] {
                let action: SettingsTab.Path.Action = destination == .goals
                    ? .goals(.delegate(.sessionExpired(settingsID: owner, generation: generation)))
                    : .mealSlots(.delegate(.sessionExpired(settingsID: owner, generation: generation)))
                await store.send(.path(.element(id: firstID, action: action)))
            }
            let message = String(localized: "diary.error.sessionExpired")
            if destination == .goals {
                store.dependencies.diarySettingsClient
                    .fetchGoal = { _, _ in throw DiarySettingsServiceError.unauthorized }
                await store.send(.path(.element(id: firstID, action: .goals(.task))))
                await receiveGoal(store, id: firstID, .load) {
                    $0.path[id: firstID, case: \.goals]?.goalPhase = .loading
                    $0.path[id: firstID, case: \.goals]?.goalLoadToken = 1
                }
                await receiveGoal(store, id: firstID, .goalReceived(context: goal.requestContext, token: 1, date: today,
                                                                    result: .failure(.unauthorized)))
                {
                    $0.path[id: firstID, case: \.goals]?.goalPhase = .failed(message, pose: .signedOut)
                    $0.path[id: firstID, case: \.goals]?.lifecycle = .expired
                }
                await receiveGoal(store, id: firstID, .delegate(.sessionExpired(settingsID: goal.id, generation: 7)))
            } else {
                store.dependencies.diarySettingsClient
                    .fetchPreferences = { _ in throw DiarySettingsServiceError.unauthorized }
                await store.send(.path(.element(id: firstID, action: .mealSlots(.task))))
                await receiveSlots(store, id: firstID, .load) {
                    $0.path[id: firstID, case: \.mealSlots]?.prefsPhase = .loading
                    $0.path[id: firstID, case: \.mealSlots]?.prefsLoadToken = 1
                }
                await receiveSlots(store, id: firstID, .prefsReceived(context: slot.requestContext, token: 1,
                                                                      result: .failure(.unauthorized)))
                {
                    $0.path[id: firstID, case: \.mealSlots]?.prefsPhase = .failed(message, pose: .signedOut)
                    $0.path[id: firstID, case: \.mealSlots]?.lifecycle = .expired
                }
                await receiveSlots(store, id: firstID, .delegate(.sessionExpired(settingsID: slot.id, generation: 7)))
            }
            await store.receive(\.delegate, .sessionExpired)
        }
    }

    @Test func shortcutOpenClosesMealSlotsAndForwardsDayOnlyToGoals() async {
        let store = makeStore()
        await store.send(.openGoals) {
            $0.path.append(.goals(GoalSettings.State(
                accountID: "acct-1", today: self.today, sessionGeneration: 7, id: UUID(0),
            )))
        }
        await store.send(.openMealSlots) {
            $0.path.append(.mealSlots(MealSlotSettings.State(
                accountID: "acct-1", sessionGeneration: 7, id: UUID(1),
            )))
        }
        let goalID = store.state.path.ids[0]
        let slotsID = store.state.path.ids[1]

        let nextDay = today.addingDays(1)
        let slotsBefore = store.state.path[id: slotsID]
        await store.send(.todayChanged(nextDay)) { $0.today = nextDay }
        await receiveGoal(store, id: goalID, .todayChanged(nextDay)) {
            $0.path[id: goalID, case: \.goals]?.today = nextDay
        }
        #expect(store.state.path[id: slotsID] == slotsBefore, "Slot editors do not follow the diary day")

        await store.send(.path(.element(id: slotsID, action: .mealSlots(.delegate(.close(settingsID: UUID(99)))))))
        #expect(store.state.path[id: slotsID] != nil)
        await store.send(.path(.element(id: slotsID, action: .mealSlots(.delegate(.close(settingsID: UUID(1))))))) {
            $0.path[id: slotsID] = nil
        }
        #expect(store.state.path.count == 1)
        #expect(store.state.path[id: goalID] != nil)
    }

    @Test func removedEditorCancelsOwnedLoad() async throws {
        for destination in [SettingsDestination.goals, .mealSlots] {
            for shortcut in [false, true] {
                var initial = root()
                let goal = GoalSettings.State(accountID: "acct-1", today: today, sessionGeneration: 7, id: UUID(20))
                let slots = MealSlotSettings.State(accountID: "acct-1", sessionGeneration: 7, id: UUID(21))
                initial.path.append(destination == .goals ? .goals(goal) : .mealSlots(slots))
                let id = try #require(initial.path.ids.first)
                let gate = SettingsHeldRequest<Void>()
                let snapshot = snapshot()
                let prefs = DiaryPreferences(enabledSlots: [.breakfast])
                let store = makeStore(initial)
                store.dependencies.diarySettingsClient.fetchGoal = { _, _ in try await gate.hold(); return snapshot }
                store.dependencies.diarySettingsClient.fetchPreferences = { _ in try await gate.hold(); return prefs }
                if destination == .goals {
                    await store.send(.path(.element(id: id, action: .goals(.task))))
                    await receiveGoal(store, id: id, .load) {
                        $0.path[id: id, case: \.goals]?.goalPhase = .loading
                        $0.path[id: id, case: \.goals]?.goalLoadToken = 1
                    }
                } else {
                    await store.send(.path(.element(id: id, action: .mealSlots(.task))))
                    await receiveSlots(store, id: id, .load) {
                        $0.path[id: id, case: \.mealSlots]?.prefsPhase = .loading
                        $0.path[id: id, case: \.mealSlots]?.prefsLoadToken = 1
                    }
                }
                await gate.waitForEntry()
                if shortcut {
                    let opposite: SettingsDestination = destination == .goals ? .mealSlots : .goals
                    await store.send(.open(opposite)) {
                        $0.path[id: id] = nil
                        if opposite == .goals {
                            $0.path.append(.goals(GoalSettings.State(
                                accountID: "acct-1",
                                today: self.today,
                                sessionGeneration: 7,
                                id: UUID(0),
                            )))
                        } else {
                            $0.path.append(.mealSlots(MealSlotSettings.State(
                                accountID: "acct-1",
                                sessionGeneration: 7,
                                id: UUID(0),
                            )))
                        }
                    }
                } else {
                    await store.send(.path(.popFrom(id: id))) { $0.path[id: id] = nil }
                }
                await gate.waitForCancellation()
                await store.finish()
            }
        }
    }
}

actor SettingsHeldRequest<Value: Sendable> {
    private var entered = false
    private var cancelled = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var cancelWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Value, Error>?

    func hold() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                entered = true
                entryWaiter?.resume()
                entryWaiter = nil
                if cancelled {
                    self.continuation = nil
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func waitForEntry() async {
        if entered {
            return
        }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func waitForCancellation() async {
        if cancelled {
            return
        }
        await withCheckedContinuation { cancelWaiter = $0 }
    }

    func wasCancelled() -> Bool {
        cancelled
    }

    private func cancel() {
        cancelled = true
        continuation?.resume(throwing: CancellationError())
        continuation = nil
        cancelWaiter?.resume()
        cancelWaiter = nil
    }
}
