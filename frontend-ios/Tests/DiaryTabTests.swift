@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryTabTests: XCTestCase {
    func testDisplayedDayFiltersAllDeletePhasesWithoutMutatingRawSnapshot() async throws {
        let story = DiaryDeleteWindowStory(highlight: "hist-log-001")
        let id = await story.start()
        XCTAssertNil(story.diary.highlightedLogID)
        XCTAssertEqual(story.diary.diary.visibleDay, DiaryDeleteTestFixture.day)
        DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
        await story.store.send(.diaryTab(.diary(.diary(.openLogEditor("hist-log-001")))))
        await story.receiveDay(.diary(.delegate(.openLogEditor(
            id: "hist-log-001", date: DiaryDeleteTestFixture.history, generation: 7,
        ))))
        XCTAssertTrue(story.store.state.diaryTab.path.isEmpty)
        await story.undo(id: id, intent: DiaryDeleteTestFixture.intent())
        XCTAssertEqual(story.diary.displayedDay, DiaryDeleteTestFixture.day)
        let snack = await story.start(6)
        XCTAssertTrue(try XCTUnwrap(story.diary.displayedDay?.logs.filter { $0.mealSlot == .snack }.isEmpty))
        XCTAssertFalse(try XCTUnwrap(story.diary.diary.visibleDay?.logs.filter { $0.mealSlot == .snack }.isEmpty))
        XCTAssertTrue(story.diary.deletions.hiddenLogIDs(on: DiaryDeleteTestFixture.today).isEmpty)
        await story.undo(id: snack, intent: DiaryDeleteTestFixture.intent(6))
        let calls = await story.gate.calls
        XCTAssertTrue(calls.isEmpty)
        await story.finish()
    }

    func testRefetchContainingHiddenIDAndUndoUseFreshRawRow() async {
        let story = DiaryDeleteWindowStory()
        await story.refresh()
        let id = await story.start()
        let old = DiaryDeleteTestFixture.day
        let original = old.logs[0]
        let updated = DiaryLog(
            id: original.id, mealSlot: original.mealSlot, title: original.title,
            calories: 100, proteinG: 1, carbsG: 20, fatG: 0.5,
            quantity: NutritionQuantity(amount: "200", unit: "g"), notes: "Fresh server notes",
            itemReference: original.itemReference,
        )
        let fresh = DiaryDaySnapshot(date: old.date, logs: [updated] + old.logs.dropFirst(), goal: old.goal)
        await story.finishRead(index: 0, day: fresh)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.first, updated)
        DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
        await story.undo(id: id, intent: DiaryDeleteTestFixture.intent())
        XCTAssertEqual(story.diary.displayedDay?.logs, fresh.logs)
        XCTAssertEqual(story.diary.displayedDay?.logs.filter { $0.id == original.id }.count, 1)
        let calls = await story.gate.calls
        XCTAssertTrue(calls.isEmpty)
        await story.finish()
    }

    func testSuccessfulDeleteNeverReappearsBetweenCompletionAndSettlement() async {
        for missing in [false, true] {
            let story = DiaryDeleteWindowStory()
            XCTAssertNil(story.diary.highlightedLogID)
            let id = await story.start()
            await story.dismiss(id: id)
            await story.gate.waitForCalls(1)
            await story.success(id: id, intent: DiaryDeleteTestFixture.intent(), missing: missing, settleRead: false)
            XCTAssertTrue(story.diary.deletions.records.isEmpty)
            XCTAssertEqual(story.diary.diary.deletedIDs[DiaryDeleteTestFixture.history], ["hist-log-001"])
            DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
            await story.finishRead(index: 0, day: DiaryDeleteTestFixture.day)
            DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
            XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
            XCTAssertNil(story.diary.diary.mutationNotice)
            await story.finish()
        }
        await assertAwaitingApplyOnlySettlesForMatchingMutation()
    }

    private func assertAwaitingApplyOnlySettlesForMatchingMutation() async {
        let gate = DiaryDeleteTestGate()
        let clock = TestClock()
        let reads = DiaryDeleteReadGate()
        let intent = DiaryDeleteTestFixture.intent()
        var state = WindowRoot.State(
            sessionGeneration: 7, today: DiaryDeleteTestFixture.today,
            sessionAccountID: DiaryDeleteTestFixture.account,
        )
        state.diaryTab.diary = DiaryDeleteTestFixture.diary
        let store = TestStore(initialState: state) {
            DiaryDeleteMailbox(base: WindowRoot()) { action in
                if case .diaryTab(.applyAuthoritativeMutation) = action {
                    return true
                }
                return false
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in await reads.fetch(date) })
        }
        await store.send(.feature(.diaryTab(.diary(.deleteRow(id: intent.logID)))))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.delete(intent))))) = action {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.deletions.records = [.init(id: UUID(0), intent: intent, phase: .undoable)]
        }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.delegate(.started))))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.delegate(.deletionStarted)))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .feature(.diaryTab(.delegate(.logDeletePending))) = action {
                return true
            }
            return false
        } assert: {
            $0.toast = LogToast(
                id: UUID(1), ownerID: UUID(0), logID: intent.logID, date: intent.date, generation: 7,
                accountID: DiaryDeleteTestFixture.account, foodName: intent.foodName,
                phase: .shown, kind: .deleted(UUID(0)),
            )
        }
        await store.send(.feature(.dismissTapped)) { $0.toast = nil }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.commit(UUID(0)))))) = action {
                return true
            }
            return false
        } assert: { $0.diaryTab.diary.deletions.records[0].phase = .committing }
        await gate.waitForCalls(1)
        await gate.resolve(UUID(0), .success(.deleted))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.completed(UUID(0), .success(.deleted)))))) = action {
                return true
            }
            return false
        } assert: { $0.diaryTab.diary.deletions.records[0].phase = .awaitingApply }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.delegate(.committed))))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.delegate(.deletionCommitted)))) = action {
                return true
            }
            return false
        }
        var deliveryAction: WindowRoot.Action?
        await store.receive { action in
            guard case let .held(actual) = action else { return false }
            deliveryAction = actual
            return true
        }
        await store.send(.feature(.diaryTab(.diary(.diary(.applyDeletedLog(
            generation: 6, id: intent.logID, onDate: intent.date,
        ))))))
        let otherDate = intent.date.addingDays(-1)
        await store.send(.feature(.diaryTab(.diary(.diary(.applyDeletedLog(
            generation: 7, id: intent.logID, onDate: otherDate,
        )))))) { $0.diaryTab.diary.diary.deletedIDs[otherDate] = [intent.logID] }
        await store.send(.feature(.diaryTab(.diary(.diary(.applyDeletedLog(
            generation: 7, id: "unrelated", onDate: intent.date,
        )))))) { $0.diaryTab.diary.diary.deletedIDs[intent.date] = ["unrelated"] }
        XCTAssertEqual(store.state.diaryTab.diary.deletions.records[0].phase, .awaitingApply)
        DiaryDeleteTestFixture.assertDisplay(store.state.diaryTab.diary, hidden: [intent.logID])
        await store.send(.feature(deliveryAction!))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7))))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.diary(.invalidateCachedDay(generation: 7, date: intent.date))))) =
                action
            {
                return true
            }
            return false
        } assert: { $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.invalidate(intent.date) }
        let raw = DiaryDeleteTestFixture.day
        let filtered = DiaryDaySnapshot(
            date: raw.date, logs: Array(raw.logs.dropFirst()), goal: raw.goal, prefs: raw.prefs,
        )
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.diary(.applyDeletedLog(
                generation: 7, id: intent.logID, onDate: intent.date,
            ))))) = action {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.diary.deletedIDs[intent.date] = ["unrelated", intent.logID]
            $0.diaryTab.diary.diary.phase = .loaded(day: filtered, activity: .settled)
        }
        XCTAssertEqual(store.state.diaryTab.diary.deletions.records[0].phase, .awaitingApply)
        XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs[intent.date]!.contains(intent.logID))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.diary(.refresh)))) = action {
                return true
            }
            return false
        } assert: { DiaryDeleteWindowStory.beginRead(&$0.diaryTab.diary.diary) }
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.settled(UUID(0)))))) = action {
                return true
            }
            return false
        } assert: { $0.diaryTab.diary.deletions.records = [] }
        await reads.waitForCalls(1)
        guard case let .inFlight(token) = store.state.diaryTab.diary.diary.cache.entry(for: intent.date)
        else { return XCTFail("Expected a genuine mutation read") }
        await reads.resolve(0, day: raw)
        await store.receive { action in
            guard case let .feature(.diaryTab(.diary(.diary(.diaryReceived(generation, date, actualToken, day))))) =
                action
            else { return false }
            return generation == 7 && date == intent.date && actualToken == token && day == raw
        } assert: {
            $0.diaryTab.diary.diary.deletedIDs[intent.date] = [intent.logID]
            $0.diaryTab.diary.diary.phase = .loaded(day: filtered, activity: .settled)
            $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.settling(
                intent.date, token: token, result: .success(filtered),
            )!
            $0.diaryTab.diary.diary.completedFetchCount = 1
            $0.diaryTab.diary.diary.knownPrefs = filtered.prefs
        }
        DiaryDeleteTestFixture.assertDisplay(store.state.diaryTab.diary, hidden: [intent.logID])
        await store.finish()
    }

    func testEveryUnauthorizedSourceUsesOneExpiryHelperAndStopsDeletionWork() async {
        for source in 0 ..< 3 {
            let story = DiaryDeleteWindowStory(
                highlight: "hist-log-003", failure: .delete(DiaryDeleteTestFixture.intent(4)),
            )
            let first = await story.start()
            await story.start(1)
            await story.gate.waitForCalls(1)
            let action: DiaryDay.Action
            switch source {
            case 0:
                action = .diary(.delegate(.sessionExpired(
                    selectedDate: DiaryDeleteTestFixture.history, generation: 7,
                )))
            case 1:
                action = .latest(.delegate(.sessionExpired(
                    destinationDate: DiaryDeleteTestFixture.history, generation: 7,
                )))
            default:
                await story.gate.resolve(first, .failure(.sessionExpired))
                await story.receiveDay(.deletions(.completed(first, .failure(.sessionExpired)))) {
                    $0.diaryTab.diary.deletions.records.removeAll { $0.id == first }
                }
                action = .deletions(.delegate(.sessionExpired(generation: 7)))
            }
            if source == 2 {
                await story.receiveDay(action) {
                    $0.diaryTab.diary.sessionExpiryForwarded = 7
                    $0.diaryTab.diary.rowFailure = nil
                    $0.diaryTab.diary.highlightedLogID = nil
                    $0.diaryTab.diary.highlightTargetDate = nil
                    $0.diaryTab.diary.highlightRevision = nil
                }
            } else {
                await story.store.send(.diaryTab(.diary(action))) {
                    $0.diaryTab.diary.sessionExpiryForwarded = 7
                    $0.diaryTab.diary.rowFailure = nil
                    $0.diaryTab.diary.highlightedLogID = nil
                    $0.diaryTab.diary.highlightTargetDate = nil
                    $0.diaryTab.diary.highlightRevision = nil
                }
            }
            await story.receiveDay(.diary(.expireSession)) {
                $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.reset()
                $0.diaryTab.diary.diary.phase = .sessionExpired(requestDate: DiaryDeleteTestFixture.history)
            }
            await story.receiveDay(.latest(.expireSession)) {
                $0.diaryTab.diary.latest.cache = $0.diaryTab.diary.latest.cache.reset()
                $0.diaryTab.diary.latest.phase = .sessionExpired(destinationDate: DiaryDeleteTestFixture.history)
            }
            await story.receiveDay(.deletions(.expire)) {
                $0.diaryTab.diary.deletions.isStopped = true
                $0.diaryTab.diary.deletions.records = []
            }
            await story.receiveDay(.rowActions(.expire)) {
                $0.diaryTab.diary.rowActions.isStopped = true
                $0.diaryTab.diary.rowActions.inFlight = [:]
            }
            await story.receiveDay(.delegate(.sessionExpired(
                selectedDate: DiaryDeleteTestFixture.history, generation: 7,
            )))
            await story.receiveTab(.sessionExpired(selectedDate: DiaryDeleteTestFixture.history)) {
                $0.isEndingSession = true
                $0.toast = nil
            }
            await story.receiveDay(.stopRowWork) { $0.diaryTab.diary.rowWorkStopped = true }
            await story.store.receive(\.delegate, .sessionExpired(
                selectedDate: DiaryDeleteTestFixture.history, generation: 7, reason: .expired,
            ))
            await story.receiveDay(.deletions(.expire))
            await story.receiveDay(.rowActions(.expire))
            await story.store.send(.diaryTab(.diary(action)))
            await story.store.send(.diaryTab(.diary(.deletions(.delegate(.sessionExpired(generation: 6))))))
            if source != 2 {
                await story.gate.waitForCancellations(1)
            }
            let calls = await story.gate.calls
            XCTAssertEqual(calls.count, 1)
            await story.finish()
        }
    }

    func testDeleteRequestsAndDelegatesAlreadyEmittedBeforeStopAreIgnoredAfterStop() async throws {
        for retry in [false, true] {
            for unauthorized in [false, true] {
                let intent = DiaryDeleteTestFixture.intent()
                var diary = DiaryDeleteTestFixture.diary
                if retry {
                    diary.rowFailure = .delete(intent)
                }
                let gate = DiaryDeleteTestGate()
                let store = TestStore(initialState: DiaryTab.State(
                    sessionGeneration: 7, accountID: DiaryDeleteTestFixture.account,
                    today: DiaryDeleteTestFixture.today, diary: diary,
                )) {
                    DiaryDeleteMailbox(base: DiaryTab()) { action in
                        switch action {
                        case .diary(.deletions(.delete)), .diary(.deletions(.deleteNow)): true
                        default: false
                        }
                    }
                } withDependencies: {
                    $0.uuid = .incrementing
                    $0.logUndoClient = gate.client
                }
                if retry {
                    await store.send(.feature(.diary(.retryRowFailure))) { $0.diary.rowFailure = nil }
                } else {
                    await store.send(.feature(.diary(.deleteRow(id: intent.logID))))
                }
                var request: DiaryTab.Action?
                await store.receive { action in
                    guard case let .held(actual) = action else { return false }
                    switch actual {
                    case let .diary(.deletions(.delete(captured))), let .diary(.deletions(.deleteNow(captured))):
                        guard captured == intent else { return false }
                        request = actual
                        return true
                    default: return false
                    }
                }
                if unauthorized {
                    await store.send(.feature(.diary(.latest(.delegate(.sessionExpired(
                        destinationDate: intent.date, generation: 7,
                    )))))) { $0.diary.sessionExpiryForwarded = 7 }
                    await store.receive { action in
                        if case .feature(.diary(.diary(.expireSession))) = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.diary.diary.cache = $0.diary.diary.cache.reset()
                        $0.diary.diary.phase = .sessionExpired(requestDate: intent.date)
                    }
                    await store.receive { action in
                        if case .feature(.diary(.latest(.expireSession))) = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.diary.latest.cache = $0.diary.latest.cache.reset()
                        $0.diary.latest.phase = .sessionExpired(destinationDate: intent.date)
                    }
                } else {
                    await store.send(.feature(.diary(.stopRowWork))) { $0.diary.rowWorkStopped = true }
                }
                await store.receive { action in
                    if case .feature(.diary(.deletions(.expire))) = action {
                        return true
                    }
                    return false
                } assert: { $0.diary.deletions.isStopped = true }
                await store.receive { action in
                    if case .feature(.diary(.rowActions(.expire))) = action {
                        return true
                    }
                    return false
                } assert: { $0.diary.rowActions.isStopped = true }
                if unauthorized {
                    await store.receive { action in
                        if case .feature(.diary(.delegate(.sessionExpired(selectedDate: intent.date, generation: 7)))) =
                            action
                        {
                            return true
                        }
                        return false
                    }
                    await store.receive { action in
                        if case .feature(.delegate(.sessionExpired(selectedDate: intent.date))) = action {
                            return true
                        }
                        return false
                    }
                    XCTAssertTrue(store.state.diary.diary.isSessionExpired)
                    XCTAssertFalse(store.state.diary.rowWorkStopped, "Exercise expiry independently of sign-out stop.")
                }
                try await store.send(.feature(XCTUnwrap(request)))
                for delegate in [
                    DiaryDay.Delegate.deletionStarted(
                        id: UUID(0), foodName: intent.foodName, logID: intent.logID, date: intent.date,
                    ),
                    .deletionRestored(id: UUID(0), intent: intent),
                    .deletionCommitted(id: UUID(0), intent: intent),
                ] {
                    await store.send(.feature(.diary(.delegate(delegate))))
                }
                await store.send(.feature(.diary(.deletions(.delegate(.failed(intent))))))
                XCTAssertNil(store.state.diary.rowFailure)
                let calls = await gate.calls
                XCTAssertTrue(calls.isEmpty)
                await store.finish()
            }
        }
        for boundary in 0 ..< 7 {
            await assertEmittedDeletionDelegateCannotCrossCleanup(boundary: boundary)
        }
        for boundary in 0 ..< 5 {
            await assertEmittedDeletionDelegateCannotCrossCleanup(boundary: boundary, cleanup: 3)
        }
        await assertEmittedDeletionDelegateCannotCrossCleanup(boundary: 6, cleanup: 1)
        await assertEmittedDeletionDelegateCannotCrossCleanup(boundary: 6, cleanup: 2)
    }

    private func assertEmittedDeletionDelegateCannotCrossCleanup(boundary: Int, cleanup: Int = 0) async {
        let gate = DiaryDeleteTestGate()
        let clock = TestClock()
        let intent = DiaryDeleteTestFixture.intent()
        var state = WindowRoot.State(
            sessionGeneration: 7, today: DiaryDeleteTestFixture.today,
            sessionAccountID: DiaryDeleteTestFixture.account,
        )
        state.diaryTab.diary = DiaryDeleteTestFixture.diary
        let store = TestStore(initialState: state) {
            DiaryDeleteMailbox(base: WindowRoot()) { action in
                if cleanup == 3, case .diaryTab(.delegate(.sessionExpired)) = action {
                    return true
                }
                return switch (boundary, action) {
                case (0, .diaryTab(.diary(.deletions(.delegate(.started))))),
                     (1, .diaryTab(.diary(.deletions(.delegate(.failed))))),
                     (2, .diaryTab(.diary(.deletions(.delegate(.committed))))),
                     (3, .diaryTab(.diary(.deletions(.delegate(.restored))))),
                     (4, .diaryTab(.diary(.delegate(.deletionCommitted)))),
                     (5, .diaryTab(.delegate(.logDeletePending))),
                     (6, .diaryTab(.delegate(.logDeleteRestored))):
                    true
                default: false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = gate.client
            $0.sessionClient.signOut = { .completed }
        }
        await store.send(.feature(.diaryTab(.diary(.deleteRow(id: intent.logID)))))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.delete(intent))))) = action {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.deletions.records = [.init(id: UUID(0), intent: intent, phase: .undoable)]
        }
        if boundary != 0 {
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.deletions(.delegate(.started))))) = action {
                    return true
                }
                return false
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.delegate(.deletionStarted)))) = action {
                    return true
                }
                return false
            }
            if boundary != 5 {
                await store.receive { action in
                    if case .feature(.diaryTab(.delegate(.logDeletePending))) = action {
                        return true
                    }
                    return false
                } assert: {
                    $0.toast = LogToast(
                        id: UUID(1), ownerID: UUID(0), logID: intent.logID, date: intent.date,
                        generation: 7, accountID: DiaryDeleteTestFixture.account,
                        foodName: intent.foodName, phase: .shown, kind: .deleted(UUID(0)),
                    )
                }
                if boundary == 3 || boundary == 6 {
                    await store.send(.feature(.undoTapped)) {
                        $0.toast = nil
                        $0.pendingRestoreDeletionID = UUID(0)
                    }
                    await store.receive { action in
                        if case .feature(.diaryTab(.diary(.deletions(.restore(UUID(0)))))) = action {
                            return true
                        }
                        return false
                    } assert: { $0.diaryTab.diary.deletions.records = [] }
                    if boundary == 6 {
                        await store.receive { action in
                            if case .feature(.diaryTab(.diary(.deletions(.delegate(.restored))))) = action {
                                return true
                            }
                            return false
                        }
                        await store.receive { action in
                            if case .feature(.diaryTab(.diary(.delegate(.deletionRestored)))) = action {
                                return true
                            }
                            return false
                        }
                    }
                } else {
                    await store.send(.feature(.dismissTapped)) { $0.toast = nil }
                    await store.receive { action in
                        if case .feature(.diaryTab(.diary(.deletions(.commit(UUID(0)))))) = action {
                            return true
                        }
                        return false
                    } assert: { $0.diaryTab.diary.deletions.records[0].phase = .committing }
                    await gate.waitForCalls(1)
                    let result: Result<LogUndoClient.Success, LogUndoClient.Failure> = boundary == 1
                        ? .failure(.requestFailed) : .success(.deleted)
                    await gate.resolve(UUID(0), result)
                    await store.receive { action in
                        guard case let .feature(.diaryTab(.diary(.deletions(.completed(id, actual))))) = action
                        else { return false }
                        return id == UUID(0) && actual == result
                    } assert: {
                        if boundary == 1 {
                            $0.diaryTab.diary.deletions.records = []
                        } else {
                            $0.diaryTab.diary.deletions.records[0].phase = .awaitingApply
                        }
                    }
                    if boundary == 4 {
                        await store.receive { action in
                            if case .feature(.diaryTab(.diary(.deletions(.delegate(.committed))))) = action {
                                return true
                            }
                            return false
                        }
                    }
                }
            }
        }
        var captured: WindowRoot.Action?
        await store.receive { action in
            guard case let .held(actual) = action else { return false }
            captured = actual
            return true
        }
        if cleanup == 3 {
            await store.send(.feature(.diaryTab(.diary(.latest(.delegate(.sessionExpired(
                destinationDate: intent.date, generation: 7,
            ))))))) { $0.diaryTab.diary.sessionExpiryForwarded = 7 }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.diary(.expireSession)))) = action {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.reset()
                $0.diaryTab.diary.diary.phase = .sessionExpired(requestDate: intent.date)
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.latest(.expireSession)))) = action {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.latest.cache = $0.diaryTab.diary.latest.cache.reset()
                $0.diaryTab.diary.latest.phase = .sessionExpired(destinationDate: intent.date)
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.deletions(.expire)))) = action {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.deletions.isStopped = true
                $0.diaryTab.diary.deletions.records = []
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = action {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.rowActions.isStopped = true
                $0.diaryTab.diary.rowActions.inFlight = [:]
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.delegate(.sessionExpired(
                    selectedDate: intent.date, generation: 7,
                ))))) = action {
                    return true
                }
                return false
            }
            var expiry: WindowRoot.Action?
            await store.receive { action in
                guard case let .held(actual) = action,
                      case .diaryTab(.delegate(.sessionExpired(selectedDate: intent.date))) = actual
                else { return false }
                expiry = actual
                return true
            }
            XCTAssertTrue(store.state.diaryTab.diary.diary.isSessionExpired)
            XCTAssertTrue(store.state.diaryTab.diary.deletions.isStopped)
            XCTAssertFalse(store.state.diaryTab.diary.rowWorkStopped)
            XCTAssertFalse(store.state.isEndingSession)
            let before = store.state
            await store.send(.feature(captured!))
            XCTAssertEqual(store.state, before, "Expiry alone must reject the already-emitted mutation delegate.")
            XCTAssertNil(store.state.diaryTab.diary.rowFailure)
            XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs.isEmpty)
            XCTAssertEqual(store.state.diaryTab.diary.diary.completedFetchCount, 0)
            let calls = await gate.calls
            XCTAssertEqual(calls.count, boundary == 1 || boundary == 2 || boundary == 4 ? 1 : 0)
            await store.send(.feature(expiry!)) {
                $0.isEndingSession = true
                $0.toast = nil
                $0.pendingRestoreDeletionID = nil
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.stopRowWork))) = action {
                    return true
                }
                return false
            } assert: { $0.diaryTab.diary.rowWorkStopped = true }
            await store.receive { action in
                if case .feature(.delegate(.sessionExpired(
                    selectedDate: intent.date, generation: 7, reason: .expired,
                ))) = action {
                    return true
                }
                return false
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.deletions(.expire)))) = action {
                    return true
                }
                return false
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = action {
                    return true
                }
                return false
            }
            await store.finish()
            return
        }
        if cleanup == 1 {
            await store.send(.feature(.dismissTapped)) { $0.pendingRestoreDeletionID = nil }
        } else {
            let action: WindowRoot.Action = cleanup == 2
                ? .diaryTab(.delegate(.sessionExpired(selectedDate: intent.date))) : .signOut
            await store.send(.feature(action)) {
                $0.isEndingSession = true
                $0.toast = nil
                $0.pendingRestoreDeletionID = nil
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.stopRowWork))) = action {
                    return true
                }
                return false
            } assert: { $0.diaryTab.diary.rowWorkStopped = true }
            if cleanup == 2 {
                await store.receive { action in
                    if case .feature(.delegate(.sessionExpired(
                        selectedDate: intent.date, generation: 7, reason: .expired,
                    ))) = action {
                        return true
                    }
                    return false
                }
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.deletions(.expire)))) = action {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.deletions.isStopped = true
                $0.diaryTab.diary.deletions.records = []
            }
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.rowActions(.expire)))) = action {
                    return true
                }
                return false
            } assert: {
                $0.diaryTab.diary.rowActions.isStopped = true
                $0.diaryTab.diary.rowActions.inFlight = [:]
            }
        }
        await store.send(.feature(captured!))
        XCTAssertNil(store.state.toast)
        XCTAssertNil(store.state.pendingRestoreDeletionID)
        XCTAssertNil(store.state.diaryTab.diary.rowFailure)
        XCTAssertTrue(store.state.diaryTab.diary.diary.deletedIDs.isEmpty)
        XCTAssertEqual(store.state.diaryTab.diary.diary.completedFetchCount, 0)
        await store.finish()
    }

    func testMoveFanoutKeepsBusyUntilLocalApplyAndReadsVisibleDateOnce() async {
        let story = DiaryRowActionWindowStory()
        let intent = await story.move()
        XCTAssertEqual(story.diary.displayedDay?.logs.first?.mealSlot, .breakfast)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 800)
        XCTAssertEqual(story.diary.busyLogIDs, [intent.logID])
        XCTAssertEqual(story.diary.diary.completedFetchCount, 0)
        let beforeReads = await story.reads.dates
        XCTAssertTrue(beforeReads.isEmpty)

        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        await story.finishMove(intent, returned: returned)
        XCTAssertEqual(story.diary.displayedDay?.logs.first?.mealSlot, .lunch)
        XCTAssertFalse(story.diary.busyLogIDs.contains(intent.logID))
        XCTAssertNil(story.diary.rowFailure)
        XCTAssertNil(story.diary.diary.mutationNotice)
        XCTAssertEqual(story.store.state.toast?.kind, .moved(.lunch))
        XCTAssertEqual(story.store.state.toast?.actionTitle, nil)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 8)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 800)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
        let dates = await story.reads.dates
        XCTAssertEqual(dates, [DiaryDeleteTestFixture.history])
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testMoveSettlementRejectsUnrelatedApplicationsAndBusyEntriesWithRefreshHeld() async throws {
        let gate = DiaryRowActionTestGate()
        let reads = DiaryDeleteReadGate()
        let store = TestStore(initialState: DiaryTab.State(
            sessionGeneration: 7, accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today, diary: DiaryDeleteTestFixture.diary,
        )) {
            DiaryDeleteMailbox(base: DiaryTab()) {
                switch $0 {
                case .diary(.diary(.applySavedLog)), .diary(.rowActions(.settled)):
                    true
                default: false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryRowActionsClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in await reads.fetch(date) })
        }
        let intent = DiaryMoveIntent(
            id: UUID(0), logID: "hist-log-001", date: DiaryDeleteTestFixture.history,
            foodName: DiaryDeleteTestFixture.day.logs[0].title, toSlot: .lunch,
        )
        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        let mapped = CalCoStoreMapping.diaryLog(from: returned)
        await store.send(.feature(.diary(.moveRow(id: intent.logID, toSlot: .lunch))))
        await store.receive {
            if case .feature(.diary(.rowActions(.move(intent)))) = $0 {
                true
            } else {
                false
            }
        }
        assert: {
            $0.diary.rowActions.inFlight[intent.logID] = .init(intent: .move(intent), awaitingApply: false)
        }
        await gate.waitForCalls(1)
        await gate.resolve(intent.id, .success(returned))
        await store.receive {
            if case .feature(.diary(.rowActions(.completed))) = $0 {
                true
            } else {
                false
            }
        } assert: { $0.diary.rowActions.inFlight[intent.logID]?.awaitingApply = true }
        await store.receive {
            if case .feature(.diary(.rowActions(.delegate(.moved)))) = $0 {
                true
            } else {
                false
            }
        }
        await store.receive {
            if case .feature(.diary(.delegate(.logMoved))) = $0 {
                true
            } else {
                false
            }
        }
        await store.receive {
            if case let .feature(.applyAuthoritativeMutation(delivery)) = $0 {
                return delivery == DiaryMutationDelivery(generation: 7, logs: [returned])
            }
            return false
        }
        await store.receive {
            if case .feature(.diary(.highlightLog)) = $0 {
                true
            } else {
                false
            }
        } assert: {
            $0.diary.highlightedLogID = intent.logID
            $0.diary.highlightTargetDate = intent.date
            $0.diary.highlightRevision = UUID(1)
        }
        await store.receive {
            if case .feature(.delegate(.logMoved)) = $0 {
                true
            } else {
                false
            }
        }
        await store.receive {
            if case .feature(.diary(.latest(.invalidateCachedSuggestions))) = $0 {
                true
            } else {
                false
            }
        }
        await store.receive {
            if case .feature(.diary(.diary(.invalidateCachedDay))) = $0 {
                true
            } else {
                false
            }
        } assert: { $0.diary.diary.cache = $0.diary.diary.cache.invalidate(intent.date) }
        var application: DiaryTab.Action?
        await store.receive {
            guard case let .held(actual) = $0,
                  case .diary(.diary(.applySavedLog)) = actual else { return false }
            application = actual
            return true
        }
        await store.receive {
            if case .feature(.diary(.diary(.refresh))) = $0 {
                true
            } else {
                false
            }
        } assert: { DiaryDeleteWindowStory.beginRead(&$0.diary.diary) }
        await reads.waitForCalls(1)
        await store.send(.feature(.diary(.diary(.applySavedLog(
            generation: 6, log: mapped, replacingID: intent.logID, onDate: intent.date,
        )))))
        let wrongDate = DiaryDeleteTestFixture.today
        await store.send(.feature(.diary(.diary(.applySavedLog(
            generation: 7, log: mapped, replacingID: intent.logID, onDate: wrongDate,
        ))))) {
            DiaryRowActionWindowStory.applySaved(&$0.diary, log: mapped, replacingID: intent.logID, onDate: wrongDate)
        }
        let other = DiaryDeleteTestFixture.day.logs[1]
        await store.send(.feature(.diary(.diary(.applySavedLog(
            generation: 7, log: other, replacingID: other.id, onDate: intent.date,
        ))))) {
            DiaryRowActionWindowStory.applySaved(&$0.diary, log: other, replacingID: other.id, onDate: intent.date)
        }
        try await store.send(.feature(XCTUnwrap(application))) {
            DiaryRowActionWindowStory.applySaved(&$0.diary, log: mapped, replacingID: intent.logID, onDate: intent.date)
        }
        var settlement: DiaryTab.Action?
        await store.receive {
            guard case let .held(actual) = $0,
                  case .diary(.rowActions(.settled)) = actual else { return false }
            settlement = actual
            return true
        }
        XCTAssertEqual(store.state.diary.displayedDay?.logs.first?.mealSlot, .lunch)
        XCTAssertTrue(store.state.diary.busyLogIDs.contains(intent.logID))
        for action in [
            DiaryDay.Action.diary(.delegate(.openLogEditor(id: intent.logID, date: intent.date, generation: 7))),
            .deleteRow(id: intent.logID), .moveRow(id: intent.logID, toSlot: .dinner), .copyRow(id: intent.logID),
        ] {
            await store.send(.feature(.diary(action)))
        }
        XCTAssertTrue(store.state.path.isEmpty)
        XCTAssertTrue(store.state.diary.deletions.records.isEmpty)
        let calls = await gate.calls.count
        XCTAssertEqual(calls, 1)
        try await store.send(.feature(XCTUnwrap(settlement))) {
            $0.diary.rowActions.inFlight[intent.logID] = nil
        }
        XCTAssertFalse(store.state.diary.busyLogIDs.contains(intent.logID))
        XCTAssertEqual(store.state.diary.diary.completedFetchCount, 0, "Settlement must not wait for GET.")
        guard case let .inFlight(token) = store.state.diary.diary.cache.entry(for: intent.date) else {
            return XCTFail("Expected the refresh GET to remain held.")
        }
        let day = DiaryRowActionWindowStory.movedDay(returned, replacing: intent.logID)
        await reads.resolve(0, day: day)
        await store.receive {
            if case .feature(.diary(.diary(.diaryReceived))) = $0 {
                true
            } else {
                false
            }
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.settling(intent.date, token: token, result: .success(day))!
            $0.diary.diary.phase = .loaded(day: day, activity: .settled)
            $0.diary.diary.savedLogOverrides[intent.date] = nil
            $0.diary.diary.completedFetchCount = 1
            $0.diary.diary.knownPrefs = day.prefs
        }
        await store.finish()
    }

    func testCopyRetryRetainsCapturedIntentAcrossTodayRollover() async {
        let story = DiaryRowActionWindowStory()
        let intent = await story.copy()
        XCTAssertEqual(intent.sourceLogID, "hist-log-001")
        XCTAssertEqual(intent.sourceDate, DiaryDeleteTestFixture.history)
        XCTAssertEqual(intent.destinationDate, DiaryDeleteTestFixture.today)
        XCTAssertEqual(intent.mealSlot, .breakfast)
        XCTAssertEqual(intent.item, ItemReference(itemType: .product, id: "food-0"))
        XCTAssertEqual(intent.quantity, NutritionQuantity(amount: "100", unit: "g"))
        XCTAssertEqual(intent.notes, "Native QA historical breakfast")
        XCTAssertEqual(intent.timeZone, TimeZone.current.identifier)
        let firstCalls = await story.gate.calls.count
        XCTAssertEqual(firstCalls, 1)

        await story.store.send(.diaryTab(.diary(.copyRow(id: intent.sourceLogID))))
        await story.gate.waitForCalls(1)
        let duplicateCalls = await story.gate.calls.count
        XCTAssertEqual(duplicateCalls, 1)

        await story.gate.resolve(intent.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: intent.id, logID: intent.sourceLogID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.sourceLogID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.copy(intent))))) {
            $0.diaryTab.diary.rowFailure = .copy(intent)
        }
        await story.clock.advance(by: .seconds(30))
        let afterFailure = await story.gate.calls.count
        XCTAssertEqual(afterFailure, 1, "A copy failure must not auto-retry.")

        let nextToday = DiaryDeleteTestFixture.today.addingDays(1)
        await story.store.send(.diaryTab(.todayChanged(nextToday))) {
            $0.diaryTab.today = nextToday
        }
        await story.receiveDay(.diary(.foregroundRefresh(newToday: nextToday))) {
            $0.diaryTab.diary.diary.today = nextToday
        }
        await story.receiveDay(.latest(.contextChanged(
            date: DiaryDeleteTestFixture.history, today: nextToday,
        ))) {
            $0.diaryTab.diary.latest.today = nextToday
            $0.diaryTab.diary.latest.phase = .idle(destinationDate: DiaryDeleteTestFixture.history)
        }
        await story.select(nextToday)
        XCTAssertEqual(story.diary.rowFailure, .copy(intent))

        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.rowActions(.copy(intent))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.sourceLogID] = .init(
                intent: .copy(intent), awaitingApply: false,
            )
        }
        await story.gate.waitForCalls(2)
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let afterDuplicateRetry = await story.gate.calls.count
        XCTAssertEqual(afterDuplicateRetry, 2, "Duplicate Retry must not issue a third copy.")
        let calls = await story.gate.calls
        XCTAssertEqual(calls.last?.copy, intent)
        XCTAssertEqual(calls.last?.context.ownerID, intent.id)

        let created = FoodLog(
            id: "copied-rollover",
            logDate: intent.destinationDate,
            mealSlot: intent.mealSlot,
            item: .product(ProductLogItemSnapshot(id: "food-0", name: "Historical Oats")),
            quantity: intent.quantity,
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "100", unit: "kcal"),
            ],
        )
        await story.finishCopy(intent, created: created)
        XCTAssertEqual(story.store.state.toast?.kind, .copied)
        XCTAssertEqual(story.store.state.toast?.actionTitle, "Undo")

        await story.select(DiaryDeleteTestFixture.history)
        let fresh = await story.copy()
        XCTAssertNotEqual(fresh.id, intent.id)
        XCTAssertNotEqual(fresh.idempotencyKey, intent.idempotencyKey)
        XCTAssertEqual(fresh.destinationDate, nextToday)
        XCTAssertEqual(fresh.timeZone, intent.timeZone)
        await story.gate.resolve(fresh.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: fresh.id, logID: fresh.sourceLogID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[fresh.sourceLogID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.copy(fresh))))) {
            $0.diaryTab.diary.rowFailure = .copy(fresh)
        }
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.store.send(.diaryTab(.diary(.dismissRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.finish()
    }

    func testMoveTargetsAndCopyEligibilityMatchEnabledSlotsAndItemReference() {
        let base = DiaryDeleteTestFixture.day.logs[0]
        for mask in 0 ..< (1 << MealSlot.allCases.count) {
            let enabled = Set(MealSlot.allCases.enumerated().compactMap { index, slot in
                mask & (1 << index) != 0 ? slot : nil
            })
            for current in MealSlot.allCases.map(Optional.some) + [nil] {
                let row = DiaryLog(id: "target", mealSlot: current, title: "Target")
                let prefs = DiaryPrefs(enabledSlots: enabled)
                let expected = MealSlot.allCases.filter { enabled.contains($0) && $0 != current }
                XCTAssertEqual(DiaryRowActionRules.moveTargets(for: row, prefs: prefs), expected)
            }
        }
        let unslotted = DiaryLog(id: "unslotted", title: "Ad hoc", quantity: NutritionQuantity(amount: "1", unit: "g"))
        XCTAssertEqual(
            DiaryRowActionRules.moveTargets(
                for: unslotted,
                prefs: DiaryPrefs(enabledSlots: [.lunch, .snack]),
            ),
            [.lunch, .snack],
        )
        XCTAssertTrue(DiaryRowActionRules.canCopy(
            base, selectedDate: DiaryDeleteTestFixture.history, today: DiaryDeleteTestFixture.today,
        ))
        XCTAssertFalse(DiaryRowActionRules.canCopy(
            base, selectedDate: DiaryDeleteTestFixture.today, today: DiaryDeleteTestFixture.today,
        ))
        let adHoc = DiaryLog(id: "ad-hoc", title: "Ad hoc", quantity: NutritionQuantity(amount: "1", unit: "g"))
        XCTAssertFalse(DiaryRowActionRules.canCopy(
            adHoc, selectedDate: DiaryDeleteTestFixture.history, today: DiaryDeleteTestFixture.today,
        ))
        let noQuantity = DiaryLog(
            id: "no-quantity",
            title: "No quantity",
            itemReference: ItemReference(itemType: .product, id: "food-1"),
        )
        XCTAssertFalse(DiaryRowActionRules.canCopy(
            noQuantity, selectedDate: DiaryDeleteTestFixture.history, today: DiaryDeleteTestFixture.today,
        ))
        let meal = DiaryLog(
            id: "meal", title: "Meal", quantity: NutritionQuantity(amount: "100", unit: "g"),
            itemReference: ItemReference(itemType: .meal, id: "qa-meal-1"),
        )
        XCTAssertTrue(DiaryRowActionRules.canCopy(
            meal, selectedDate: DiaryDeleteTestFixture.history, today: DiaryDeleteTestFixture.today,
        ))
    }

    func testParentEntriesRejectStaleMenusBusyRowsAndStoppedWork() async {
        let story = DiaryRowActionWindowStory()
        let move = await story.move()
        XCTAssertEqual(story.diary.busyLogIDs, [move.logID])

        await story.store.send(.diaryTab(.diary(.diary(.delegate(.openLogEditor(
            id: move.logID, date: DiaryDeleteTestFixture.history, generation: 7,
        ))))))
        XCTAssertTrue(story.store.state.diaryTab.path.isEmpty)

        await story.store.send(.diaryTab(.diary(.deleteRow(id: move.logID))))
        await story.store.send(.diaryTab(.diary(.copyRow(id: move.logID))))
        await story.store.send(.diaryTab(.diary(.moveRow(id: move.logID, toSlot: .dinner))))
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        XCTAssertEqual(story.diary.deletions.records.count, 0)
        XCTAssertEqual(story.diary.rowActions.inFlight[move.logID]?.intent, .move(move))
        let busyCalls = await story.gate.calls.count
        XCTAssertEqual(busyCalls, 1)

        let deleted = await story.delete(2)
        await story.store.send(.diaryTab(.diary(.moveRow(id: deleted.intent.logID, toSlot: .dinner))))
        await story.store.send(.diaryTab(.diary(.copyRow(id: deleted.intent.logID))))
        await story.store.send(.diaryTab(.diary(.deleteRow(id: deleted.intent.logID))))
        XCTAssertEqual(story.diary.deletions.undoableID, deleted.id)
        let deleteCalls = await story.deleteGate.calls.count
        XCTAssertEqual(deleteCalls, 0)
        let independentCalls = await gateCount(story)
        XCTAssertEqual(independentCalls, 1)

        await story.gate.resolve(move.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: move.id, logID: move.logID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.move(move))))) {
            $0.diaryTab.diary.rowFailure = .move(move)
        }

        await story.store.send(.diaryTab(.diary(.moveRow(id: "missing-log", toSlot: .lunch))))
        await story.store.send(.diaryTab(.diary(.moveRow(id: move.logID, toSlot: .breakfast))))
        XCTAssertEqual(story.diary.rowActions.inFlight.count, 0)
        let guardCalls = await gateCount(story)
        XCTAssertEqual(guardCalls, 1)

        await story.select(DiaryDeleteTestFixture.today, settle: false)
        XCTAssertEqual(story.diary.rowFailure, .move(move))
        for entry in [
            DiaryDay.Action.moveRow(id: move.logID, toSlot: .lunch),
            .copyRow(id: move.logID), .deleteRow(id: move.logID), .retryRowFailure,
        ] {
            await story.store.send(.diaryTab(.diary(entry)))
        }
        XCTAssertEqual(story.diary.rowFailure, .move(move))
        XCTAssertTrue(story.diary.rowActions.inFlight.isEmpty)
        await story.finishRead(day: DiaryDaySnapshot(date: DiaryDeleteTestFixture.today))
        await story.select(DiaryDeleteTestFixture.history)

        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.rowActions(.move(move))) {
            $0.diaryTab.diary.rowActions.inFlight[move.logID] = .init(
                intent: .move(move), awaitingApply: false,
            )
        }
        await story.gate.waitForCalls(2)
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let retried = await story.gate.calls.count
        XCTAssertEqual(retried, 2)

        await story.select(DiaryDeleteTestFixture.today, settle: false)
        await story.store.send(.diaryTab(.diary(.moveRow(id: deleted.intent.logID, toSlot: .dinner))))
        await story.store.send(.diaryTab(.diary(.copyRow(id: deleted.intent.logID))))
        await story.store.send(.diaryTab(.diary(.deleteRow(id: deleted.intent.logID))))
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let changingCalls = await gateCount(story)
        XCTAssertEqual(changingCalls, 2)
        XCTAssertEqual(story.diary.rowActions.inFlight[move.logID]?.intent, .move(move))
        await story.finishRead(day: DiaryDaySnapshot(date: DiaryDeleteTestFixture.today))

        await story.gate.resolve(move.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: move.id, logID: move.logID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.move(move))))) {
            $0.diaryTab.diary.rowFailure = .move(move)
        }

        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.rowActions(.move(move))) {
            $0.diaryTab.diary.rowActions.inFlight[move.logID] = .init(
                intent: .move(move), awaitingApply: false,
            )
        }
        await story.gate.waitForCalls(3)
        await story.gate.resolve(move.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: move.id, logID: move.logID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.move(move))))) {
            $0.diaryTab.diary.rowFailure = .move(move)
        }

        var todayDiary = DiaryDeleteTestFixture.diary
        todayDiary.diary.today = DiaryDeleteTestFixture.history
        let todayStory = DiaryRowActionWindowStory(
            today: DiaryDeleteTestFixture.history, diary: todayDiary,
        )
        await todayStory.store.send(.diaryTab(.diary(.copyRow(id: "hist-log-001"))))
        let todayCalls = await todayStory.gate.calls.count
        XCTAssertEqual(todayCalls, 0)
        await todayStory.finish()

        await story.store.send(.diaryTab(.diary(.stopRowWork))) {
            $0.diaryTab.diary.rowWorkStopped = true
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.deletions(.expire)) {
            $0.diaryTab.diary.deletions.isStopped = true
            $0.diaryTab.diary.deletions.records = []
        }
        await story.receiveDay(.rowActions(.expire)) {
            $0.diaryTab.diary.rowActions.isStopped = true
            $0.diaryTab.diary.rowActions.inFlight = [:]
        }
        await story.store.send(.diaryTab(.diary(.moveRow(id: "hist-log-004", toSlot: .lunch))))
        await story.store.send(.diaryTab(.diary(.copyRow(id: "hist-log-004"))))
        await story.store.send(.diaryTab(.diary(.deleteRow(id: "hist-log-004"))))
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let stoppedCalls = await gateCount(story)
        XCTAssertEqual(stoppedCalls, 3)
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.receiveDay(.deletions(.commit(deleted.id)))
        await story.finish()
    }

    private func gateCount(_ story: DiaryRowActionWindowStory) async -> Int {
        await story.gate.calls.count
    }

    func testFreshParentEntriesRejectDisabledMoveAndUncopyableRows() async {
        let history = DiaryDeleteTestFixture.history
        let rows = [
            DiaryDeleteTestFixture.day.logs[0],
            DiaryLog(id: "ad-hoc", mealSlot: .breakfast, title: "Ad hoc",
                     quantity: NutritionQuantity(amount: "100", unit: "g")),
            DiaryLog(id: "no-quantity", mealSlot: .breakfast, title: "No quantity",
                     itemReference: ItemReference(itemType: .product, id: "food-0")),
        ]
        let snapshot = DiaryDaySnapshot(
            date: history, logs: rows, prefs: DiaryPrefs(enabledSlots: [.breakfast]),
        )
        var diary = DiaryDeleteTestFixture.diary
        diary.diary.phase = .loaded(day: snapshot, activity: .settled)
        diary.diary.cache = diary.diary.cache.invalidate(history).seed(history, value: snapshot)
        let story = DiaryRowActionWindowStory(diary: diary)
        await story.store.send(.diaryTab(.diary(.moveRow(id: rows[0].id, toSlot: .lunch))))
        for row in rows.dropFirst() {
            await story.store.send(.diaryTab(.diary(.copyRow(id: row.id))))
        }
        XCTAssertTrue(story.diary.busyLogIDs.isEmpty)
        let calls = await story.gate.calls.count
        let deletes = await story.deleteGate.calls.count
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(deletes, 0)
        await story.finish()
    }

    func testParentEntriesRejectDeletionOwnedRowThroughCommitAndAwaitingApply() async {
        let gate = DiaryDeleteTestGate()
        let store = TestStore(initialState: DiaryDeleteTestFixture.diary) {
            DiaryDeleteMailbox(base: DiaryDay()) {
                if case .deletions(.delegate(.committed)) = $0 {
                    true
                } else {
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.logUndoClient = gate.client
        }
        let row = DiaryDeleteTestFixture.day.logs[0]
        let intent = DiaryDeleteIntent(
            logID: row.id,
            date: DiaryDeleteTestFixture.history,
            foodName: row.title,
            log: row,
        )
        await store.send(.feature(.deleteRow(id: row.id)))
        await store.receive {
            if case .feature(.deletions(.delete)) = $0 {
                true
            } else {
                false
            }
        } assert: { $0.deletions.records = [.init(id: UUID(0), intent: intent, phase: .undoable)] }
        await store.receive {
            if case .feature(.deletions(.delegate(.started))) = $0 {
                true
            } else {
                false
            }
        }
        await store.receive {
            if case .feature(.delegate(.deletionStarted)) = $0 {
                true
            } else {
                false
            }
        }
        await store.send(.feature(.deletions(.commit(UUID(0))))) {
            $0.deletions.records[0].phase = .committing
        }
        await gate.waitForCalls(1)
        for awaiting in [false, true] {
            if awaiting {
                await gate.resolve(UUID(0), .success(.deleted))
                await store.receive {
                    if case .feature(.deletions(.completed)) = $0 {
                        true
                    } else {
                        false
                    }
                } assert: { $0.deletions.records[0].phase = .awaitingApply }
                await store.receive {
                    if case .held(.deletions(.delegate(.committed))) = $0 {
                        true
                    } else {
                        false
                    }
                }
            }
            for entry in [
                DiaryDay.Action.moveRow(id: row.id, toSlot: .lunch), .copyRow(id: row.id), .deleteRow(id: row.id),
                .diary(.delegate(.openLogEditor(id: row.id, date: intent.date, generation: 7))),
            ] {
                await store.send(.feature(entry))
            }
            XCTAssertEqual(store.state.busyLogIDs, [row.id])
            XCTAssertTrue(store.state.rowActions.inFlight.isEmpty)
        }
        let calls = await gate.calls.count
        XCTAssertEqual(calls, 1)
        await store.send(.feature(.stopRowWork)) { $0.rowWorkStopped = true }
        await store.receive {
            if case .feature(.deletions(.expire)) = $0 {
                true
            } else {
                false
            }
        }
        assert: { $0.deletions.isStopped = true; $0.deletions.records = [] }
        await store.receive {
            if case .feature(.rowActions(.expire)) = $0 {
                true
            } else {
                false
            }
        }
        assert: { $0.rowActions.isStopped = true }
        await store.finish()
    }

    func testQueuedHighlightAfterDeleteDoesNotResurrectOnUndo() async {
        let story = DiaryRowActionWindowStory()
        let deleted = await story.delete()
        await story.store.send(.diaryTab(.diary(.highlightLog(
            id: deleted.intent.logID, date: deleted.intent.date,
        ))))
        XCTAssertNil(story.diary.highlightedLogID)
        await story.store.send(.undoTapped) {
            $0.toast = nil
            $0.pendingRestoreDeletionID = deleted.id
        }
        await story.receiveDay(.deletions(.restore(deleted.id))) {
            $0.diaryTab.diary.deletions.records = []
        }
        await story.receiveDay(.deletions(.delegate(.restored(id: deleted.id, intent: deleted.intent))))
        await story.receiveDay(.delegate(.deletionRestored(id: deleted.id, intent: deleted.intent)))
        let toastID = UUID(story.nextID)
        story.nextID += 1
        await story.receiveTab(.logDeleteRestored(id: deleted.id, intent: deleted.intent)) {
            $0.pendingRestoreDeletionID = nil
            $0.toast = LogToast(
                id: toastID, ownerID: deleted.id, logID: deleted.intent.logID,
                date: deleted.intent.date, generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: deleted.intent.foodName, phase: .shown, kind: .restored,
            )
        }
        XCTAssertEqual(story.diary.displayedDay?.logs.count, 8)
        XCTAssertNil(story.diary.highlightedLogID)
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testMoveHighlightStartsAfterVisibleScrollAndRejectsOldRevision() async throws {
        let story = DiaryRowActionWindowStory()
        let first = await story.move(to: .lateNightSnack)
        let returned = DiaryRowActionFixture.returned(slot: .lateNightSnack)
        await story.finishMove(first, returned: returned)
        let firstRevision = try XCTUnwrap(story.diary.highlightRevision)
        XCTAssertEqual(story.diary.highlightedLogID, first.logID)
        await story.clock.advance(by: .seconds(3))
        XCTAssertEqual(story.diary.highlightedLogID, first.logID)
        XCTAssertFalse(story.diary.highlightTimerArmed)
        await story.store.send(.diaryTab(.diary(.highlightScrollCompleted(
            id: first.logID, revision: firstRevision,
        )))) {
            $0.diaryTab.diary.highlightTimerArmed = true
        }
        await story.clock.advance(by: .milliseconds(1999))
        XCTAssertEqual(story.diary.highlightedLogID, first.logID)
        await story.clock.advance(by: .milliseconds(1))
        await story.receiveDay(.clearHighlight(id: first.logID, revision: firstRevision)) {
            $0.diaryTab.diary.highlightedLogID = nil
            $0.diaryTab.diary.highlightTargetDate = nil
            $0.diaryTab.diary.highlightRevision = nil
            $0.diaryTab.diary.highlightTimerArmed = false
        }

        let second = await story.move(1, to: .dinner)
        let secondReturned = DiaryRowActionFixture.returned(1, slot: .dinner)
        await story.finishMove(second, returned: secondReturned)
        let secondRevision = try XCTUnwrap(story.diary.highlightRevision)
        XCTAssertNotEqual(firstRevision, secondRevision)
        XCTAssertEqual(story.diary.highlightedLogID, second.logID)
        await story.store.send(.diaryTab(.diary(.highlightScrollCompleted(
            id: first.logID, revision: firstRevision,
        ))))
        await story.store.send(.diaryTab(.diary(.clearHighlight(
            id: first.logID, revision: firstRevision,
        ))))
        XCTAssertEqual(story.diary.highlightedLogID, second.logID)
        XCTAssertEqual(story.diary.highlightRevision, secondRevision)
        await story.store.send(.diaryTab(.diary(.highlightScrollCompleted(
            id: second.logID, revision: secondRevision,
        )))) {
            $0.diaryTab.diary.highlightTimerArmed = true
        }
        await story.clock.advance(by: .seconds(2))
        await story.receiveDay(.clearHighlight(id: second.logID, revision: secondRevision)) {
            $0.diaryTab.diary.highlightedLogID = nil
            $0.diaryTab.diary.highlightTargetDate = nil
            $0.diaryTab.diary.highlightRevision = nil
            $0.diaryTab.diary.highlightTimerArmed = false
        }
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testMoveCompletionAfterDateChangeUpdatesOwnerWithoutWrongDayHighlight() async {
        let prewrite = DiaryRowActionWindowStory()
        await prewrite.refresh()
        guard case let .inFlight(prewriteToken) = prewrite.diary.diary.cache.entry(
            for: DiaryDeleteTestFixture.history,
        ) else {
            return XCTFail("Missing prewrite GET token.")
        }
        let prewriteMove = await prewrite.move()
        let authoritative = DiaryRowActionFixture.returned(slot: .lunch)
        await prewrite.finishMove(prewriteMove, returned: authoritative, settleRead: false)
        await prewrite.reads.waitForCalls(2)
        XCTAssertNotEqual(
            prewrite.diary.diary.cache.entry(for: prewriteMove.date), .inFlight(prewriteToken),
            "The real fanout must retire the prewrite token.",
        )
        await prewrite.reads.resolve(0, day: DiaryDeleteTestFixture.day)
        await prewrite.store.send(.diaryTab(.diary(.diary(.diaryReceived(
            generation: 7, requestDate: prewriteMove.date, token: prewriteToken, day: DiaryDeleteTestFixture.day,
        )))))
        XCTAssertEqual(prewrite.diary.displayedDay?.logs.first?.mealSlot, .lunch)
        XCTAssertEqual(prewrite.diary.diary.completedFetchCount, 0)
        await prewrite.finishRead(day: DiaryRowActionWindowStory.movedDay(authoritative, replacing: prewriteMove.logID))
        XCTAssertEqual(prewrite.diary.diary.completedFetchCount, 1)
        await prewrite.store.send(.dismissTapped) { $0.toast = nil }
        await prewrite.finish()

        let story = DiaryRowActionWindowStory()
        await story.refresh()
        guard case let .inFlight(staleToken) = story.diary.diary.cache.entry(for: DiaryDeleteTestFixture.history) else {
            return XCTFail("Expected the real prewrite H request token.")
        }
        let intent = await story.move()
        await story.select(DiaryDeleteTestFixture.today)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.isEmpty, true)
        let readsBefore = await story.reads.dates
        XCTAssertEqual(readsBefore, [DiaryDeleteTestFixture.history, DiaryDeleteTestFixture.today])

        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        await story.gate.resolve(intent.id, .success(returned))
        await story.receiveDay(.rowActions(.completed(
            intentID: intent.id, logID: intent.logID, .success(returned),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.logID]?.awaitingApply = true
        }
        await story.receiveDay(.rowActions(.delegate(.moved(returned, intent))))
        await story.receiveDay(.delegate(.logMoved(returned, toSlot: .lunch)))
        await story.receiveMutation(DiaryMutationDelivery(generation: 7, logs: [returned]))
        let toastID = UUID(story.nextID)
        let ownerID = UUID(story.nextID + 1)
        story.nextID += 2
        await story.receiveTab(.logMoved(returned, toSlot: .lunch)) {
            $0.toast = LogToast(
                id: toastID, ownerID: ownerID, logID: returned.id, date: returned.logDate,
                generation: 7, accountID: DiaryDeleteTestFixture.account,
                foodName: returned.itemName, phase: .shown, kind: .moved(.lunch),
            )
        }
        await story.receiveDay(.latest(.invalidateCachedSuggestions(generation: 7)))
        await story.receiveDay(.diary(.invalidateCachedDay(
            generation: 7, date: DiaryDeleteTestFixture.history,
        )))
        let mapped = CalCoStoreMapping.diaryLog(from: returned)
        await story.receiveDay(.diary(.applySavedLog(
            generation: 7, log: mapped, replacingID: intent.logID, onDate: intent.date,
        ))) {
            DiaryRowActionWindowStory.applySaved(
                &$0.diaryTab.diary, log: mapped, replacingID: intent.logID, onDate: intent.date,
            )
        }
        await story.receiveDay(.rowActions(.settled(logID: intent.logID))) {
            $0.diaryTab.diary.rowActions.inFlight[intent.logID] = nil
        }
        XCTAssertNil(story.diary.highlightedLogID)
        XCTAssertNil(story.diary.diary.mutationNotice)
        XCTAssertEqual(story.diary.diary.visibleDay?.date, DiaryDeleteTestFixture.today)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 0)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
        let readsAfter = await story.reads.dates
        XCTAssertEqual(readsAfter, [DiaryDeleteTestFixture.history, DiaryDeleteTestFixture.today])
        XCTAssertNil(story.diary.rowFailure)
        await story.reads.resolve(0, day: DiaryDeleteTestFixture.day)
        await story.store.send(.diaryTab(.diary(.diary(.diaryReceived(
            generation: 7, requestDate: intent.date, token: staleToken, day: DiaryDeleteTestFixture.day,
        )))))
        XCTAssertEqual(story.diary.diary.savedLogOverrides[intent.date]?[intent.logID]?.mealSlot, .lunch)

        await story.select(DiaryDeleteTestFixture.history)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.first?.mealSlot, .lunch)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 8)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 800)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 2)
        let finalReads = await story.reads.dates
        XCTAssertEqual(finalReads, [
            DiaryDeleteTestFixture.history, DiaryDeleteTestFixture.today, DiaryDeleteTestFixture.history,
        ])
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testHistoricalCopyInvalidatesPreviouslyPopulatedToday() async {
        let today = DiaryDeleteTestFixture.today
        let todayLog = DiaryLog(
            id: "today-log-q", mealSlot: .breakfast, title: "Today Q",
            calories: 100, proteinG: 1, carbsG: 20, fatG: 0.5,
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            itemReference: ItemReference(itemType: .product, id: "today-q"),
        )
        let todaySnapshot = DiaryDaySnapshot(
            date: today, logs: [todayLog], goal: DiaryDeleteTestFixture.day.goal,
            prefs: DiaryDeleteTestFixture.day.prefs,
        )
        var entries = DiaryEntries.State(date: today, today: today, sessionGeneration: 7)
        entries.phase = .loaded(day: DiaryDaySnapshot(date: today), activity: .settled)
        let diary = DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(destinationDate: today, today: today, sessionGeneration: 7),
        )
        let story = DiaryRowActionWindowStory(today: today, diary: diary)
        await story.refresh()
        await story.finishRead(day: todaySnapshot)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.map(\.id), ["today-log-q"])

        await story.select(DiaryDeleteTestFixture.history)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 8)
        let intent = await story.copy()
        let created = FoodLog(
            id: "created-log-0",
            logDate: today,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-0", name: "Historical Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "100", unit: "kcal"),
            ],
        )
        await story.finishCopy(intent, created: created)
        XCTAssertEqual(story.store.state.toast?.kind, .copied)
        XCTAssertNil(story.diary.highlightedLogID)
        XCTAssertEqual(story.diary.diary.visibleDay?.date, DiaryDeleteTestFixture.history)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 8)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 800)
        let afterCopy = await story.reads.dates
        XCTAssertEqual(afterCopy, [today, DiaryDeleteTestFixture.history])

        let copiedDay = DiaryDaySnapshot(
            date: today, logs: [todayLog, CalCoStoreMapping.diaryLog(from: created)],
            goal: DiaryDeleteTestFixture.day.goal, prefs: DiaryDeleteTestFixture.day.prefs,
        )
        await story.select(today, settle: false)
        await story.finishRead(day: copiedDay)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.map(\.id), ["today-log-q", "created-log-0"])
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.reduce(0) { $0 + $1.calories }, 200)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 3)
        let finalReads = await story.reads.dates
        XCTAssertEqual(finalReads, [today, DiaryDeleteTestFixture.history, today])
        XCTAssertEqual(copiedDay.logs.count, 2)
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testAlternatingDeleteMoveDeleteFailuresHaveOneRecoveryOwner() async {
        let story = DiaryRowActionWindowStory()
        let first = await story.delete(0)
        await story.dismissDeletedToast(id: first.id)
        await story.deleteGate.waitForCalls(1)
        await story.deleteGate.resolve(first.id, .failure(.requestFailed))
        await story.receiveDay(.deletions(.completed(first.id, .failure(.requestFailed)))) {
            $0.diaryTab.diary.deletions.records = []
        }
        await story.receiveDay(.deletions(.delegate(.failed(first.intent)))) {
            $0.diaryTab.diary.rowFailure = .delete(first.intent)
        }

        let move = await story.move(1)
        await story.gate.resolve(move.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: move.id, logID: move.logID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.move(move))))) {
            $0.diaryTab.diary.rowFailure = .move(move)
        }

        let third = await story.delete(2)
        await story.dismissDeletedToast(id: third.id)
        await story.deleteGate.waitForCalls(2)
        await story.deleteGate.resolve(third.id, .failure(.requestFailed))
        await story.receiveDay(.deletions(.completed(third.id, .failure(.requestFailed)))) {
            $0.diaryTab.diary.deletions.records = []
        }
        await story.receiveDay(.deletions(.delegate(.failed(third.intent)))) {
            $0.diaryTab.diary.rowFailure = .delete(third.intent)
        }
        XCTAssertEqual(story.diary.rowFailure, .delete(third.intent))

        await story.store.send(.diaryTab(.diary(.dismissRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.clock.advance(by: .seconds(30))
        XCTAssertNil(story.diary.rowFailure)

        let copy = await story.copy(0)
        await story.gate.resolve(copy.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: copy.id, logID: copy.sourceLogID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[copy.sourceLogID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.copy(copy))))) {
            $0.diaryTab.diary.rowFailure = .copy(copy)
        }
        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.rowActions(.copy(copy))) {
            $0.diaryTab.diary.rowActions.inFlight[copy.sourceLogID] = .init(
                intent: .copy(copy), awaitingApply: false,
            )
        }
        let afterRetry = await story.gate.calls.count
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let afterDuplicate = await story.gate.calls.count
        XCTAssertEqual(afterRetry, afterDuplicate)
        await story.gate.resolve(copy.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: copy.id, logID: copy.sourceLogID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[copy.sourceLogID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.copy(copy))))) {
            $0.diaryTab.diary.rowFailure = .copy(copy)
        }

        await story.select(DiaryDeleteTestFixture.today, settle: false)
        XCTAssertEqual(story.diary.rowFailure, .copy(copy))
        await story.finishRead(day: DiaryDaySnapshot(date: DiaryDeleteTestFixture.today))
        XCTAssertEqual(story.diary.rowFailure, .copy(copy))

        await story.store.send(.diaryTab(.diary(.rowActions(.completed(
            intentID: UUID(999), logID: copy.sourceLogID, .failure(.requestFailed),
        )))))
        await story.store.send(.diaryTab(.diary(.deletions(.completed(
            UUID(999), .failure(.requestFailed),
        )))))
        XCTAssertEqual(story.diary.rowFailure, .copy(copy))
        await story.store.send(.diaryTab(.diary(.dismissRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.clock.advance(by: .seconds(30))
        XCTAssertNil(story.diary.rowFailure)
        await story.finish()
    }

    func testEditorPresentationRechecksBusyAndStoppedAfterDiaryApproval() async throws {
        let gate = DiaryRowActionTestGate()
        var state = DiaryTab.State(
            sessionGeneration: 7,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
            diary: DiaryDeleteTestFixture.diary,
        )
        state.diary.rowFailure = nil
        let store = TestStore(initialState: state) {
            DiaryDeleteMailbox(base: DiaryTab()) { action in
                if case .diary(.delegate(.openLogEditor)) = action {
                    return true
                }
                return false
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryRowActionsClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in
                DiaryDaySnapshot(date: date)
            })
        }
        let logID = "hist-log-001"
        await store.send(.feature(.diary(.diary(.delegate(.openLogEditor(
            id: logID, date: DiaryDeleteTestFixture.history, generation: 7,
        ))))))
        var captured: DiaryTab.Action?
        await store.receive { action in
            guard case let .held(actual) = action,
                  case .diary(.delegate(.openLogEditor(id: logID, date: _, generation: 7))) = actual
            else { return false }
            captured = actual
            return true
        }

        let intent = DiaryRowActionFixture.move()
        await store.send(.feature(.diary(.moveRow(id: logID, toSlot: .lunch))))
        await store.receive { action in
            if case .feature(.diary(.rowActions(.move(intent)))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.rowActions.inFlight[logID] = .init(intent: .move(intent), awaitingApply: false)
        }
        await gate.waitForCalls(1)
        try await store.send(.feature(XCTUnwrap(captured)))
        XCTAssertTrue(store.state.path.isEmpty, "A busy row must not present its editor after approval.")

        await store.send(.feature(.diary(.stopRowWork))) {
            $0.diary.rowWorkStopped = true
        }
        await store.receive { action in
            if case .feature(.diary(.deletions(.expire))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.deletions.isStopped = true
        }
        await store.receive { action in
            if case .feature(.diary(.rowActions(.expire))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.rowActions.isStopped = true
            $0.diary.rowActions.inFlight = [:]
        }
        try await store.send(.feature(XCTUnwrap(captured)))
        XCTAssertTrue(store.state.path.isEmpty, "Stopped work must not present its editor after approval.")
        await gate.waitForCancellations(1)
        await store.finish()

        let story = DiaryRowActionWindowStory()
        let move = await story.move()
        await story.finishMove(move, returned: DiaryRowActionFixture.returned(slot: .lunch))
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.first?.mealSlot, .lunch)
        await story.store.send(.diaryTab(.diary(.diary(.delegate(.openLogEditor(
            id: move.logID, date: DiaryDeleteTestFixture.history, generation: 7,
        ))))))
        let mapped = CalCoStoreMapping.diaryLog(from: DiaryRowActionFixture.returned(slot: .lunch))
        let editorID: StackElementID = 0
        await story.receiveDay(.delegate(.openLogEditor(
            id: move.logID, date: DiaryDeleteTestFixture.history, generation: 7,
        ))) {
            $0.diaryTab.path[id: editorID] = .logEditor(FoodLogEntry.State(
                log: mapped,
                date: DiaryDeleteTestFixture.history,
                accountID: DiaryDeleteTestFixture.account,
                sessionGeneration: 7,
                presentationID: UUID(4),
            ))
        }
        let editor = try XCTUnwrap(story.store.state.diaryTab.path.last)
        guard case let .logEditor(editorState) = editor else {
            return XCTFail("The row editor was not presented after settlement.")
        }
        XCTAssertEqual(editorState.mealSlot, .lunch)
        XCTAssertEqual(editorState.logID, move.logID)
        await story.store.send(.dismissTapped) { $0.toast = nil }
        await story.finish()
    }

    func testEveryUnauthorizedSourceExpiresAllHeldRowWorkOnce() async {
        for source in 0 ..< 4 {
            let failureIntent = DiaryDeleteTestFixture.intent(4)
            let story = DiaryRowActionWindowStory(
                failure: .delete(failureIntent),
                highlight: "hist-log-003",
            )
            let move = await story.move(0)
            let copy = await story.copy(2)
            let deletion = await story.delete(6)
            let action: DiaryDay.Action
            switch source {
            case 0:
                action = .diary(.delegate(.sessionExpired(
                    selectedDate: DiaryDeleteTestFixture.history, generation: 7,
                )))
            case 1:
                action = .latest(.delegate(.sessionExpired(
                    destinationDate: DiaryDeleteTestFixture.history, generation: 7,
                )))
            case 2:
                await story.dismissDeletedToast(id: deletion.id)
                await story.deleteGate.waitForCalls(1)
                await story.deleteGate.resolve(deletion.id, .failure(.sessionExpired))
                await story.receiveDay(.deletions(.completed(
                    deletion.id, .failure(.sessionExpired),
                ))) {
                    $0.diaryTab.diary.deletions.records = []
                }
                action = .deletions(.delegate(.sessionExpired(generation: 7)))
            default:
                await story.gate.resolve(move.id, .failure(.sessionExpired))
                await story.receiveDay(.rowActions(.completed(
                    intentID: move.id, logID: move.logID, .failure(.sessionExpired),
                ))) {
                    $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
                }
                action = .rowActions(.delegate(.sessionExpired(generation: 7)))
            }
            if source == 2 || source == 3 {
                await story.receiveDay(action) {
                    $0.diaryTab.diary.sessionExpiryForwarded = 7
                    $0.diaryTab.diary.rowFailure = nil
                    $0.diaryTab.diary.highlightedLogID = nil
                    $0.diaryTab.diary.highlightTargetDate = nil
                    $0.diaryTab.diary.highlightRevision = nil
                }
            } else {
                await story.store.send(.diaryTab(.diary(action))) {
                    $0.diaryTab.diary.sessionExpiryForwarded = 7
                    $0.diaryTab.diary.rowFailure = nil
                    $0.diaryTab.diary.highlightedLogID = nil
                    $0.diaryTab.diary.highlightTargetDate = nil
                    $0.diaryTab.diary.highlightRevision = nil
                }
            }
            await story.receiveDay(.diary(.expireSession)) {
                $0.diaryTab.diary.diary.cache = $0.diaryTab.diary.diary.cache.reset()
                $0.diaryTab.diary.diary.phase = .sessionExpired(
                    requestDate: DiaryDeleteTestFixture.history,
                )
            }
            await story.receiveDay(.latest(.expireSession)) {
                $0.diaryTab.diary.latest.cache = $0.diaryTab.diary.latest.cache.reset()
                $0.diaryTab.diary.latest.phase = .sessionExpired(
                    destinationDate: DiaryDeleteTestFixture.history,
                )
            }
            await story.receiveDay(.deletions(.expire)) {
                $0.diaryTab.diary.deletions.isStopped = true
                $0.diaryTab.diary.deletions.records = []
            }
            await story.receiveDay(.rowActions(.expire)) {
                $0.diaryTab.diary.rowActions.isStopped = true
                $0.diaryTab.diary.rowActions.inFlight = [:]
            }
            await story.receiveDay(.delegate(.sessionExpired(
                selectedDate: DiaryDeleteTestFixture.history, generation: 7,
            )))
            await story.receiveTab(.sessionExpired(selectedDate: DiaryDeleteTestFixture.history)) {
                $0.isEndingSession = true
                $0.toast = nil
            }
            await story.receiveDay(.stopRowWork) { $0.diaryTab.diary.rowWorkStopped = true }
            await story.store.receive(\.delegate, .sessionExpired(
                selectedDate: DiaryDeleteTestFixture.history,
                generation: 7,
                reason: .expired,
            ))
            await story.receiveDay(.deletions(.expire))
            await story.receiveDay(.rowActions(.expire))
            await story.gate.waitForCancellations(source == 3 ? 1 : 2)
            await story.store.send(.diaryTab(.diary(action)))
            await story.store.send(.diaryTab(.diary(.deletions(.delegate(
                .sessionExpired(generation: 6),
            )))))
            await story.store.send(.diaryTab(.diary(.rowActions(.delegate(
                .sessionExpired(generation: 6),
            )))))
            for delegate in [
                DiaryDay.Delegate.deletionStarted(
                    id: deletion.id, foodName: deletion.intent.foodName,
                    logID: deletion.intent.logID, date: deletion.intent.date,
                ),
                .deletionRestored(id: deletion.id, intent: deletion.intent),
                .deletionCommitted(id: deletion.id, intent: deletion.intent),
                .logMoved(DiaryRowActionFixture.returned(), toSlot: move.toSlot),
                .logCopied(DiaryRowActionFixture.created()),
            ] {
                await story.store.send(.diaryTab(.diary(.delegate(delegate))))
            }
            XCTAssertNil(story.diary.rowFailure)
            XCTAssertNil(story.diary.highlightedLogID)
            XCTAssertTrue(story.store.state.diaryTab.path.isEmpty)
            XCTAssertNil(story.store.state.toast)
            XCTAssertEqual(story.diary.diary.completedFetchCount, 0)
            let calls = await story.gate.calls.count
            XCTAssertEqual(calls, 2)
            await story.finish()
        }
    }

    func testQueuedRowRequestsAndDelegatesCannotRestartAfterCleanup() async throws {
        for entry in 0 ..< 4 {
            for cleanup in 0 ..< 2 {
                let move = DiaryRowActionFixture.move()
                let copy = DiaryRowActionFixture.copy()
                var diary = DiaryDeleteTestFixture.diary
                switch entry {
                case 2: diary.rowFailure = .move(move)
                case 3: diary.rowFailure = .copy(copy)
                default: break
                }
                let gate = DiaryRowActionTestGate()
                let store = TestStore(initialState: DiaryTab.State(
                    sessionGeneration: 7,
                    accountID: DiaryDeleteTestFixture.account,
                    today: DiaryDeleteTestFixture.today,
                    diary: diary,
                )) {
                    DiaryDeleteMailbox(base: DiaryTab()) { action in
                        switch action {
                        case .diary(.rowActions(.move)), .diary(.rowActions(.copy)):
                            true
                        default:
                            false
                        }
                    }
                } withDependencies: {
                    $0.uuid = .incrementing
                    $0.diaryRowActionsClient = gate.client
                    $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in
                        DiaryDaySnapshot(date: date)
                    })
                }
                switch entry {
                case 0:
                    await store.send(.feature(.diary(.moveRow(id: move.logID, toSlot: .lunch))))
                case 1:
                    await store.send(.feature(.diary(.copyRow(id: copy.sourceLogID))))
                case 2:
                    await store.send(.feature(.diary(.retryRowFailure))) {
                        $0.diary.rowFailure = nil
                    }
                default:
                    await store.send(.feature(.diary(.retryRowFailure))) {
                        $0.diary.rowFailure = nil
                    }
                }
                var request: DiaryTab.Action?
                await store.receive { action in
                    guard case let .held(actual) = action else { return false }
                    switch actual {
                    case .diary(.rowActions(.move)), .diary(.rowActions(.copy)):
                        request = actual
                        return true
                    default:
                        return false
                    }
                }
                if cleanup == 0 {
                    await store.send(.feature(.diary(.stopRowWork))) {
                        $0.diary.rowWorkStopped = true
                    }
                    await store.receive { action in
                        if case .feature(.diary(.deletions(.expire))) = action {
                            return true
                        }
                        return false
                    } assert: { $0.diary.deletions.isStopped = true }
                    await store.receive { action in
                        if case .feature(.diary(.rowActions(.expire))) = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.diary.rowActions.isStopped = true
                        $0.diary.rowActions.inFlight = [:]
                    }
                } else {
                    await store.send(.feature(.diary(.latest(.delegate(.sessionExpired(
                        destinationDate: DiaryDeleteTestFixture.history, generation: 7,
                    )))))) {
                        $0.diary.sessionExpiryForwarded = 7
                        $0.diary.rowFailure = nil
                    }
                    await store.receive { action in
                        if case .feature(.diary(.diary(.expireSession))) = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.diary.diary.cache = $0.diary.diary.cache.reset()
                        $0.diary.diary.phase = .sessionExpired(
                            requestDate: DiaryDeleteTestFixture.history,
                        )
                    }
                    await store.receive { action in
                        if case .feature(.diary(.latest(.expireSession))) = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.diary.latest.cache = $0.diary.latest.cache.reset()
                        $0.diary.latest.phase = .sessionExpired(
                            destinationDate: DiaryDeleteTestFixture.history,
                        )
                    }
                    await store.receive { action in
                        if case .feature(.diary(.deletions(.expire))) = action {
                            return true
                        }
                        return false
                    } assert: { $0.diary.deletions.isStopped = true }
                    await store.receive { action in
                        if case .feature(.diary(.rowActions(.expire))) = action {
                            return true
                        }
                        return false
                    } assert: {
                        $0.diary.rowActions.isStopped = true
                        $0.diary.rowActions.inFlight = [:]
                    }
                    await store.receive { action in
                        if case .feature(.diary(.delegate(.sessionExpired))) = action {
                            return true
                        }
                        return false
                    }
                    await store.receive { action in
                        if case .feature(.delegate(.sessionExpired)) = action {
                            return true
                        }
                        return false
                    }
                }
                try await store.send(.feature(XCTUnwrap(request)))
                XCTAssertTrue(store.state.diary.rowActions.inFlight.isEmpty)
                let calls = await gate.calls.count
                XCTAssertEqual(calls, 0, "A queued request must not start after cleanup.")

                for delegate in [
                    DiaryRowActions.Delegate.moved(DiaryRowActionFixture.returned(), move),
                    .copied(DiaryRowActionFixture.created(), copy),
                    .failed(.move(move)),
                ] {
                    await store.send(.feature(.diary(.rowActions(.delegate(delegate)))))
                }
                for delegate in [
                    DiaryDay.Delegate.logMoved(DiaryRowActionFixture.returned(), toSlot: .lunch),
                    .logCopied(DiaryRowActionFixture.created()),
                ] {
                    await store.send(.feature(.diary(.delegate(delegate))))
                }
                XCTAssertNil(store.state.diary.rowFailure)
                XCTAssertTrue(store.state.path.isEmpty)
                XCTAssertEqual(store.state.diary.rowActions.inFlight.count, 0)
                await store.finish()
            }
        }
    }

    private let generation: UInt64 = 7
    private let accountID = "acct-1"
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 16)

    private func makeStore(
        diary: DiaryDay.State? = nil,
        clock: TestClock<Duration>? = nil,
    ) -> TestStore<DiaryTab.State, DiaryTab.Action> {
        TestStore(
            initialState: DiaryTab.State(
                sessionGeneration: generation,
                accountID: accountID,
                today: today,
                diary: diary,
            ),
        ) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            if let clock {
                $0.continuousClock = clock
            }
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in
                DiaryDaySnapshot(date: date)
            })
        }
    }

    private func diaryLog(id: String = "log-1", amount: String = "150") -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: .breakfast,
            title: "Oats",
            quantity: NutritionQuantity(amount: amount, unit: "g"),
            notes: "original",
        )
    }

    private func loadedDiary(logs: [DiaryLog]) -> DiaryDay.State {
        let snapshot = DiaryDaySnapshot(date: date, logs: logs)
        var entries = DiaryEntries.State(
            date: date,
            today: today,
            sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(date, value: snapshot),
        )
        entries.phase = .loaded(day: snapshot, activity: .settled)
        return DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(
                destinationDate: date,
                today: today,
                sessionGeneration: generation,
            ),
        )
    }

    func testAddFoodLogDismissesSheetPopsToDiaryAndDeliversLog() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .breakfast, date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .addFood(FoodSearch.State(
                date: self.date,
                mealSlot: .breakfast,
                generation: self.generation,
            ))
        }
        let addID: StackElementID = 0
        await store.send(.path(.element(
            id: addID,
            action: .addFood(.delegate(.selectedFood(
                id: "food-1",
                date: date,
                mealSlot: .breakfast,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))),
        ))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .breakfast,
                generation: self.generation,
                accountID: self.accountID,
                presentationID: UUID(0),
            ))
        }
        XCTAssertEqual(store.state.path.count, 1)
        let log = FoodLog(
            id: "log-2",
            logDate: otherDate,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "150", unit: "g"),
            nutrients: [NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "240", unit: "kcal")],
            notes: "oat milk",
        )
        let submission = FoodLogSubmissionSuccess(
            log: log,
            submissionID: "submission-1",
            accountID: accountID,
            foodID: "food-1",
            foodName: "Oats",
            date: otherDate,
            mealSlot: .breakfast,
            logID: "log-2",
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: otherDate,
            slot: .breakfast,
            generation: generation,
            submission: submission,
        )))))) {
            $0.sheet = nil
            $0.path = StackState()
            $0.pendingFoodLogFeedback = log
            $0.pendingFoodLogFeedbackOwnerID = UUID(0)
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: self.generation, logs: [log])
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.otherDate))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.otherDate)
        }
        let diaryLog = CalCoStoreMapping.diaryLog(from: log)
        await store.receive { action in
            if case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: diaryLog,
                replacingID: "log-2",
                onDate: self.otherDate,
            ))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.savedLogOverrides[self.otherDate] = ["log-2": diaryLog]
        }
        XCTAssertEqual(store.state.path.count, 0)
        XCTAssertNil(store.state.sheet)
        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        await store.receive(\.delegate, .foodLogged(log, presentation: .diaryAddFood))
        await store.send(.sheetDidDismiss)
        await store.finish()
    }

    func testBarcodeAdHocChoicesKeepHistoricalAddFoodContext() async throws {
        let date = date
        let generation = generation
        let code = "0012345"
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "oats", scope: .barcode, results: [])
        search.barcode = .init(barcodeInput: code, lookup: .notFound(barcode: code), sessionGeneration: generation)
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let pathID = try XCTUnwrap(state.path.ids.last)
        let store = TestStore(initialState: state) { DiaryTab() } withDependencies: { $0.uuid = .incrementing }
        let context = LibraryLogContext(date: date, mealSlot: .breakfast)
        for (id, action, entry) in [
            (UUID(0), BarcodeScan.Action.createWithAI, FoodCreationEntry.assistant(purpose: .adHocLog)),
            (UUID(1), .enterManually, .adHocLog),
        ] {
            let sheet = CustomFoodCreate.State(
                entry: entry, accountID: accountID, generation: generation,
                today: today, logContext: context, presentationID: id,
            )
            await store.send(.path(.element(id: pathID, action: .addFood(.barcode(action))))) {
                $0.sheet = .foodCreation(sheet)
            }
            await store.send(.sheet(.dismiss)) { $0.sheet = nil }
            XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
        }
        let manual = CustomFoodCreate.State(
            entry: .adHocLog, accountID: accountID, generation: generation,
            today: today, logContext: context, presentationID: UUID(2),
        )
        await store.send(.path(.element(id: pathID, action: .addFood(.barcode(.enterManually))))) {
            $0.sheet = .foodCreation(manual)
        }
        let expiry = CustomFoodCreate.Delegate.sessionExpired(generation: generation)
        await store.send(.sheet(.presented(.foodCreation(.adHoc(.delegate(.sessionExpired(generation: generation)))))))
        await store.receive { action in
            guard case let .sheet(.presented(.foodCreation(.delegate(delegate)))) = action else { return false }
            return delegate == expiry
        } assert: { $0.sheet = nil }
        await store.receive(\.delegate, .sessionExpired(selectedDate: today))
        XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
    }

    func testBarcodeAdHocSuccessReturnsToDiaryWithoutPortionFeedback() async throws {
        let date = date
        let generation = generation
        let code = "0012345"
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "", scope: .barcode, results: [])
        search.barcode = .init(barcodeInput: code, lookup: .notFound(barcode: code), sessionGeneration: generation)
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let id = try XCTUnwrap(state.path.ids.last)
        let store = TestStore(initialState: state) { DiaryTab() } withDependencies: { $0.uuid = .incrementing }
        let creation = CustomFoodCreate.State(
            entry: .adHocLog, accountID: accountID, generation: generation, today: today,
            logContext: LibraryLogContext(date: date, mealSlot: .breakfast), presentationID: UUID(0),
        )
        await store.send(.path(.element(id: id, action: .addFood(.barcode(.enterManually))))) {
            $0.sheet = .foodCreation(creation)
        }
        let log = FoodLog(
            id: "server-ad-hoc", logDate: date, mealSlot: .breakfast,
            item: .adHoc(AdHocLogItemSnapshot(name: "Soup")),
            quantity: NutritionQuantity(amount: "250", unit: "g"),
            nutrients: [.init(code: NutrientCodes.energyKcal, amount: "123", unit: "kcal")],
        )
        let event = LibraryLoggedEvent(
            intentID: "one-off", drafts: [], logs: [log], accountID: accountID,
            generation: generation, date: date, slot: .breakfast, presentationID: UUID(0),
        )
        await store.send(.sheet(.presented(.foodCreation(.delegate(.logged(event: event)))))) {
            $0.path.pop(from: id)
        }
        await store.receive(\.applyAuthoritativeMutation, DiaryMutationDelivery(generation: generation, logs: [log]))
        await store.receive(\.diary, .latest(.invalidateCachedSuggestions(generation: generation)))
        await store.receive(\.diary, .diary(.invalidateCachedDay(generation: generation, date: date))) {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(date)
        }
        let row = CalCoStoreMapping.diaryLog(from: log)
        await store.receive(\.diary, .diary(.applySavedLog(
            generation: generation, log: row, replacingID: log.id, onDate: date,
        ))) {
            $0.diary.diary.savedLogOverrides[date] = [log.id: row]
        }
        await store.send(.sheet(.presented(.foodCreation(.delegate(.finished(
            generation: generation, presentationID: UUID(0),
        )))))) { $0.sheet = nil }
        await store.send(.sheetDidDismiss)
    }

    func testFoodLogSessionExpiryClosesSheetAndBubbles() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .breakfast, date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .addFood(FoodSearch.State(
                date: self.date,
                mealSlot: .breakfast,
                generation: self.generation,
            ))
        }
        await store.send(.path(.element(
            id: 0,
            action: .addFood(.delegate(.selectedFood(
                id: "food-1",
                date: date,
                mealSlot: .breakfast,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))),
        ))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-1",
                date: self.date,
                slot: .breakfast,
                generation: self.generation,
                accountID: self.accountID,
                presentationID: UUID(0),
            ))
        }

        await store.send(.sheet(.presented(.foodLog(.delegate(.sessionExpired(generation: generation)))))) {
            $0.sheet = nil
        }
        await store.receive(\.delegate, .sessionExpired(selectedDate: today))
        XCTAssertNil(store.state.sheet)
        XCTAssertEqual(store.state.path.count, 1)

        await store.send(.path(.element(
            id: 0,
            action: .addFood(.delegate(.selectedFood(
                id: "food-current",
                date: date,
                mealSlot: .breakfast,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))),
        ))) {
            $0.sheet = .foodLog(FoodLogCreate.State(
                foodID: "food-current",
                date: self.date,
                slot: .breakfast,
                generation: self.generation,
                accountID: self.accountID,
                presentationID: UUID(1),
            ))
        }
        let staleLog = FoodLog(
            id: "stale-generation-log",
            logDate: date,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-old", name: "Old Apple")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let staleSubmission = FoodLogSubmissionSuccess(
            log: staleLog,
            submissionID: "old-submission",
            accountID: accountID,
            foodID: "food-old",
            foodName: "Old Apple",
            date: date,
            mealSlot: .breakfast,
            logID: staleLog.id,
            replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: date,
            slot: .breakfast,
            generation: generation - 1,
            submission: staleSubmission,
        ))))))
        XCTAssertNil(store.state.pendingFoodLogFeedback)
        XCTAssertNil(store.state.pendingFoodLogFeedbackOwnerID)
        XCTAssertEqual(store.state.sheet, .foodLog(FoodLogCreate.State(
            foodID: "food-current",
            date: date,
            slot: .breakfast,
            generation: generation,
            accountID: accountID,
            presentationID: UUID(1),
        )))
        XCTAssertTrue(store.state.diary.diary.savedLogOverrides.isEmpty)
        await store.finish()
    }

    func testAddFoodLogHighlightsVisibleRowAndClearsAfterTwoSeconds() async {
        let clock = TestClock()
        let log = FoodLog(
            id: "highlight-log",
            logDate: date,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        var initialState = DiaryTab.State(
            sessionGeneration: generation,
            accountID: accountID,
            today: today,
            diary: loadedDiary(logs: [diaryLog(id: "highlight-log"), diaryLog(id: "second-log")]),
        )
        initialState.pendingFoodLogFeedback = log
        initialState.pendingFoodLogFeedbackOwnerID = UUID(50)
        let store = TestStore(initialState: initialState) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                DiaryDaySnapshot(date: requestedDate)
            })
        }

        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        await store.receive { action in
            guard case .diary(.highlightLog(id: "highlight-log", date: self.date)) = action else { return false }
            return true
        } assert: {
            $0.diary.highlightedLogID = "highlight-log"
            $0.diary.highlightTargetDate = self.date
            $0.diary.highlightRevision = UUID(0)
            $0.diary.highlightTimerArmed = false
        }
        await store.receive(\.delegate, .foodLogged(log, presentation: .diaryAddFood))
        await store.send(.diary(.highlightScrollCompleted(id: "highlight-log", revision: UUID(0)))) {
            $0.diary.highlightTimerArmed = true
        }
        await clock.advance(by: .milliseconds(1999))
        XCTAssertEqual(store.state.diary.highlightedLogID, log.id)
        await clock.advance(by: .milliseconds(1))
        await store.receive { action in
            guard case .diary(.clearHighlight(id: "highlight-log", revision: UUID(0))) = action else {
                return false
            }
            return true
        } assert: {
            $0.diary.highlightedLogID = nil
            $0.diary.highlightTargetDate = nil
            $0.diary.highlightRevision = nil
            $0.diary.highlightTimerArmed = false
        }

        await store.send(.diary(.highlightLog(id: "highlight-log", date: date))) {
            $0.diary.highlightedLogID = "highlight-log"
            $0.diary.highlightTargetDate = self.date
            $0.diary.highlightRevision = UUID(1)
            $0.diary.highlightTimerArmed = false
        }
        await store.send(.diary(.highlightScrollCompleted(id: "highlight-log", revision: UUID(1)))) {
            $0.diary.highlightTimerArmed = true
        }
        await clock.advance(by: .seconds(1))
        await store.send(.diary(.highlightLog(id: "second-log", date: date))) {
            $0.diary.highlightedLogID = "second-log"
            $0.diary.highlightRevision = UUID(2)
            $0.diary.highlightTimerArmed = false
        }
        await store.send(.diary(.highlightScrollCompleted(id: "highlight-log", revision: UUID(1))))
        await store.send(.diary(.highlightScrollCompleted(id: "second-log", revision: UUID(2)))) {
            $0.diary.highlightTimerArmed = true
        }
        await clock.advance(by: .seconds(1))
        XCTAssertEqual(store.state.diary.highlightedLogID, "second-log")
        await clock.advance(by: .seconds(1))
        await store.receive { action in
            guard case .diary(.clearHighlight(id: "second-log", revision: UUID(2))) = action else {
                return false
            }
            return true
        } assert: {
            $0.diary.highlightedLogID = nil
            $0.diary.highlightTargetDate = nil
            $0.diary.highlightRevision = nil
            $0.diary.highlightTimerArmed = false
        }
        await store.finish()
    }

    func testLatestSessionExpiryClearsAndCancelsHighlight() async {
        let clock = TestClock()
        var initialState = loadedDiary(logs: [diaryLog(id: "highlight-log")])
        initialState.highlightedLogID = "highlight-log"
        initialState.highlightTargetDate = date
        initialState.highlightRevision = UUID(20)
        let store = TestStore(initialState: initialState) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
        }

        await store.send(.highlightScrollCompleted(id: "highlight-log", revision: UUID(20))) {
            $0.highlightTimerArmed = true
        }
        await store.send(.latest(.delegate(.sessionExpired(destinationDate: date, generation: generation)))) {
            $0.sessionExpiryForwarded = self.generation
            $0.highlightedLogID = nil
            $0.highlightTargetDate = nil
            $0.highlightRevision = nil
            $0.highlightTimerArmed = false
        }
        await store.receive { action in
            guard case .diary(.expireSession) = action else { return false }
            return true
        } assert: {
            $0.diary.cache = $0.diary.cache.reset()
            $0.diary.phase = .sessionExpired(requestDate: self.date)
        }
        await store.receive { action in
            guard case .latest(.expireSession) = action else { return false }
            return true
        } assert: {
            $0.latest.cache = $0.latest.cache.reset()
            $0.latest.phase = .sessionExpired(destinationDate: self.date)
        }
        await store.receive(.deletions(.expire)) {
            $0.deletions.isStopped = true
        }
        await store.receive(.rowActions(.expire)) {
            $0.rowActions.isStopped = true
        }
        await store.receive { action in
            guard case let .delegate(.sessionExpired(selectedDate, generation)) = action else { return false }
            return selectedDate == self.date && generation == self.generation
        }

        await clock.advance(by: .seconds(2))
        await store.finish()
    }

    func testDiaryRowEditorUsesCurrentLogAndDeduplicatesTopEditor() async {
        let store = makeStore(diary: loadedDiary(logs: [diaryLog(), diaryLog(id: "log-2")]))
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .logEditor(FoodLogEntry.State(
                log: self.diaryLog(),
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            ))
        }
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: date, generation: generation))))
        XCTAssertEqual(store.state.path.count, 1)
        await store.finish()
    }

    func testDirtyEditorBackDismissesOnlyEditorAndPreservesParentRoute() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .dinner, date: date, generation: generation)))) {
            let id: StackElementID = 0
            $0.path[id: id] = .addFood(FoodSearch.State(
                date: self.date,
                mealSlot: .dinner,
                generation: self.generation,
            ))
        }
        let original = diaryLog()
        await store.send(.path(.push(id: 1, state: .logEditor(FoodLogEntry.State(
            log: original,
            date: date,
            accountID: accountID,
            sessionGeneration: generation,
            presentationID: UUID(0),
        ))))) {
            $0.path[id: 1] = .logEditor(FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            ))
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.amountChanged("275"))))) {
            var editor = FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            )
            editor.amount = "275"
            $0.path[id: 1] = .logEditor(editor)
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.backTapped)))) {
            var editor = FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            )
            editor.amount = "275"
            editor.isDiscardConfirmationPresented = true
            $0.path[id: 1] = .logEditor(editor)
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.discardCancelled)))) {
            var editor = FoodLogEntry.State(
                log: original,
                date: self.date,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            )
            editor.amount = "275"
            $0.path[id: 1] = .logEditor(editor)
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.discardConfirmed))))
        await store.receive { action in
            if case .path(.element(id: 1, action: .logEditor(.delegate(.dismiss)))) = action {
                return true
            }
            return false
        } assert: {
            $0.path[id: 1] = nil
        }
        XCTAssertEqual(store.state.path.count, 1)
        guard case .addFood? = store.state.path[id: 0] else {
            return XCTFail("Discarding the editor should preserve its Add Food parent")
        }
        await store.finish()
    }

    func testEditorSaveAndDeleteDeliverAuthoritativeChanges() async {
        let store = makeStore(diary: loadedDiary(logs: [diaryLog()]))
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: otherDate, generation: generation)))) {
            $0.path[id: 0] = .logEditor(FoodLogEntry.State(
                log: self.diaryLog(),
                date: self.otherDate,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(0),
            ))
        }
        let savedLog = diaryLog(amount: "225")
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        await store.send(.path(.element(
            id: 0,
            action: .logEditor(.delegate(.saved(
                presentationID: UUID(0),
                logID: "log-1",
                date: otherDate,
                authoritativeDiaryLog: savedLog,
                notice: notice,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 0] = nil
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .saved(originalID: "log-1", date: self.otherDate, log: savedLog, notice: notice),
            )
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.otherDate))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.otherDate)
        }
        await store.receive { action in
            if case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: savedLog,
                replacingID: "log-1",
                onDate: self.otherDate,
            ))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.savedLogOverrides[self.otherDate] = ["log-1": savedLog]
        }
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: otherDate, generation: generation)))) {
            $0.path[id: 1] = .logEditor(FoodLogEntry.State(
                log: self.diaryLog(),
                date: self.otherDate,
                accountID: self.accountID,
                sessionGeneration: self.generation,
                presentationID: UUID(1),
            ))
        }
        let deleteNotice = DiaryMutationNotice(kind: .deleted, title: "Oats")
        await store.send(.path(.element(
            id: 1,
            action: .logEditor(.delegate(.deleted(
                presentationID: UUID(1),
                logID: "log-1",
                date: otherDate,
                notice: deleteNotice,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 1] = nil
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .deleted(id: "log-1", date: self.otherDate, notice: deleteNotice),
            )
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.otherDate))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.applyDeletedLog(
                generation: self.generation,
                id: "log-1",
                onDate: self.otherDate,
            ))) = action {
                return true
            }
            return false
        } assert: {
            $0.diary.diary.savedLogOverrides[self.otherDate] = nil
            $0.diary.diary.deletedIDs[self.otherDate] = ["log-1"]
        }
        await store.finish()
    }

    func testEditorSaveOnVisibleDayWaitsForAuthoritativeReadBeforeNotice() async {
        let held = DiaryTabHeldFetch()
        let original = diaryLog(amount: "150")
        let saved = diaryLog(amount: "200")
        let initialDay = DiaryDaySnapshot(date: date, logs: [original])
        let authoritativeDay = DiaryDaySnapshot(date: date, logs: [saved])
        var diaryEntries = DiaryEntries.State(
            date: date,
            today: date,
            sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
        )
        diaryEntries.phase = .loaded(day: initialDay, activity: .settled)
        let diary = DiaryDay.State(
            diary: diaryEntries,
            latest: DiaryLatest.State(
                destinationDate: date,
                today: date,
                sessionGeneration: generation,
                phase: .idle(destinationDate: date),
            ),
        )
        let presentationID = UUID(0)
        var editor = FoodLogEntry.State(
            log: original,
            date: date,
            accountID: accountID,
            sessionGeneration: generation,
            presentationID: presentationID,
        )
        editor.amount = "200"
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        var initialState = DiaryTab.State(
            sessionGeneration: generation,
            accountID: accountID,
            today: date,
            diary: diary,
        )
        initialState.path.append(.logEditor(editor))
        let store = TestStore(initialState: initialState) {
            DiaryTab()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, expectedGeneration in
                try await held.fetch(requestedDate, expectedGeneration)
            })
        }

        await store.send(.path(.element(
            id: 0,
            action: .logEditor(.delegate(.saved(
                presentationID: presentationID,
                logID: "log-1",
                date: date,
                authoritativeDiaryLog: saved,
                notice: notice,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 0] = nil
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .saved(originalID: "log-1", date: self.date, log: saved, notice: notice),
            )
        }
        await store.receive { action in
            guard case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = action else {
                return false
            }
            return true
        }
        await store.receive { action in
            guard case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.date))) = action
            else {
                return false
            }
            return true
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.date)
        }
        await store.receive { action in
            guard case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: saved,
                replacingID: "log-1",
                onDate: self.date,
            ))) = action else { return false }
            return true
        } assert: {
            let updatedDay = DiaryDaySnapshot(date: self.date, logs: [saved])
            $0.diary.diary.savedLogOverrides[self.date] = ["log-1": saved]
            $0.diary.diary.phase = .loaded(day: updatedDay, activity: .settled)
        }
        await store.receive { action in
            guard case .diary(.diary(.queueMutationNotice(
                generation: self.generation,
                date: self.date,
                notice: notice,
            ))) = action else { return false }
            return true
        } assert: {
            $0.diary.diary.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation,
                date: self.date,
                notice: notice,
            )
        }
        await store.receive { action in
            guard case .diary(.diary(.refresh)) = action else { return false }
            return true
        } assert: {
            let updatedDay = DiaryDaySnapshot(date: self.date, logs: [saved])
            var cache = $0.diary.diary.cache.invalidate(self.date)
            guard let (inFlight, token) = cache.request(self.date) else {
                XCTFail("Expected the refresh to issue a fresh token")
                return
            }
            cache = inFlight
            $0.diary.diary.cache = cache
            $0.diary.diary.phase = .loaded(
                day: updatedDay,
                activity: .refreshing(requestDate: self.date, token: token),
            )
            $0.diary.diary.pendingGoalOverride = nil
            $0.diary.diary.pendingPrefsOverride = nil
        }
        await held.waitForEntry()
        let calls = await held.recordedCalls()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].0, date)
        XCTAssertEqual(calls[0].1, generation)
        XCTAssertNil(store.state.diary.diary.mutationNotice)
        XCTAssertNotNil(store.state.diary.diary.pendingMutationNotice)

        guard case let .inFlight(token) = store.state.diary.diary.cache.entry(for: date) else {
            return XCTFail("Expected an in-flight authoritative read")
        }
        await held.release(authoritativeDay)
        await store.receive { action in
            guard case let .diary(.diary(.diaryReceived(
                receivedGeneration,
                receivedDate,
                receivedToken,
                receivedDay,
            ))) = action else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date
                && receivedToken == token
                && receivedDay == authoritativeDay
        } assert: {
            $0.diary.diary.pendingMutationNotice = nil
            $0.diary.diary.completedFetchCount += 1
            $0.diary.diary.savedLogOverrides = [:]
            $0.diary.diary.cache = $0.diary.diary.cache.settling(
                self.date,
                token: token,
                result: .success(authoritativeDay),
            ) ?? $0.diary.diary.cache
            $0.diary.diary.phase = .loaded(day: authoritativeDay, activity: .settled)
            $0.diary.diary.knownPrefs = authoritativeDay.prefs
        }
        await store.receive { action in
            guard case .diary(.diary(.delegate(.mutationNoticeReady(
                generation: self.generation,
                date: self.date,
                notice: notice,
            )))) = action else { return false }
            return true
        }
        await store.receive { action in
            guard case .diary(.delegate(.mutationNoticeReady(
                generation: self.generation,
                date: self.date,
                notice: notice,
            ))) = action else { return false }
            return true
        }
        await store.receive { action in
            guard case .diary(.diary(.showMutationNotice(
                generation: self.generation,
                date: self.date,
                notice: notice,
            ))) = action else { return false }
            return true
        } assert: {
            $0.diary.diary.mutationNotice = notice
        }
        await store.finish()
        XCTAssertEqual(store.state.diary.diary.visibleDay?.logs.first?.quantity?.amount, "200")
        XCTAssertEqual(store.state.diary.diary.mutationNotice, notice)
    }

    func testOpenNutritionClampsFutureDateAndTodayChangedUpdatesIt() async {
        var diary = loadedDiary(logs: [])
        diary.diary.phase = .loaded(
            day: DiaryDaySnapshot(date: today.addingDays(1)),
            activity: .settled,
        )
        let store = makeStore(diary: diary)
        await store.send(.openNutrition) {
            let id: StackElementID = 0
            $0.path[id: id] = .nutrition(NutritionDetails.State(
                date: self.today.addingDays(1),
                today: self.today,
                sessionGeneration: self.generation,
            ))
        }
        let nutritionID: StackElementID = 0
        XCTAssertEqual(store.state.path[id: nutritionID]?.nutrition?.selectedDate, today)
        let newToday = today.addingDays(2)
        await store.send(.todayChanged(newToday)) {
            $0.today = newToday
        }
        await store.receive { action in
            guard case let .path(.element(id, action)) = action, id == nutritionID else { return false }
            guard case let .nutrition(.todayChanged(date)) = action else { return false }
            return date == newToday
        } assert: {
            $0.path[id: nutritionID] = .nutrition(NutritionDetails.State(
                date: self.today,
                today: newToday,
                sessionGeneration: self.generation,
            ))
        }
        await store.receive { action in
            guard case .diary(.diary(.foregroundRefresh(newToday: self.today.addingDays(2)))) = action else {
                return false
            }
            return true
        } assert: {
            $0.diary.diary.today = newToday
        }
        await store.receive { action in
            if case .diary(.latest(.contextChanged(date: self.today.addingDays(1), today: self.today.addingDays(2)))) =
                action
            {
                return true
            }
            return false
        } assert: {
            let selectedDate = self.today.addingDays(1)
            $0.diary.latest.destinationDate = selectedDate
            $0.diary.latest.today = self.today.addingDays(2)
            $0.diary.latest.phase = .idle(destinationDate: selectedDate)
        }
        await store.finish()
    }

    func testMealsSheetOpenCloseAndLoggedMutation() async {
        let store = makeStore()
        let sheetID = UUID(0)
        store.dependencies.uuid = .constant(sheetID)
        await store.send(.openMeals(date: date, mealSlot: .lunch)) {
            $0.sheet = .meals(MealFlow.State(context: MealsCaptureContext(
                id: sheetID,
                date: self.date,
                mealSlot: .lunch,
                accountID: self.accountID,
                generation: self.generation,
                origin: .sheet,
            )))
        }
        await store.send(.sheet(.presented(.meals(.delegate(.close(
            generation: generation,
            presentationID: sheetID,
        )))))) {
            $0.sheet = nil
        }
        let draft = LogSubmissionDraft(
            item: .product(id: "food-1"),
            date: date,
            mealSlot: .lunch,
            amount: "125",
            unit: "g",
            notes: nil,
            timeZone: "UTC",
        )
        let foodLog = FoodLog(
            id: "log-1",
            logDate: date,
            mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Soup")),
            quantity: NutritionQuantity(amount: "125", unit: "g"),
        )
        await store.send(.openMeals(date: date, mealSlot: .lunch)) {
            $0.sheet = .meals(MealFlow.State(context: MealsCaptureContext(
                id: sheetID,
                date: self.date,
                mealSlot: .lunch,
                accountID: self.accountID,
                generation: self.generation,
                origin: .sheet,
            )))
        }
        let payload = MealsLoggedPayload(
            requestID: UUID(1),
            drafts: [draft],
            context: LibraryLogContext(date: date, mealSlot: .lunch),
            accountID: accountID,
            generation: generation,
            presentationID: sheetID,
            result: .success([foodLog]),
        )
        await store.send(.sheet(.presented(.meals(.delegate(.logged(payload))))))
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                drafts: [draft],
                logs: [foodLog],
            )
        }
        await store.receive {
            guard case .diary(.latest(.invalidateCachedSuggestions(generation: self.generation))) = $0 else {
                return false
            }
            return true
        }
        await store.receive {
            guard case .diary(.diary(.invalidateCachedDay(generation: self.generation, date: self.date))) = $0 else {
                return false
            }
            return true
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.date)
        }
        let savedDiaryLog = DiaryLog(
            id: "log-1",
            mealSlot: .lunch,
            title: "Soup",
            quantity: NutritionQuantity(amount: "125", unit: "g"),
            itemReference: ItemReference(itemType: .product, id: "food-1"),
            logItem: .product(id: "food-1"),
        )
        await store.receive {
            guard case .diary(.diary(.applySavedLog(
                generation: self.generation,
                log: savedDiaryLog,
                replacingID: "log-1",
                onDate: self.date,
            ))) = $0 else { return false }
            return true
        } assert: {
            $0.diary.diary.savedLogOverrides[self.date] = ["log-1": savedDiaryLog]
        }
        await store.finish()
    }

    func testChildSessionExpiryAndOpenSettingsDelegate() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.sessionExpired(selectedDate: date, generation: generation))))
        await store.receive { action in
            guard case let .delegate(.sessionExpired(selectedDate)) = action else { return false }
            return selectedDate == self.date
        }
        for destination in [SettingsDestination.goals, .mealSlots] {
            await store.send(.openSettingsTapped(destination))
            await store.receive { action in
                if case .delegate(.openSettings(destination)) = action {
                    return true
                }
                return false
            }
        }
        await store.finish()
    }
}

private actor DiaryTabHeldFetch {
    private struct Entry {
        let date: LocalDiaryDate
        let generation: UInt64
        var continuation: CheckedContinuation<DiaryDaySnapshot, Error>?
    }

    private var entries: [Entry] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fetch(_ date: LocalDiaryDate, _ generation: UInt64) async throws -> DiaryDaySnapshot {
        let index = entries.count
        entries.append(Entry(date: date, generation: generation, continuation: nil))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                entries[index].continuation = continuation
                let pendingWaiters = waiters
                waiters.removeAll()
                pendingWaiters.forEach { $0.resume() }
            }
        } onCancel: {
            Task { await self.cancelEntry(at: index) }
        }
    }

    func waitForEntry() async {
        while entries.isEmpty {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    func release(_ day: DiaryDaySnapshot) {
        guard let index = entries.indices.last(where: { entries[$0].continuation != nil }),
              let continuation = entries[index].continuation
        else {
            XCTFail("No held authoritative fetch to release")
            return
        }
        entries[index].continuation = nil
        continuation.resume(returning: day)
    }

    func recordedCalls() -> [(LocalDiaryDate, UInt64)] {
        entries.map { ($0.date, $0.generation) }
    }

    private func cancelEntry(at index: Int) {
        guard entries.indices.contains(index), let continuation = entries[index].continuation else { return }
        entries[index].continuation = nil
        continuation.resume(throwing: CancellationError())
    }
}
