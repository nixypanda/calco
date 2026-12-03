@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class SettingsTabTests: XCTestCase {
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
                fetchGoal: { _, _ in XCTFail("Unexpected goal GET"); return authoritative },
                saveGoal: { _, _ in authoritative },
                fetchPreferences: { _ in
                    XCTFail("Unexpected preferences GET"); return DiaryPreferences(enabledSlots: [.breakfast])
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
            $0.path[id: id, case: \.goals]?.goalSave = .idle
        }
        await store.send(.path(.element(id: id, action: .goals(.goalFieldChanged(.fat, "75"))))) {
            $0.path[id: id, case: \.goals]?.goalTexts.fat = "75"
        }
    }

    private func saveGoals(_ store: TestStore<SettingsTab.State, SettingsTab.Action>, id: StackElementID) async {
        let child = store.state.path[id: id, case: \.goals]!
        let authoritative = snapshot(saved: true)
        await store.send(.path(.element(id: id, action: .goals(.saveGoals)))) {
            $0.path[id: id, case: \.goals]?.goalSave = .saving
        }
        await receiveGoal(store, id: id, .goalSaveReceived(context: child.requestContext,
                                                           token: child.goalLoadToken,
                                                           result: .success(authoritative)))
        {
            var saved = $0.path[id: id, case: \.goals]!
            self.apply(authoritative, to: &saved)
            saved.goalSave = .savedPendingDelivery
            $0.path[id: id] = .goals(saved)
        }
        await receiveGoalSaved(store, id: id, child: child)
    }

    private func receiveGoalSaved(
        _ store: TestStore<SettingsTab.State, SettingsTab.Action>, id: StackElementID, child: GoalSettings.State,
    ) async {
        let target = CalCoStoreMapping.diaryGoal(from: snapshot(saved: true))
        await receiveGoal(store, id: id, .delegate(.goalSaved(settingsID: child.id, generation: 7,
                                                              targets: target, effectiveDate: today)))
        {
            $0.path[id: id] = nil
            $0.savedNotice = .goals
        }
        await store.receive(\.delegate, .goalSaved(targets: target, effectiveDate: today))
    }

    private func saveSlots(_ store: TestStore<SettingsTab.State, SettingsTab.Action>, id: StackElementID) async {
        let child = store.state.path[id: id, case: \.mealSlots]!
        let authoritative = DiaryPreferences(enabledSlots: child.selectedSlots)
        await store.send(.path(.element(id: id, action: .mealSlots(.savePreferences)))) {
            $0.path[id: id, case: \.mealSlots]?.prefsSave = .saving
        }
        await receiveSlots(store, id: id, .prefsSaveReceived(context: child.requestContext,
                                                             token: child.prefsLoadToken,
                                                             result: .success(authoritative)))
        {
            $0.path[id: id, case: \.mealSlots]?.prefsPhase = .loaded(authoritative)
            $0.path[id: id, case: \.mealSlots]?.prefsSave = .savedPendingDelivery
        }
        let prefs = CalCoStoreMapping.diaryPrefs(from: authoritative)
        await receiveSlots(
            store,
            id: id,
            .delegate(.preferencesSaved(settingsID: child.id, generation: 7, prefs: prefs)),
        ) {
            $0.path[id: id] = nil
            $0.savedNotice = .mealSlots
        }
        await store.receive(\.delegate, .preferencesSaved(prefs))
    }

    private func moveProtectedEditor(
        _ store: TestStore<SettingsRoutingHarness.State, SettingsRoutingHarness.Action>,
        destination: SettingsDestination, id: StackElementID,
    ) async -> StackElementID {
        let opposite: SettingsDestination = destination == .goals ? .mealSlots : .goals
        await store.send(.feature(opposite == .goals ? .openGoals : .openMealSlots)) {
            if opposite == .goals {
                $0.feature.path.append(.goals(GoalSettings.State(
                    accountID: "acct-1", today: self.today, sessionGeneration: 7, id: UUID(0),
                )))
            } else {
                $0.feature.path.append(.mealSlots(MealSlotSettings.State(
                    accountID: "acct-1", sessionGeneration: 7, id: UUID(0),
                )))
            }
        }
        let siblingID = store.state.feature.path.ids.last!
        if opposite == .goals {
            await store.send(.feature(.path(.element(id: siblingID, action: .goals(.task)))))
            await store.receive {
                guard case .feature(.goalEditor(_, .load)) = $0 else { return false }
                return true
            } assert: {
                $0.feature.path[id: siblingID, case: \.goals]?.goalPhase = .loading
                $0.feature.path[id: siblingID, case: \.goals]?.goalLoadToken = 1
            }
            await store.receive {
                guard case .feature(.goalEditor(_, .goalReceived)) = $0 else { return false }
                return true
            } assert: {
                var loaded = $0.feature.path[id: siblingID, case: \.goals]!
                self.apply(self.snapshot(saved: true), to: &loaded)
                $0.feature.path[id: siblingID] = .goals(loaded)
            }
            await store.send(.feature(.path(.element(id: siblingID, action: .goals(.goalFieldChanged(.fat, "1")))))) {
                $0.feature.path[id: siblingID, case: \.goals]?.goalTexts.fat = "1"
            }
        } else {
            let prefs = DiaryPreferences(enabledSlots: Set(MealSlot.allCases).subtracting([.snack]))
            await store.send(.feature(.path(.element(id: siblingID, action: .mealSlots(.task)))))
            await store.receive {
                guard case .feature(.mealSlotEditor(_, .load)) = $0 else { return false }
                return true
            } assert: {
                $0.feature.path[id: siblingID, case: \.mealSlots]?.prefsPhase = .loading
                $0.feature.path[id: siblingID, case: \.mealSlots]?.prefsLoadToken = 1
            }
            await store.receive {
                guard case .feature(.mealSlotEditor(_, .prefsReceived)) = $0 else { return false }
                return true
            } assert: {
                $0.feature.path[id: siblingID, case: \.mealSlots]?.prefsPhase = .loaded(prefs)
                $0.feature.path[id: siblingID, case: \.mealSlots]?.selectedSlots = prefs.enabledSlots
            }
            await store.send(.feature(.path(.element(
                id: siblingID,
                action: .mealSlots(.toggleSlot(.breakfast, false)),
            )))) {
                $0.feature.path[id: siblingID, case: \.mealSlots]?.selectedSlots.remove(.breakfast)
            }
        }
        let protected = store.state.feature.path[id: id]!
        await store.send(.open(destination)) {
            $0.feature.path[id: id] = nil
            $0.feature.path.append(protected)
        }
        return store.state.feature.path.ids.last!
    }

    func testAPIKeysRootEntryPushesAccountSettingsOnce() async {
        let store = makeStore()
        await store.send(.openAPIKeys) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: self.now)))
        }
        await store.send(.openAPIKeys)
        XCTAssertEqual(store.state.path.count, 1)
    }

    func testOpeningAccountSettingsAndPoppingClearsOwnedClipboardReceipt() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 9)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        let store = makeStore()
        store.dependencies.apiKeyClient.clearSecret = { receipt in cleared.withValue { $0.append(receipt) } }
        await store.send(.openAPIKeys) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: self.now)))
        }
        await store.send(.path(.popFrom(id: 0))) { $0.path[id: 0] = nil }
        var account = SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: now)
        account.clipboardReceipt = receipt
        await store.send(.path(.push(id: 1, state: .accountSettings(account)))) {
            $0.path[id: 1] = .accountSettings(account)
        }
        XCTAssertEqual(store.state.apiKeysClipboardReceipt, receipt)
        await store.send(.path(.popFrom(id: 1))) { $0.path[id: 1] = nil }
        XCTAssertEqual(cleared.value, [receipt])
        XCTAssertNil(store.state.apiKeysClipboardReceipt)
    }

    func testSettingsTodayChangeIsForwardedToChild() async throws {
        var state = root()
        state.path.append(.goals(goals()))
        state.path.append(.mealSlots(slots()))
        state.path.append(.goals(goals(UUID(22))))
        let store = makeStore(state)
        let nextDay = today.addingDays(1)
        await store.send(.todayChanged(nextDay)) { $0.today = nextDay }
        for id: StackElementID in [0, 2] {
            await receiveGoal(store, id: id, .todayChanged(nextDay)) {
                $0.path[id: id, case: \.goals]?.today = nextDay
            }
        }
        let previous = store.state.path[id: 1, case: \.mealSlots]
        await store.send(.openGoals) {
            $0.path.append(.goals(GoalSettings.State(accountID: "acct-1", today: nextDay,
                                                     sessionGeneration: 7, id: UUID(0))))
        }
        let fresh = try XCTUnwrap(store.state.path[id: 3, case: \.goals])
        let goal = snapshot(date: nextDay)
        store.dependencies.diarySettingsClient.fetchGoal = { context, date in
            XCTAssertEqual(context, fresh.requestContext)
            XCTAssertEqual(date, nextDay)
            return goal
        }
        await store.send(.path(.element(id: 3, action: .goals(.task))))
        await receiveGoal(store, id: 3, .load) {
            $0.path[id: 3, case: \.goals]?.goalPhase = .loading
            $0.path[id: 3, case: \.goals]?.goalLoadToken = 1
        }
        await receiveGoal(store, id: 3, .goalReceived(context: fresh.requestContext, token: 1,
                                                      date: nextDay, result: .success(goal)))
        {
            var loaded = $0.path[id: 3, case: \.goals]!
            self.apply(goal, to: &loaded)
            $0.path[id: 3] = .goals(loaded)
        }
        XCTAssertEqual(store.state.path[id: 1, case: \.mealSlots], previous)
    }

    func testGoalAndPreferencesSaveDelegateForWriteback() async throws {
        var state = root()
        state.path.append(.mealSlots(slots()))
        state.path.append(.goals(goals()))
        let store = makeStore(state)
        await editGoals(store, id: 1)
        await saveGoals(store, id: 1)
        XCTAssertEqual(store.state.path.count, 1)
        await store.send(.openMealSlots) {
            $0.savedNotice = nil
            $0.path.append(.mealSlots(MealSlotSettings.State(accountID: "acct-1", sessionGeneration: 7, id: UUID(0))))
        }
        let fresh = try XCTUnwrap(store.state.path.ids.last)
        let child = try XCTUnwrap(store.state.path[id: fresh, case: \.mealSlots])
        let prefs = DiaryPreferences(enabledSlots: Set(MealSlot.allCases))
        store.dependencies.diarySettingsClient.fetchPreferences = { _ in prefs }
        await store.send(.path(.element(id: fresh, action: .mealSlots(.task))))
        await receiveSlots(store, id: fresh, .load) {
            $0.path[id: fresh, case: \.mealSlots]?.prefsPhase = .loading
            $0.path[id: fresh, case: \.mealSlots]?.prefsLoadToken = 1
        }
        await receiveSlots(
            store,
            id: fresh,
            .prefsReceived(context: child.requestContext, token: 1, result: .success(prefs)),
        ) {
            $0.path[id: fresh, case: \.mealSlots]?.prefsPhase = .loaded(prefs)
            $0.path[id: fresh, case: \.mealSlots]?.selectedSlots = prefs.enabledSlots
        }
        await store.send(.path(.element(id: fresh, action: .mealSlots(.toggleSlot(.snack, false))))) {
            $0.path[id: fresh, case: \.mealSlots]?.selectedSlots.remove(.snack)
        }
        await saveSlots(store, id: fresh)
        XCTAssertEqual(store.state.path.count, 1)
    }

    func testAccountSettingsExpiryBubblesToSettingsTabDelegate() async {
        let store = makeStore()
        await store.send(.openAPIKeys) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: self.now)))
        }
        await store.send(.path(.element(id: 0, action: .accountSettings(.delegate(.sessionExpired(generation: 7))))))
        await store.receive(\.delegate, .sessionExpired)
    }

    func testCloseTappedEmitsCloseAndPopsOnlyMatchingEditor() async {
        for destination in [SettingsDestination.goals, .mealSlots] {
            var state = root()
            state.path.append(.goals(goals(UUID(98))))
            state.path.append(destination == .goals ? .goals(goals()) : .mealSlots(slots()))
            let firstID = state.path.ids[0]
            let secondID = state.path.ids[1]
            let ancestor = state.path[id: firstID]
            let store = makeStore(state)
            if destination == .goals {
                await editGoals(store, id: secondID)
                await store.send(.path(.element(id: secondID, action: .goals(.delegate(.close(settingsID: UUID(99)))))))
                await store.send(.path(.element(id: secondID, action: .goals(.closeTapped))))
                await receiveGoal(store, id: secondID, .delegate(.close(settingsID: UUID(20)))) {
                    $0.path[id: secondID] = nil
                }
            } else {
                await store.send(.path(.element(id: secondID, action: .mealSlots(.toggleSlot(.snack, false))))) {
                    $0.path[id: secondID, case: \.mealSlots]?.selectedSlots.remove(.snack)
                }
                await store.send(.path(.element(
                    id: secondID,
                    action: .mealSlots(.delegate(.close(settingsID: UUID(99)))),
                )))
                await store.send(.path(.element(id: secondID, action: .mealSlots(.closeTapped))))
                await receiveSlots(store, id: secondID, .delegate(.close(settingsID: UUID(21)))) {
                    $0.path[id: secondID] = nil
                }
            }
            XCTAssertEqual(store.state.path[id: firstID], ancestor)
            XCTAssertNil(store.state.savedNotice)
        }
    }

    func testReconciliationConfirmedSavePopsMatchingEditor() async throws {
        for destination in [SettingsDestination.goals, .mealSlots] {
            var state = root()
            state.path.append(.goals(goals(UUID(98))))
            state.path.append(destination == .goals ? .goals(goals()) : .mealSlots(slots()))
            let firstID = state.path.ids[0]
            let secondID = state.path.ids[1]
            let ancestor = state.path[id: firstID]
            let store = makeStore(state)
            let writes = LockIsolated(0)
            let reads = LockIsolated(0)
            if destination == .goals {
                let authoritative = snapshot(saved: true)
                store.dependencies.diarySettingsClient.saveGoal = { _, _ in
                    writes.withValue { $0 += 1 }
                    throw DiarySettingsServiceError.server("timeout")
                }
                store.dependencies.diarySettingsClient.fetchGoal = { _, _ in
                    reads.withValue { $0 += 1 }
                    return authoritative
                }
                await editGoals(store, id: secondID)
                let child = try XCTUnwrap(store.state.path[id: secondID, case: \.goals])
                let pending = try GoalSettings.GoalReconciliation(
                    context: child.requestContext, attempted: XCTUnwrap(authoritative.exactTargets),
                    previous: snapshot(), requestedDate: today,
                )
                await store.send(.path(.element(id: secondID, action: .goals(.saveGoals)))) {
                    $0.path[id: secondID, case: \.goals]?.goalSave = .saving
                }
                await receiveGoal(store, id: secondID, .goalSaveReceived(context: child.requestContext, token: 0,
                                                                         result: .failure(.ambiguous("timeout"))))
                {
                    $0.path[id: secondID, case: \.goals]?.goalSave = .reconciling("timeout", pending)
                }
                await receiveGoal(store, id: secondID, .goalReconcileReceived(context: child.requestContext, token: 0,
                                                                              result: .success(authoritative)))
                {
                    var saved = $0.path[id: secondID, case: \.goals]!
                    self.apply(authoritative, to: &saved)
                    saved.goalSave = .savedPendingDelivery
                    $0.path[id: secondID] = .goals(saved)
                }
                await receiveGoalSaved(store, id: secondID, child: child)
            } else {
                await store.send(.path(.element(id: secondID, action: .mealSlots(.toggleSlot(.snack, false))))) {
                    $0.path[id: secondID, case: \.mealSlots]?.selectedSlots.remove(.snack)
                }
                let child = try XCTUnwrap(store.state.path[id: secondID, case: \.mealSlots])
                let authoritative = DiaryPreferences(enabledSlots: child.selectedSlots)
                let pending = MealSlotSettings.PreferencesReconciliation(
                    context: child.requestContext, requested: authoritative,
                    previous: DiaryPreferences(enabledSlots: Set(MealSlot.allCases)),
                )
                store.dependencies.diarySettingsClient.updatePreferences = { _, _ in
                    writes.withValue { $0 += 1 }
                    throw DiarySettingsServiceError.server("timeout")
                }
                store.dependencies.diarySettingsClient.fetchPreferences = { _ in
                    reads.withValue { $0 += 1 }
                    return authoritative
                }
                await store.send(.path(.element(id: secondID, action: .mealSlots(.savePreferences)))) {
                    $0.path[id: secondID, case: \.mealSlots]?.prefsSave = .saving
                }
                await receiveSlots(store, id: secondID, .prefsSaveReceived(context: child.requestContext, token: 0,
                                                                           result: .failure(.ambiguous("timeout"))))
                {
                    $0.path[id: secondID, case: \.mealSlots]?.prefsSave = .reconciling("timeout", pending)
                }
                await receiveSlots(store, id: secondID, .prefsReconcileReceived(context: child.requestContext, token: 0,
                                                                                result: .success(authoritative)))
                {
                    $0.path[id: secondID, case: \.mealSlots]?.prefsPhase = .loaded(authoritative)
                    $0.path[id: secondID, case: \.mealSlots]?.prefsSave = .savedPendingDelivery
                }
                let prefs = CalCoStoreMapping.diaryPrefs(from: authoritative)
                await receiveSlots(
                    store,
                    id: secondID,
                    .delegate(.preferencesSaved(settingsID: child.id, generation: 7, prefs: prefs)),
                ) {
                    $0.path[id: secondID] = nil
                    $0.savedNotice = .mealSlots
                }
                await store.receive(\.delegate, .preferencesSaved(prefs))
            }
            XCTAssertEqual(store.state.path[id: firstID], ancestor)
            XCTAssertEqual(writes.value, 1)
            XCTAssertEqual(reads.value, 1)
        }
    }

    func testSavedDelegatesRejectWrongOwnerGenerationAndElement() async {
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
                                                (slotsID, UUID(91), 7)]
                {
                    if id == slotsID {
                        await store.send(.path(.element(id: id, action: .goals(.delegate(
                            .goalSaved(
                                settingsID: UUID(90),
                                generation: generation,
                                targets: target,
                                effectiveDate: today,
                            ),
                        )))))
                    } else {
                        await store.send(.path(.element(id: id, action: .goals(.delegate(
                            .goalSaved(
                                settingsID: owner,
                                generation: generation,
                                targets: target,
                                effectiveDate: today,
                            ),
                        )))))
                    }
                }
                await store.send(.path(.element(id: goalID, action: .goals(.delegate(.goalSaved(
                    settingsID: UUID(90), generation: 7, targets: target, effectiveDate: today,
                )))))) {
                    $0.path[id: goalID] = nil
                    $0.savedNotice = .goals
                }
                await store.receive(\.delegate, .goalSaved(targets: target, effectiveDate: today))
                XCTAssertEqual(store.state.path[id: slotsID], state.path[id: slotsID])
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
                XCTAssertEqual(store.state.path[id: goalID], state.path[id: goalID])
            }
        }
    }

    func testOpenReplacesCleanPathWithFreshRequestedEditor() async {
        var initial = root()
        initial.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7)))
        initial.path.append(.goals(goals()))
        initial.savedNotice = .goals
        let store = TestStore(initialState: SettingsRoutingHarness.State(feature: initial)) {
            SettingsRoutingHarness()
        } withDependencies: { $0.uuid = .incrementing }
        for (index, destination) in [SettingsDestination.goals, .mealSlots, .goals].enumerated() {
            await store.send(.open(destination)) {
                $0.feature.path = StackState()
                $0.feature.savedNotice = nil
                if destination == .goals {
                    $0.feature.path.append(.goals(GoalSettings.State(
                        accountID: "acct-1", today: self.today, sessionGeneration: 7, id: UUID(index),
                    )))
                } else {
                    $0.feature.path.append(.mealSlots(MealSlotSettings.State(
                        accountID: "acct-1", sessionGeneration: 7, id: UUID(index),
                    )))
                }
            }
            XCTAssertEqual(store.state.feature.path.count, 1)
        }
    }

    func testOpenKeepsProtectedEditorsAndShowsRequestedDestination() async throws {
        // Two protected editors: requesting the lower one re-appends its exact
        // state, retaining the other draft rather than popping descendants.
        for destination in [SettingsDestination.goals, .mealSlots] {
            var initial = root()
            initial.path.append(.goals(goals()))
            initial.path.append(.mealSlots(slots()))
            initial.path.append(.accountSettings(SettingsApiKeys.State(accountID: "acct-1", generation: 7)))
            let firstID = initial.path.ids[0]
            let secondID = initial.path.ids[1]
            let thirdID = initial.path.ids[2]
            let store = TestStore(initialState: SettingsRoutingHarness.State(feature: initial)) {
                SettingsRoutingHarness()
            } withDependencies: { $0.uuid = .incrementing }
            await store.send(.feature(.path(.element(id: firstID, action: .goals(.goalFieldChanged(.fat, "75")))))) {
                $0.feature.path[id: firstID, case: \.goals]?.goalTexts.fat = "75"
            }
            await store.send(.feature(.path(.element(id: secondID, action: .mealSlots(.toggleSlot(.snack, false)))))) {
                $0.feature.path[id: secondID, case: \.mealSlots]?.selectedSlots.remove(.snack)
            }
            let goal = try XCTUnwrap(store.state.feature.path[id: firstID, case: \.goals])
            let slot = try XCTUnwrap(store.state.feature.path[id: secondID, case: \.mealSlots])
            await store.send(.open(destination)) {
                $0.feature.path[id: thirdID] = nil
                if destination == .goals {
                    $0.feature.path[id: firstID] = nil
                    $0.feature.path.append(.goals(goal))
                }
            }
            XCTAssertEqual(store.state.feature.path.count, 2)
            let upper = try XCTUnwrap(store.state.feature.path.ids.last)
            await store.send(.open(destination))
            await store.send(.feature(.path(.popFrom(id: upper))))
            let close: SettingsTab.Path.Action = destination == .goals
                ? .goals(.closeTapped) : .mealSlots(.closeTapped)
            await store.send(.feature(.path(.element(id: upper, action: close))))
            await store.receive {
                switch $0 {
                case .feature(.goalEditor(_, .delegate(.close))), .feature(.mealSlotEditor(_, .delegate(.close))): true
                default: false
                }
            } assert: { $0.feature.path[id: upper] = nil }
            XCTAssertEqual(store.state.feature.path.count, 1)
            if destination == .goals {
                XCTAssertEqual(store.state.feature.path.last, .mealSlots(slot))
            } else {
                XCTAssertEqual(store.state.feature.path.last, .goals(goal))
            }
        }
    }

    func testEditorSessionExpiryForwardsOnlyMatchingIdentity() async {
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
                    $0.path[id: firstID, case: \.goals]?.goalPhase = .failed(message)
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
                    $0.path[id: firstID, case: \.mealSlots]?.prefsPhase = .failed(message)
                    $0.path[id: firstID, case: \.mealSlots]?.lifecycle = .expired
                }
                await receiveSlots(store, id: firstID, .delegate(.sessionExpired(settingsID: slot.id, generation: 7)))
            }
            await store.receive(\.delegate, .sessionExpired)
        }
    }

    func testEditorsLoadSaveAndExpireWithoutCrossCoupling() async throws {
        for expiring in [SettingsDestination.goals, .mealSlots] {
            var initial = root()
            initial.path.append(.goals(goals()))
            initial.path.append(.mealSlots(slots()))
            let firstID = initial.path.ids[0]
            let secondID = initial.path.ids[1]
            let store = makeStore(initial)
            let gate = SettingsSaveGate()
            let message = String(localized: "diary.error.sessionExpired")
            await editGoals(store, id: firstID)
            await store.send(.path(.element(id: secondID, action: .mealSlots(.toggleSlot(.snack, false))))) {
                $0.path[id: secondID, case: \.mealSlots]?.selectedSlots.remove(.snack)
            }
            let goal = try XCTUnwrap(store.state.path[id: firstID, case: \.goals])
            let slot = try XCTUnwrap(store.state.path[id: secondID, case: \.mealSlots])
            if expiring == .goals {
                store.dependencies.diarySettingsClient.saveGoal = { _, _ in
                    await gate.wait()
                    throw DiarySettingsServiceError.unauthorized
                }
                await store.send(.path(.element(id: firstID, action: .goals(.saveGoals)))) {
                    $0.path[id: firstID, case: \.goals]?.goalSave = .saving
                }
                XCTAssertTrue(try XCTUnwrap(store.state.path[id: secondID, case: \.mealSlots]?.canSavePreferences))
                await gate.release()
                await receiveGoal(store, id: firstID, .goalSaveReceived(context: goal.requestContext, token: 0,
                                                                        result: .failure(.unauthorized)))
                {
                    $0.path[id: firstID, case: \.goals]?.goalSave = .failed(message)
                    $0.path[id: firstID, case: \.goals]?.goalPhase = .failed(message)
                    $0.path[id: firstID, case: \.goals]?.lifecycle = .expired
                }
                await receiveGoal(store, id: firstID, .delegate(.sessionExpired(settingsID: goal.id, generation: 7)))
                await store.receive(\.delegate, .sessionExpired)
                XCTAssertEqual(store.state.path[id: secondID, case: \.mealSlots], slot)
                await saveSlots(store, id: secondID)
            } else {
                store.dependencies.diarySettingsClient.updatePreferences = { _, _ in
                    await gate.wait()
                    throw DiarySettingsServiceError.unauthorized
                }
                await store.send(.path(.element(id: secondID, action: .mealSlots(.savePreferences)))) {
                    $0.path[id: secondID, case: \.mealSlots]?.prefsSave = .saving
                }
                XCTAssertTrue(try XCTUnwrap(store.state.path[id: firstID, case: \.goals]?.canSaveGoals))
                await gate.release()
                await receiveSlots(store, id: secondID, .prefsSaveReceived(context: slot.requestContext, token: 0,
                                                                           result: .failure(.unauthorized)))
                {
                    $0.path[id: secondID, case: \.mealSlots]?.prefsSave = .failed(message)
                    $0.path[id: secondID, case: \.mealSlots]?.prefsPhase = .failed(message)
                    $0.path[id: secondID, case: \.mealSlots]?.lifecycle = .expired
                }
                await receiveSlots(store, id: secondID, .delegate(.sessionExpired(settingsID: slot.id, generation: 7)))
                await store.receive(\.delegate, .sessionExpired)
                XCTAssertEqual(store.state.path[id: firstID, case: \.goals], goal)
                await saveGoals(store, id: firstID)
            }
        }
    }

    func testValidationFailureDayReviewAndUnconfirmedReconciliationKeepEditorOpen() async throws {
        var initial = root()
        initial.path.append(.goals(goals()))
        initial.path.append(.mealSlots(slots()))
        let store = makeStore(initial)
        await store.send(.path(.element(id: 0, action: .goals(.goalFieldChanged(.calories, "1"))))) {
            $0.path[id: 0, case: \.goals]?.goalTexts.calories = "1"
        }
        let validation = try XCTUnwrap(store.state.path[id: 0, case: \.goals]?.goalValidationMessage)
        await store.send(.path(.element(id: 0, action: .goals(.saveGoals)))) {
            $0.path[id: 0, case: \.goals]?.goalSave = .failed(validation)
        }
        for slot in MealSlot.allCases {
            await store.send(.path(.element(id: 1, action: .mealSlots(.toggleSlot(slot, false))))) {
                $0.path[id: 1, case: \.mealSlots]?.selectedSlots.remove(slot)
            }
        }
        await store.send(.path(.element(id: 1, action: .mealSlots(.savePreferences)))) {
            $0.path[id: 1, case: \.mealSlots]?.prefsSave = .failed(String(localized: "settings.slots.error.empty"))
        }
        await editGoals(store, id: 0)
        let child = try XCTUnwrap(store.state.path[id: 0, case: \.goals])
        let pending = try GoalSettings.GoalReconciliation(
            context: child.requestContext,
            attempted: XCTUnwrap(snapshot(saved: true).exactTargets),
            previous: snapshot(),
            requestedDate: today,
        )
        store.dependencies.diarySettingsClient.saveGoal = { _, _ in throw DiarySettingsServiceError.server("timeout") }
        store.dependencies.diarySettingsClient.fetchGoal = { _, _ in throw DiarySettingsServiceError.server("offline") }
        await store.send(.path(.element(id: 0, action: .goals(.saveGoals)))) {
            $0.path[id: 0, case: \.goals]?.goalSave = .saving
        }
        await receiveGoal(store, id: 0, .goalSaveReceived(context: child.requestContext, token: 0,
                                                          result: .failure(.ambiguous("timeout"))))
        {
            $0.path[id: 0, case: \.goals]?.goalSave = .reconciling("timeout", pending)
        }
        let failure = String(localized: "settings.goals.error.reconcileFailed")
        await receiveGoal(store, id: 0, .goalReconcileReceived(context: child.requestContext, token: 0,
                                                               result: .failure(.ambiguous("offline"))))
        {
            $0.path[id: 0, case: \.goals]?.goalSave = .needsReconciliation(failure, pending)
        }
        await store.send(.path(.element(id: 0, action: .goals(.checkSavedGoal)))) {
            $0.path[id: 0, case: \.goals]?.goalSave = .reconciling(failure, pending)
        }
        await receiveGoal(store, id: 0, .goalReconcileReceived(context: child.requestContext, token: 0,
                                                               result: .failure(.ambiguous("offline"))))
        {
            $0.path[id: 0, case: \.goals]?.goalSave = .needsReconciliation(failure, pending)
        }
        XCTAssertEqual(store.state.path.count, 2)
        XCTAssertNil(store.state.savedNotice)
        for destination in [SettingsDestination.goals, .mealSlots] {
            for rejected in [true, false] {
                await assertUnconfirmedSaveRemainsOpen(destination, rejected: rejected)
            }
            await assertUnconfirmedSaveRemainsOpen(destination, rejected: false, failingRead: true)
        }
        var dayState = root()
        dayState.path.append(.goals(goals()))
        let dayID = try XCTUnwrap(dayState.path.ids.last)
        let dayStore = makeStore(dayState)
        await editGoals(dayStore, id: dayID)
        let dayChild = try XCTUnwrap(dayStore.state.path[id: dayID, case: \.goals])
        let nextDay = today.addingDays(1)
        let newBaseline = snapshot(date: nextDay)
        dayStore.dependencies.diarySettingsClient.fetchGoal = { _, date in
            XCTAssertEqual(date, nextDay)
            return newBaseline
        }
        await dayStore.send(.todayChanged(nextDay)) { $0.today = nextDay }
        await receiveGoal(dayStore, id: dayID, .todayChanged(nextDay)) {
            $0.path[id: dayID, case: \.goals]?.today = nextDay
        }
        let dayMessage = String(localized: "settings.goals.error.dayChanged")
        await dayStore.send(.path(.element(id: dayID, action: .goals(.saveGoals)))) {
            $0.path[id: dayID, case: \.goals]?.goalDayReview = .required(dayMessage)
            $0.path[id: dayID, case: \.goals]?.goalSave = .failed(dayMessage)
            $0.path[id: dayID, case: \.goals]?.goalLoadToken = 1
        }
        await receiveGoal(dayStore, id: dayID, .goalReloadedForNewDay(
            context: dayChild.requestContext, token: 1, preserveDraft: true, result: .success(newBaseline),
        )) {
            $0.path[id: dayID, case: \.goals]?.goalPhase = .loaded(newBaseline)
        }
        XCTAssertEqual(dayStore.state.path.count, 1)
        XCTAssertNil(dayStore.state.savedNotice)
        await dayStore.send(.path(.element(id: dayID, action: .goals(.saveGoals))))
        await dayStore.send(.path(.element(id: dayID, action: .goals(.reviewNewDayGoal)))) {
            $0.path[id: dayID, case: \.goals]?.goalDayReview = .none
            $0.path[id: dayID, case: \.goals]?.goalSave = .idle
        }
        let saved = snapshot(date: nextDay, saved: true)
        dayStore.dependencies.diarySettingsClient.saveGoal = { _, request in
            XCTAssertEqual(request.localDate, nextDay)
            return saved
        }
        await dayStore.send(.path(.element(id: dayID, action: .goals(.saveGoals)))) {
            $0.path[id: dayID, case: \.goals]?.goalSave = .saving
        }
        await receiveGoal(dayStore, id: dayID, .goalSaveReceived(
            context: dayChild.requestContext, token: 1, result: .success(saved),
        )) {
            var child = $0.path[id: dayID, case: \.goals]!
            self.apply(saved, to: &child)
            child.goalSave = .savedPendingDelivery
            $0.path[id: dayID] = .goals(child)
        }
        let target = CalCoStoreMapping.diaryGoal(from: saved)
        await receiveGoal(dayStore, id: dayID, .delegate(.goalSaved(
            settingsID: dayChild.id, generation: 7, targets: target, effectiveDate: nextDay,
        ))) {
            $0.path[id: dayID] = nil
            $0.savedNotice = .goals
        }
        await dayStore.receive(\.delegate, .goalSaved(targets: target, effectiveDate: nextDay))
    }

    private func assertUnconfirmedSaveRemainsOpen(
        _ destination: SettingsDestination, rejected: Bool, failingRead: Bool = false,
    ) async {
        var initial = root()
        initial.path.append(destination == .goals ? .goals(goals()) : .mealSlots(slots()))
        let id = initial.path.ids.last!
        let store = makeStore(initial)
        let writes = LockIsolated(0)
        let baseline = snapshot()
        let originalPrefs = DiaryPreferences(enabledSlots: Set(MealSlot.allCases))
        if destination == .goals {
            await editGoals(store, id: id)
            let child = store.state.path[id: id, case: \.goals]!
            let pending = GoalSettings.GoalReconciliation(context: child.requestContext,
                                                          attempted: snapshot(saved: true).exactTargets!,
                                                          previous: baseline, requestedDate: today)
            store.dependencies.diarySettingsClient.saveGoal = { _, _ in
                writes.withValue { $0 += 1 }
                if rejected {
                    throw DiarySettingsServiceError.rejected("rejected")
                }
                throw DiarySettingsServiceError.server("timeout")
            }
            store.dependencies.diarySettingsClient.fetchGoal = { _, _ in
                if failingRead {
                    throw DiarySettingsServiceError.server("offline")
                }
                return baseline
            }
            await store.send(.path(.element(id: id, action: .goals(.saveGoals)))) {
                $0.path[id: id, case: \.goals]?.goalSave = .saving
            }
            await receiveGoal(store, id: id, .goalSaveReceived(context: child.requestContext, token: 0,
                                                               result: .failure(rejected ? .rejected("rejected") :
                                                                   .ambiguous("timeout"))))
            {
                $0.path[id: id, case: \.goals]?.goalSave = rejected ? .failed("rejected") : .reconciling(
                    "timeout",
                    pending,
                )
            }
            if !rejected {
                await receiveGoal(store, id: id, .goalReconcileReceived(
                    context: child.requestContext, token: 0,
                    result: failingRead ? .failure(.ambiguous("offline")) : .success(baseline),
                )) {
                    $0.path[id: id, case: \.goals]?.goalSave = failingRead
                        ? .needsReconciliation(String(localized: "settings.goals.error.reconcileFailed"), pending)
                        : .failed(String(localized: "settings.goals.error.reconciled"))
                }
            }
        } else {
            await store.send(.path(.element(id: id, action: .mealSlots(.toggleSlot(.snack, false))))) {
                $0.path[id: id, case: \.mealSlots]?.selectedSlots.remove(.snack)
            }
            let child = store.state.path[id: id, case: \.mealSlots]!
            let pending = MealSlotSettings.PreferencesReconciliation(context: child.requestContext,
                                                                     requested: DiaryPreferences(enabledSlots: child
                                                                         .selectedSlots),
                                                                     previous: originalPrefs)
            store.dependencies.diarySettingsClient.updatePreferences = { _, _ in
                writes.withValue { $0 += 1 }
                if rejected {
                    throw DiarySettingsServiceError.rejected("rejected")
                }
                throw DiarySettingsServiceError.server("timeout")
            }
            store.dependencies.diarySettingsClient.fetchPreferences = { _ in
                if failingRead {
                    throw DiarySettingsServiceError.server("offline")
                }
                return originalPrefs
            }
            await store.send(.path(.element(id: id, action: .mealSlots(.savePreferences)))) {
                $0.path[id: id, case: \.mealSlots]?.prefsSave = .saving
            }
            await receiveSlots(store, id: id, .prefsSaveReceived(context: child.requestContext, token: 0,
                                                                 result: .failure(rejected ? .rejected("rejected") :
                                                                     .ambiguous("timeout"))))
            {
                $0.path[id: id, case: \.mealSlots]?.prefsSave = rejected ? .failed("rejected") : .reconciling(
                    "timeout",
                    pending,
                )
            }
            if !rejected {
                await receiveSlots(store, id: id, .prefsReconcileReceived(
                    context: child.requestContext, token: 0,
                    result: failingRead ? .failure(.ambiguous("offline")) : .success(originalPrefs),
                )) {
                    $0.path[id: id, case: \.mealSlots]?.prefsSave = failingRead
                        ? .needsReconciliation(String(localized: "settings.slots.error.reconcileFailed"), pending)
                        : .failed(String(localized: "settings.slots.error.reconciled"))
                }
            }
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertNil(store.state.savedNotice)
        XCTAssertEqual(writes.value, 1)
    }

    func testRemovedEditorCancelsOwnedLoad() async throws {
        for destination in [SettingsDestination.goals, .mealSlots] {
            for shortcut in [false, true] {
                var initial = root()
                let goal = GoalSettings.State(accountID: "acct-1", today: today, sessionGeneration: 7, id: UUID(20))
                let slots = MealSlotSettings.State(accountID: "acct-1", sessionGeneration: 7, id: UUID(21))
                initial.path.append(destination == .goals ? .goals(goal) : .mealSlots(slots))
                let id = try XCTUnwrap(initial.path.ids.first)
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

    func testProtectedAncestorRejectsSuffixPopButAllowsCleanTopPop() async throws {
        for destination in [SettingsDestination.goals, .mealSlots] {
            for phase in 0 ..< 3 {
                var initial = root()
                initial.path.append(destination == .goals ? .goals(goals()) : .mealSlots(slots()))
                let ancestorID = try XCTUnwrap(initial.path.ids.first)
                let gate = SettingsSaveGate()
                let savedGoal = snapshot(saved: true)
                let savedSlots = DiaryPreferences(enabledSlots: Set(MealSlot.allCases).subtracting([.snack]))
                let store = TestStore(initialState: SettingsRoutingHarness.State(feature: initial)) {
                    SettingsRoutingHarness()
                } withDependencies: {
                    $0.uuid = .incrementing
                    $0.diarySettingsClient.saveGoal = { _, _ in await gate.wait(); return savedGoal }
                    $0.diarySettingsClient.updatePreferences = { _, _ in await gate.wait(); return savedSlots }
                }
                if destination == .goals {
                    await store.send(.feature(.path(.element(
                        id: ancestorID,
                        action: .goals(.goalFieldChanged(.calories, "2275")),
                    )))) {
                        $0.feature.path[id: ancestorID, case: \.goals]?.goalTexts.calories = "2275"
                    }
                    await store.send(.feature(.path(.element(
                        id: ancestorID,
                        action: .goals(.goalFieldChanged(.fat, "75")),
                    )))) {
                        $0.feature.path[id: ancestorID, case: \.goals]?.goalTexts.fat = "75"
                    }
                } else {
                    await store.send(.feature(.path(.element(
                        id: ancestorID,
                        action: .mealSlots(.toggleSlot(.snack, false)),
                    )))) {
                        $0.feature.path[id: ancestorID, case: \.mealSlots]?.selectedSlots.remove(.snack)
                    }
                }
                if phase > 0 {
                    let action: SettingsTab.Path
                        .Action = destination == .goals ? .goals(.saveGoals) : .mealSlots(.savePreferences)
                    await store.send(.feature(.path(.element(id: ancestorID, action: action)))) {
                        if destination == .goals {
                            $0.feature.path[id: ancestorID, case: \.goals]?.goalSave = .saving
                        } else {
                            $0.feature.path[id: ancestorID, case: \.mealSlots]?.prefsSave = .saving
                        }
                    }
                }
                if phase == 2 {
                    await gate.release()
                    await receiveProtectedSave(store, destination: destination, id: ancestorID)
                }
                let opposite: SettingsDestination = destination == .goals ? .mealSlots : .goals
                await store.send(.feature(opposite == .goals ? .openGoals : .openMealSlots)) {
                    if opposite == .goals {
                        $0.feature.path.append(.goals(GoalSettings.State(
                            accountID: "acct-1",
                            today: self.today,
                            sessionGeneration: 7,
                            id: UUID(0),
                        )))
                    } else {
                        $0.feature.path.append(.mealSlots(MealSlotSettings.State(
                            accountID: "acct-1",
                            sessionGeneration: 7,
                            id: UUID(0),
                        )))
                    }
                }
                let topID = try XCTUnwrap(store.state.feature.path.ids.last)
                await store.send(.feature(.path(.popFrom(id: ancestorID))))
                XCTAssertEqual(store.state.feature.path.count, 2)
                await store.send(.feature(.path(.popFrom(id: topID)))) { $0.feature.path[id: topID] = nil }
                let close: SettingsTab.Path
                    .Action = destination == .goals ? .goals(.closeTapped) : .mealSlots(.closeTapped)
                await store.send(.feature(.path(.element(id: ancestorID, action: close))))
                if phase == 0 {
                    await store.receive {
                        switch $0 {
                        case .feature(.goalEditor(_, .delegate(.close))), .feature(.mealSlotEditor(
                            _,
                            .delegate(.close),
                        )): true
                        default: false
                        }
                    } assert: { $0.feature.path[id: ancestorID] = nil }
                } else {
                    if phase == 1 {
                        await gate.release()
                        await receiveProtectedSave(store, destination: destination, id: ancestorID)
                    }
                    await store.send(.replay) {
                        $0.feature.path[id: ancestorID] = nil
                        $0.feature.savedNotice = destination
                    }
                    await store.receive {
                        guard case .feature(.delegate) = $0 else { return false }
                        return true
                    }
                }
                XCTAssertTrue(store.state.feature.path.isEmpty)
            }
        }
    }

    private func receiveProtectedSave(
        _ store: TestStore<SettingsRoutingHarness.State, SettingsRoutingHarness.Action>,
        destination: SettingsDestination, id: StackElementID,
    ) async {
        await store.receive {
            switch $0 {
            case .feature(.goalEditor(_, .goalSaveReceived)), .feature(.mealSlotEditor(_, .prefsSaveReceived)): true
            default: false
            }
        } assert: {
            if destination == .goals {
                var child = $0.feature.path[id: id, case: \.goals]!
                self.apply(self.snapshot(saved: true), to: &child)
                child.goalSave = .savedPendingDelivery
                $0.feature.path[id: id] = .goals(child)
            } else {
                let prefs = DiaryPreferences(enabledSlots: Set(MealSlot.allCases).subtracting([.snack]))
                $0.feature.path[id: id, case: \.mealSlots]?.prefsPhase = .loaded(prefs)
                $0.feature.path[id: id, case: \.mealSlots]?.prefsSave = .savedPendingDelivery
            }
        }
        let envelope = SettingsRoutingHarness.Envelope(
            id: id, payload: destination == .goals
                ? .goals(.goalSaved(
                    settingsID: UUID(20),
                    generation: 7,
                    targets: CalCoStoreMapping.diaryGoal(from: snapshot(saved: true)),
                    effectiveDate: today,
                ))
                : .slots(.preferencesSaved(
                    settingsID: UUID(21),
                    generation: 7,
                    prefs: CalCoStoreMapping
                        .diaryPrefs(from: DiaryPreferences(enabledSlots: Set(MealSlot.allCases).subtracting([.snack]))),
                )),
        )
        await store.receive {
            guard case let .mailbox(actual) = $0 else { return false }
            return actual == envelope
        } assert: { $0.mailbox = envelope }
    }

    func testSavedDeliveryLatchBlocksCloseEditsAndRoutingReplacement() async throws {
        for destination in [SettingsDestination.goals, .mealSlots] {
            for reconciliation in [false, true] {
                var initial = root()
                initial.path.append(destination == .goals ? .goals(goals()) : .mealSlots(slots()))
                let savedGoal = snapshot(saved: true)
                let selected = Set(MealSlot.allCases).subtracting([.snack])
                let savedSlots = DiaryPreferences(enabledSlots: selected)
                let gate = SettingsSaveGate()
                let writes = LockIsolated(0)
                var firstID = initial.path.ids[0]
                let store = TestStore(initialState: SettingsRoutingHarness.State(feature: initial)) {
                    SettingsRoutingHarness()
                } withDependencies: {
                    $0.uuid = .incrementing
                    $0.diarySettingsClient = DiarySettings.Client(
                        fetchGoal: { _, _ in savedGoal },
                        saveGoal: { _, _ in
                            writes.withValue { $0 += 1 }
                            await gate.wait()
                            if reconciliation {
                                throw DiarySettingsServiceError.server("timeout")
                            }
                            return savedGoal
                        },
                        fetchPreferences: { _ in savedSlots },
                        updatePreferences: { _, _ in
                            writes.withValue { $0 += 1 }
                            await gate.wait()
                            if reconciliation {
                                throw DiarySettingsServiceError.server("timeout")
                            }
                            return savedSlots
                        },
                    )
                }
                if destination == .goals {
                    await store.send(.feature(.path(.element(
                        id: firstID,
                        action: .goals(.goalFieldChanged(.calories, "2275")),
                    )))) {
                        $0.feature.path[id: firstID, case: \.goals]?.goalTexts.calories = "2275"
                    }
                    await store.send(.feature(.path(.element(
                        id: firstID,
                        action: .goals(.goalFieldChanged(.fat, "75")),
                    )))) {
                        $0.feature.path[id: firstID, case: \.goals]?.goalTexts.fat = "75"
                    }
                    let child = try XCTUnwrap(store.state.feature.path[id: firstID, case: \.goals])
                    await store.send(.feature(.path(.element(id: firstID, action: .goals(.saveGoals))))) {
                        $0.feature.path[id: firstID, case: \.goals]?.goalSave = .saving
                    }
                    await store.send(.feature(.path(.element(id: firstID, action: .goals(.closeTapped)))))
                    firstID = await moveProtectedEditor(store, destination: destination, id: firstID)
                    await gate.release()
                    if reconciliation {
                        let pending = try GoalSettings.GoalReconciliation(
                            context: child.requestContext,
                            attempted: XCTUnwrap(savedGoal.exactTargets),
                            previous: snapshot(),
                            requestedDate: today,
                        )
                        await store.receive {
                            guard case .feature(.goalEditor(_, .goalSaveReceived)) = $0
                            else { return false }
                            return true
                        } assert: { $0.feature.path[id: firstID, case: \.goals]?.goalSave = .reconciling(
                            "timeout",
                            pending,
                        ) }
                    }
                    await store.receive {
                        guard case let .feature(.goalEditor(_, action)) = $0 else { return false }
                        if reconciliation, case .goalReconcileReceived = action {
                            return true
                        }
                        if !reconciliation, case .goalSaveReceived = action {
                            return true
                        }
                        return false
                    } assert: {
                        var saved = $0.feature.path[id: firstID, case: \.goals]!
                        self.apply(savedGoal, to: &saved)
                        saved.goalSave = .savedPendingDelivery
                        $0.feature.path[id: firstID] = .goals(saved)
                    }
                } else {
                    await store.send(.feature(.path(.element(
                        id: firstID,
                        action: .mealSlots(.toggleSlot(.snack, false)),
                    )))) {
                        $0.feature.path[id: firstID, case: \.mealSlots]?.selectedSlots = selected
                    }
                    let child = try XCTUnwrap(store.state.feature.path[id: firstID, case: \.mealSlots])
                    await store.send(.feature(.path(.element(id: firstID, action: .mealSlots(.savePreferences))))) {
                        $0.feature.path[id: firstID, case: \.mealSlots]?.prefsSave = .saving
                    }
                    await store.send(.feature(.path(.element(id: firstID, action: .mealSlots(.closeTapped)))))
                    firstID = await moveProtectedEditor(store, destination: destination, id: firstID)
                    await gate.release()
                    if reconciliation {
                        let pending = MealSlotSettings.PreferencesReconciliation(
                            context: child.requestContext,
                            requested: savedSlots,
                            previous: DiaryPreferences(enabledSlots: Set(MealSlot.allCases)),
                        )
                        await store.receive {
                            guard case .feature(.mealSlotEditor(_, .prefsSaveReceived)) = $0
                            else { return false }
                            return true
                        } assert: { $0.feature.path[id: firstID, case: \.mealSlots]?.prefsSave = .reconciling(
                            "timeout",
                            pending,
                        ) }
                    }
                    await store.receive {
                        guard case let .feature(.mealSlotEditor(_, action)) = $0 else { return false }
                        if reconciliation, case .prefsReconcileReceived = action {
                            return true
                        }
                        if !reconciliation, case .prefsSaveReceived = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.feature.path[id: firstID, case: \.mealSlots]?.prefsPhase = .loaded(savedSlots)
                        $0.feature.path[id: firstID, case: \.mealSlots]?.prefsSave = .savedPendingDelivery
                    }
                }
                let envelope = SettingsRoutingHarness.Envelope(
                    id: firstID, payload: destination == .goals
                        ? .goals(.goalSaved(settingsID: UUID(20), generation: 7,
                                            targets: CalCoStoreMapping.diaryGoal(from: savedGoal),
                                            effectiveDate: today))
                        : .slots(.preferencesSaved(settingsID: UUID(21), generation: 7,
                                                   prefs: CalCoStoreMapping.diaryPrefs(from: savedSlots))),
                )
                await store.receive {
                    guard case let .mailbox(actual) = $0 else { return false }
                    return actual == envelope
                } assert: { $0.mailbox = envelope }
                let frozen = try XCTUnwrap(store.state.feature.path[id: firstID])
                let blocked: [SettingsTab.Path.Action] = destination == .goals
                    ? [.goals(.goalFieldChanged(.fat, "1")), .goals(.saveGoals), .goals(.closeTapped),
                       .goals(.task), .goals(.retryGoals), .goals(.load)]
                    : [
                        .mealSlots(.toggleSlot(.breakfast, false)),
                        .mealSlots(.savePreferences),
                        .mealSlots(.closeTapped),
                        .mealSlots(.task),
                        .mealSlots(.retryPreferences),
                        .mealSlots(.load),
                    ]
                for action in blocked {
                    await store.send(.feature(.path(.element(id: firstID, action: action))))
                }
                await store.send(.open(destination))
                XCTAssertEqual(store.state.feature.path[id: firstID], frozen)
                let opposite: SettingsDestination = destination == .goals ? .mealSlots : .goals
                let siblingID = try XCTUnwrap(store.state.feature.path.ids.first)
                let sibling = try XCTUnwrap(store.state.feature.path[id: siblingID])
                await store.send(.open(opposite)) {
                    $0.feature.path[id: siblingID] = nil
                    $0.feature.path.append(sibling)
                }
                let awaiting = try XCTUnwrap(store.state.feature.path[id: firstID])
                await store.send(.open(destination)) {
                    $0.feature.path[id: firstID] = nil
                    $0.feature.path.append(awaiting)
                }
                firstID = try XCTUnwrap(store.state.feature.path.ids.last)
                await store.send(.replay) {
                    $0.feature.path[id: firstID] = nil
                    $0.feature.savedNotice = destination
                }
                await store.receive {
                    guard case .feature(.delegate) = $0 else { return false }
                    return true
                }
                await store.send(.replay)
                XCTAssertEqual(store.state.feature.path.count, 1)
                XCTAssertEqual(writes.value, 1)
            }
        }
    }
}

/// Holds only emitted saved actions, leaving the real reducer exhaustive.
/// Replaying checks that the addressed owner is still live before dispatch.
private struct SettingsRoutingHarness: Reducer {
    struct Envelope: Equatable {
        enum Payload: Equatable {
            case goals(GoalSettings.Delegate)
            case slots(MealSlotSettings.Delegate)
        }

        let id: StackElementID
        let payload: Payload
    }

    struct State: Equatable {
        var feature: SettingsTab.State
        var mailbox: Envelope?
    }

    enum Action {
        case feature(SettingsTab.Action)
        case open(SettingsDestination)
        case mailbox(Envelope)
        case replay
    }

    func reduce(into state: inout State, action: Action) -> Effect<Action> {
        let featureAction: SettingsTab.Action
        switch action {
        case let .open(destination):
            featureAction = .open(destination)
        case let .mailbox(envelope):
            state.mailbox = envelope
            return .none
        case .replay:
            guard let envelope = state.mailbox else { return .none }
            switch envelope.payload {
            case let .goals(delegate):
                guard case let .goalSaved(owner, _, _, _) = delegate else { return .none }
                featureAction = .goalEditor(settingsID: owner, action: .delegate(delegate))
            case let .slots(delegate):
                guard case let .preferencesSaved(owner, _, _) = delegate else { return .none }
                featureAction = .mealSlotEditor(settingsID: owner, action: .delegate(delegate))
            }
        case let .feature(action):
            featureAction = action
        }
        let effect = SettingsTab()._reduce(into: &state.feature, action: featureAction)
        let path = state.feature.path
        return effect.map { action in
            switch action {
            case let .goalEditor(owner, .delegate(delegate)):
                if case .goalSaved = delegate,
                   let id = path.ids.first(where: { path[id: $0, case: \.goals]?.id == owner })
                {
                    return .mailbox(Envelope(id: id, payload: .goals(delegate)))
                }
            case let .mealSlotEditor(owner, .delegate(delegate)):
                if case .preferencesSaved = delegate,
                   let id = path.ids.first(where: { path[id: $0, case: \.mealSlots]?.id == owner })
                {
                    return .mailbox(Envelope(id: id, payload: .slots(delegate)))
                }
            case let .path(.element(id, .goals(.delegate(delegate)))):
                if case .goalSaved = delegate {
                    return .mailbox(Envelope(id: id, payload: .goals(delegate)))
                }
            case let .path(.element(id, .mealSlots(.delegate(delegate)))):
                if case .preferencesSaved = delegate {
                    return .mailbox(Envelope(id: id, payload: .slots(delegate)))
                }
            default: break
            }
            return .feature(action)
        }
    }
}

private actor SettingsSaveGate {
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
