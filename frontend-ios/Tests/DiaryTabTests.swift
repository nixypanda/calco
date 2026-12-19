@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryTabTests: XCTestCase {
    func testDisplayedDayFiltersDeletesWithoutMutatingRawSnapshot() async throws {
        let story = DiaryDeleteWindowStory(highlight: "hist-log-001")
        let id = await story.start()
        XCTAssertNil(story.diary.highlightedLogID)
        XCTAssertEqual(story.diary.diary.visibleDay, DiaryDeleteTestFixture.day)
        DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
        await story.store.send(.diaryTab(.diary(.diary(.openLogEditor("hist-log-001")))))
        // DiaryEntries emits the delegate (the raw snapshot still contains
        // the row); DiaryDay then rejects it because the row is busy.
        await story.receiveDay(.diary(.delegate(.openLogEditor(
            id: "hist-log-001", date: DiaryDeleteTestFixture.history, generation: 7,
        ))))
        XCTAssertTrue(story.store.state.diaryTab.path.isEmpty)

        // A refetch containing the hidden ID stays hidden, and a failed delete
        // restores the fresh raw row (not the stale captured one).
        await story.refresh()
        let original = DiaryDeleteTestFixture.day.logs[0]
        let updated = DiaryLog(
            id: original.id, mealSlot: original.mealSlot, title: original.title,
            calories: 100, proteinG: 1, carbsG: 20, fatG: 0.5,
            quantity: NutritionQuantity(amount: "200", unit: "g"), notes: "Fresh server notes",
            itemReference: original.itemReference,
        )
        let fresh = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.day.date,
            logs: [updated] + DiaryDeleteTestFixture.day.logs.dropFirst(),
            goal: DiaryDeleteTestFixture.day.goal,
        )
        await story.finishRead(index: 0, day: fresh)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.first, updated)
        DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])

        // A highlight queued while the row is deleted must not resurrect on failure.
        await story.store.send(.diaryTab(.diary(.highlightLog(
            id: "hist-log-001", date: DiaryDeleteTestFixture.history,
        ))))
        XCTAssertNil(story.diary.highlightedLogID)
        await story.failure(id: id, intent: DiaryDeleteTestFixture.intent())
        XCTAssertEqual(story.diary.displayedDay?.logs, fresh.logs)
        XCTAssertEqual(story.diary.displayedDay?.logs.filter { $0.id == original.id }.count, 1)
        XCTAssertNil(story.diary.highlightedLogID)
        XCTAssertEqual(story.diary.rowFailure, .delete(DiaryDeleteTestFixture.intent()))

        let snack = await story.start(6)
        XCTAssertTrue(try XCTUnwrap(story.diary.displayedDay?.logs.filter { $0.mealSlot == .snack }.isEmpty))
        XCTAssertFalse(try XCTUnwrap(story.diary.diary.visibleDay?.logs.filter { $0.mealSlot == .snack }.isEmpty))
        XCTAssertTrue(story.diary.deletions.hiddenLogIDs(on: DiaryDeleteTestFixture.today).isEmpty)
        await story.failure(id: snack, intent: DiaryDeleteTestFixture.intent(6))
        XCTAssertEqual(story.diary.rowFailure, .delete(DiaryDeleteTestFixture.intent(6)))
        let gateCalls = await story.gate.calls
        XCTAssertEqual(gateCalls.map(\.logID), ["hist-log-001", "hist-log-007"])
        await story.finish()
    }

    func testSuccessfulDeleteNeverReappearsBetweenCompletionAndSettlement() async {
        for missing in [false, true] {
            let story = DiaryDeleteWindowStory()
            XCTAssertNil(story.diary.highlightedLogID)
            let id = await story.start()
            await story.gate.waitForCalls(1)
            await story.success(id: id, intent: DiaryDeleteTestFixture.intent(), missing: missing, settleRead: false)
            XCTAssertTrue(story.diary.deletions.records.isEmpty)
            XCTAssertEqual(story.diary.diary.deletedIDs[DiaryDeleteTestFixture.history], ["hist-log-001"])
            DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
            await story.finishRead(index: 0, day: DiaryDeleteTestFixture.day)
            DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: ["hist-log-001"])
            XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
            await story.finish()
        }
        await assertAwaitingApplyOnlySettlesForMatchingMutation()
    }

    /// Awaiting-apply deletions settle only for a matching generation/date/id
    /// apply; unrelated applies (which still tombstone their own date) must
    /// not settle them.
    private func assertAwaitingApplyOnlySettlesForMatchingMutation() async {
        let intent = DiaryDeleteTestFixture.intent()
        var diary = DiaryDeleteTestFixture.diary
        diary.deletions.records = [.init(id: UUID(0), intent: intent, phase: .awaitingApply)]
        let store = TestStore(initialState: diary) { DiaryDay() } withDependencies: {
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        for applied in [
            DiaryEntries.Action.applyDeletedLog(generation: 6, id: intent.logID, onDate: intent.date),
            .applyDeletedLog(generation: 7, id: intent.logID, onDate: intent.date.addingDays(-1)),
            .applyDeletedLog(generation: 7, id: "unrelated", onDate: intent.date),
        ] {
            await store.send(.diary(applied))
            XCTAssertEqual(store.state.deletions.records.first?.phase, .awaitingApply)
        }
        await store.send(.diary(.applyDeletedLog(
            generation: 7, id: intent.logID, onDate: intent.date,
        )))
        await store.receive(.deletions(.settled(UUID(0)))) { $0.deletions.records = [] }
        DiaryDeleteTestFixture.assertDisplay(store.state, hidden: [intent.logID])
        await store.finish()
    }

    /// Plan B.2 #4: a swipe delete starts the transport immediately and the
    /// success applies the authoritative mutation exactly once.
    func testSwipeDeleteUsesImmediatePathAndAppliesAuthoritativeMutationOnce() async {
        let story = DiaryDeleteWindowStory()
        let intent = DiaryDeleteTestFixture.intent()
        let id = await story.start()
        XCTAssertEqual(story.diary.busyLogIDs, [intent.logID])
        XCTAssertEqual(story.diary.deletions.records, [.init(id: id, intent: intent, phase: .committing)])
        XCTAssertFalse(story.diary.canOpenNutrition)
        DiaryDeleteTestFixture.assertDisplay(story.diary, hidden: [intent.logID])
        let calls = await story.gate.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].logID, intent.logID)
        XCTAssertEqual(calls[0].date, intent.date)
        XCTAssertEqual(calls[0].context.accountID, DiaryDeleteTestFixture.account)
        XCTAssertEqual(calls[0].context.generation, DiaryDeleteTestFixture.generation)

        await story.success(id: id, intent: intent)
        XCTAssertTrue(story.diary.deletions.records.isEmpty)
        XCTAssertNil(story.diary.displayedDay?.logs.first { $0.id == intent.logID })
        XCTAssertNil(story.diary.diary.visibleDay?.logs.first { $0.id == intent.logID })
        XCTAssertTrue(story.diary.canOpenNutrition)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
        let reads = await story.reads.dates
        XCTAssertEqual(reads, [DiaryDeleteTestFixture.history])
        let finalCalls = await story.gate.calls
        XCTAssertEqual(finalCalls.count, 1)
        await story.finish()
    }

    /// Plan B.2 #5: a failed swipe delete restores the row, and Retry resends
    /// the captured intent as a fresh request.
    func testSwipeDeleteFailureRestoresRowAndRetryResendsCapturedIntent() async {
        let story = DiaryDeleteWindowStory()
        let intent = DiaryDeleteTestFixture.intent()
        let id = await story.start()
        await story.failure(id: id, intent: intent)
        XCTAssertEqual(story.diary.rowFailure, .delete(intent))
        XCTAssertEqual(story.diary.displayedDay?.logs.map(\.id), DiaryDeleteTestFixture.day.logs.map(\.id))
        let readsAfterFailure = await story.reads.dates
        XCTAssertTrue(readsAfterFailure.isEmpty)
        await story.clock.advance(by: .seconds(30))
        let callsAfterWait = await story.gate.calls
        XCTAssertEqual(callsAfterWait.count, 1, "A failed delete must not retry on its own.")

        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.deletions(.deleteNow(intent))) {
            $0.diaryTab.diary.deletions.records = [.init(id: UUID(1), intent: intent, phase: .committing)]
        }
        await story.gate.waitForCalls(2)
        let calls = await story.gate.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[1].logID, intent.logID)
        XCTAssertEqual(calls[1].date, intent.date)
        XCTAssertEqual(calls[1].context.accountID, DiaryDeleteTestFixture.account)
        XCTAssertEqual(calls[1].context.generation, DiaryDeleteTestFixture.generation)

        await story.success(id: UUID(1), intent: intent)
        XCTAssertNil(story.diary.displayedDay?.logs.first { $0.id == intent.logID })
        XCTAssertTrue(story.diary.deletions.records.isEmpty)
        await story.finish()
    }

    /// Plan B.2 #6: a second swipe (and a second Retry) while busy cannot
    /// issue another request.
    func testDoubleDeleteWhileBusySendsOneRequest() async {
        let story = DiaryDeleteWindowStory()
        let intent = DiaryDeleteTestFixture.intent()
        let id = await story.start()
        await story.store.send(.diaryTab(.diary(.deleteRow(id: intent.logID))))
        XCTAssertEqual(story.diary.deletions.records.count, 1)
        let callsWhileBusy = await story.gate.calls
        XCTAssertEqual(callsWhileBusy.count, 1)

        await story.failure(id: id, intent: intent)
        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.deletions(.deleteNow(intent))) {
            $0.diaryTab.diary.deletions.records = [.init(id: UUID(1), intent: intent, phase: .committing)]
        }
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        await story.store.send(.diaryTab(.diary(.deleteRow(id: intent.logID))))
        XCTAssertEqual(story.diary.deletions.records.count, 1)
        let callsAfterDoubleRetry = await story.gate.calls
        XCTAssertEqual(callsAfterDoubleRetry.count, 2)

        await story.success(id: UUID(1), intent: intent)
        XCTAssertTrue(story.diary.deletions.records.isEmpty)
        await story.finish()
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
                        case .diary(.deletions(.deleteNow)): true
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
                func recv(
                    _ matches: @escaping (DiaryTab.Action) -> Bool,
                    assert: ((inout DiaryTab.State) -> Void)? = nil,
                ) async {
                    let matcher: (DiaryDeleteMailbox<DiaryTab>.Action) -> Bool = { action in
                        guard case let .feature(actual) = action else { return false }
                        return matches(actual)
                    }
                    if let assert {
                        await store.receive(matcher, assert: assert)
                    } else {
                        await store.receive(matcher)
                    }
                }
                var request: DiaryTab.Action?
                await store.receive { action in
                    guard case let .held(actual) = action else { return false }
                    switch actual {
                    case let .diary(.deletions(.deleteNow(captured))):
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
                    await recv {
                        if case .diary(.diary(.expireSession)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.diary.cache = $0.diary.diary.cache.reset()
                        $0.diary.diary.phase = .sessionExpired(requestDate: intent.date)
                    }
                    await recv {
                        if case .diary(.latest(.expireSession)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.latest.cache = $0.diary.latest.cache.reset()
                        $0.diary.latest.phase = .sessionExpired(destinationDate: intent.date)
                    }
                } else {
                    await store.send(.feature(.diary(.stopRowWork))) { $0.diary.rowWorkStopped = true }
                }
                await recv {
                    if case .diary(.deletions(.expire)) = $0 {
                        return true
                    }; return false
                } assert: {
                    $0.diary.deletions.isStopped = true
                }
                await recv {
                    if case .diary(.rowActions(.expire)) = $0 {
                        return true
                    }; return false
                } assert: {
                    $0.diary.rowActions.isStopped = true
                }
                if unauthorized {
                    await recv { action in
                        if case let .diary(.delegate(.sessionExpired(selected, generation))) = action {
                            return selected == intent.date && generation == 7
                        }
                        return false
                    }
                    await recv {
                        if case let .delegate(.sessionExpired(selected)) = $0 {
                            return selected == intent.date
                        }; return false
                    }
                    XCTAssertTrue(store.state.diary.diary.isSessionExpired)
                    XCTAssertFalse(store.state.diary.rowWorkStopped, "Exercise expiry independently of sign-out stop.")
                }
                try await store.send(.feature(XCTUnwrap(request)))
                await store.send(.feature(.diary(.delegate(.deletionCommitted(id: UUID(0), intent: intent)))))
                await store.send(.feature(.diary(.deletions(.delegate(.failed(intent))))))
                XCTAssertNil(store.state.diary.rowFailure)
                let calls = await gate.calls
                XCTAssertTrue(calls.isEmpty)
                await store.finish()
            }
        }
        // Held deletion delegates must not cross cleanup: the emitted
        // committed delegate is captured before DiaryDay forwards it;
        // cleanup is sign-out stop or expiry alone.
        await assertEmittedDeletionDelegateCannotCrossCleanup(cleanup: 0)
        await assertEmittedDeletionDelegateCannotCrossCleanup(cleanup: 3)
    }

    private func assertEmittedDeletionDelegateCannotCrossCleanup(cleanup: Int) async {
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
                switch (cleanup, action) {
                case (_, .diaryTab(.diary(.deletions(.delegate(.committed))))),
                     (3, .diaryTab(.delegate(.sessionExpired))):
                    true
                default:
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = gate.client
            $0.sessionClient.signOut = { .completed }
        }
        func receiveHeld() async -> WindowRoot.Action {
            var captured: WindowRoot.Action?
            await store.receive { action in
                guard case let .held(actual) = action else { return false }
                captured = actual
                return true
            }
            return captured!
        }

        await store.send(.feature(.diaryTab(.diary(.deleteRow(id: intent.logID)))))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.deleteNow(intent))))) = action {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.deletions.records = [.init(id: UUID(0), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(1)
        await gate.resolve(UUID(0), .success(.deleted))
        await store.receive { action in
            if case .feature(.diaryTab(.diary(.deletions(.completed)))) = action {
                return true
            }
            return false
        } assert: {
            $0.diaryTab.diary.deletions.records[0].phase = .awaitingApply
        }
        let captured = await receiveHeld()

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
            let expiry = await receiveHeld()
            XCTAssertTrue(store.state.diaryTab.diary.diary.isSessionExpired)
            XCTAssertFalse(store.state.diaryTab.diary.rowWorkStopped)
            let before = store.state
            await store.send(.feature(captured))
            XCTAssertEqual(store.state, before, "Expiry alone must reject the already-emitted mutation delegate.")
            await store.send(.feature(expiry))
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
        } else {
            await store.send(.feature(.signOut))
            await store.receive { action in
                if case .feature(.diaryTab(.diary(.stopRowWork))) = action {
                    return true
                }
                return false
            } assert: { $0.diaryTab.diary.rowWorkStopped = true }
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
            await store.send(.feature(captured))
            XCTAssertTrue(store.state.diaryTab.diary.rowWorkStopped)
            XCTAssertTrue(store.state.diaryTab.diary.deletions.isStopped)
            XCTAssertTrue(store.state.diaryTab.diary.deletions.records.isEmpty)
            XCTAssertNil(store.state.diaryTab.diary.rowFailure)
        }
        await store.finish()
    }

    func testMoveSettlementRejectsUnrelatedApplicationsAndBusyEntriesWithRefreshHeld() async {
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
                default:
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryRowActionsClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in await reads.fetch(date) })
        }
        // Intermediate fanout plumbing is drained by pattern; the assertions
        // below are on the user-visible outcomes.
        store.exhaustivity = .off
        func receiveFeature(_ matches: @escaping (DiaryTab.Action) -> Bool) async {
            await store.receive { action in
                guard case let .feature(actual) = action else { return false }
                return matches(actual)
            }
        }
        func receiveHeld() async -> DiaryTab.Action {
            var captured: DiaryTab.Action?
            await store.receive { action in
                guard case let .held(actual) = action else { return false }
                captured = actual
                return true
            }
            return captured!
        }

        let intent = DiaryMoveIntent(
            id: UUID(0), logID: "hist-log-001", date: DiaryDeleteTestFixture.history,
            foodName: DiaryDeleteTestFixture.day.logs[0].title, toSlot: .lunch,
        )
        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        let mapped = CalCoStoreMapping.diaryLog(from: returned)
        await store.send(.feature(.diary(.moveRow(id: intent.logID, toSlot: .lunch))))
        await receiveFeature { action in
            guard case let .diary(.rowActions(.move(actual))) = action else { return false }
            return actual == intent
        }
        await gate.waitForCalls(1)
        XCTAssertEqual(store.state.diary.busyLogIDs, [intent.logID])
        XCTAssertEqual(store.state.diary.displayedDay?.logs.first?.mealSlot, .breakfast)
        let awaited0 = await reads.dates.isEmpty
        XCTAssertTrue(awaited0)

        await gate.resolve(intent.id, .success(returned))
        await receiveFeature {
            if case .diary(.rowActions(.completed)) = $0 {
                return true
            }
            return false
        }
        await receiveFeature {
            if case .diary(.rowActions(.delegate(.moved))) = $0 {
                return true
            }
            return false
        }
        await receiveFeature {
            if case .diary(.delegate(.logMoved)) = $0 {
                return true
            }
            return false
        }
        await receiveFeature { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: 7, logs: [returned])
        }
        await receiveFeature {
            if case .diary(.highlightLog) = $0 {
                return true
            }
            return false
        }
        await receiveFeature {
            if case .diary(.latest(.invalidateCachedSuggestions)) = $0 {
                return true
            }
            return false
        }
        await receiveFeature {
            if case .diary(.diary(.invalidateCachedDay)) = $0 {
                return true
            }
            return false
        }
        let application = await receiveHeld()
        await receiveFeature {
            if case .diary(.diary(.refresh)) = $0 {
                return true
            }
            return false
        }
        await reads.waitForCalls(1)

        // Unrelated applications (wrong generation/date/log) must not settle
        // the awaiting move, even though they apply to their own date.
        for applied in [
            DiaryEntries.Action.applySavedLog(
                generation: 6,
                log: mapped,
                replacingID: intent.logID,
                onDate: intent.date,
            ),
            .applySavedLog(generation: 7, log: mapped, replacingID: intent.logID, onDate: DiaryDeleteTestFixture.today),
            .applySavedLog(
                generation: 7, log: DiaryDeleteTestFixture.day.logs[1],
                replacingID: DiaryDeleteTestFixture.day.logs[1].id, onDate: intent.date,
            ),
        ] {
            await store.send(.feature(.diary(.diary(applied))))
        }
        await store.send(.feature(application))
        let settlement = await receiveHeld()
        XCTAssertEqual(store.state.diary.displayedDay?.logs.first?.mealSlot, .lunch)
        XCTAssertTrue(store.state.diary.busyLogIDs.contains(intent.logID))

        // While awaiting settlement the row stays busy: editor/delete/move/copy
        // entries are all rejected and no extra network call is made.
        for action in [
            DiaryDay.Action.diary(.delegate(.openLogEditor(id: intent.logID, date: intent.date, generation: 7))),
            .deleteRow(id: intent.logID), .moveRow(id: intent.logID, toSlot: .dinner), .copyRow(id: intent.logID),
        ] {
            await store.send(.feature(.diary(action)))
        }
        XCTAssertTrue(store.state.path.isEmpty)
        XCTAssertTrue(store.state.diary.deletions.records.isEmpty)
        let awaited1 = await gate.calls.count
        XCTAssertEqual(awaited1, 1)

        await store.send(.feature(settlement))
        XCTAssertFalse(store.state.diary.busyLogIDs.contains(intent.logID))
        XCTAssertEqual(store.state.diary.diary.completedFetchCount, 0, "Settlement must not wait for GET.")
        guard case let .inFlight(token) = store.state.diary.diary.cache.entry(for: intent.date) else {
            return XCTFail("Expected the refresh GET to remain held.")
        }
        let day = DiaryRowActionWindowStory.movedDay(returned, replacing: intent.logID)
        await reads.resolve(0, day: day)
        await receiveFeature {
            if case .diary(.diary(.diaryReceived)) = $0 {
                return true
            }
            return false
        }
        XCTAssertEqual(store.state.diary.diary.completedFetchCount, 1)
        XCTAssertEqual(store.state.diary.displayedDay?.logs.first?.mealSlot, .lunch)
        XCTAssertNil(store.state.diary.rowFailure)
        let awaited2 = await reads.dates
        XCTAssertEqual(awaited2, [DiaryDeleteTestFixture.history])
        _ = token
        await store.finish()
    }

    func testCopyRetryRetainsCapturedIntentAcrossTodayRollover() async {
        let story = DiaryRowActionWindowStory()
        let intent = await story.copy()
        XCTAssertEqual(intent.destinationDate, DiaryDeleteTestFixture.today)
        await story.store.send(.diaryTab(.diary(.copyRow(id: intent.sourceLogID))))
        let awaited3 = await story.gate.calls.count
        XCTAssertEqual(awaited3, 1, "Duplicate copy must not issue a second request.")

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
        let awaited4 = await story.gate.calls.count
        XCTAssertEqual(awaited4, 1, "A copy failure must not auto-retry.")

        // Today rolls over: the captured intent (destination, timezone, key)
        // is retained, and the failure survives the date change for retry.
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
        let awaited5 = await story.gate.calls.count
        XCTAssertEqual(awaited5, 2, "Duplicate Retry must not issue a third copy.")
        let calls = await story.gate.calls
        XCTAssertEqual(calls.last?.copy, intent)
        XCTAssertEqual(calls.last?.context.ownerID, intent.id)

        await story.finishCopy(intent, created: DiaryRowActionFixture.created())

        // A fresh copy after rollover captures the new today with a new key.
        await story.select(DiaryDeleteTestFixture.history)
        let fresh = await story.copy()
        XCTAssertNotEqual(fresh.id, intent.id)
        XCTAssertNotEqual(fresh.idempotencyKey, intent.idempotencyKey)
        XCTAssertEqual(fresh.destinationDate, nextToday)
        await story.gate.resolve(fresh.id, .failure(.requestFailed))
        await story.receiveDay(.rowActions(.completed(
            intentID: fresh.id, logID: fresh.sourceLogID, .failure(.requestFailed),
        ))) {
            $0.diaryTab.diary.rowActions.inFlight[fresh.sourceLogID] = nil
        }
        await story.receiveDay(.rowActions(.delegate(.failed(.copy(fresh))))) {
            $0.diaryTab.diary.rowFailure = .copy(fresh)
        }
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
            DiaryRowActionRules.moveTargets(for: unslotted, prefs: DiaryPrefs(enabledSlots: [.lunch, .snack])),
            [.lunch, .snack],
        )
        let canCopyCases: [(log: DiaryLog, date: LocalDiaryDate, expected: Bool)] = [
            (base, DiaryDeleteTestFixture.history, true),
            (base, DiaryDeleteTestFixture.today, false),
            (unslotted, DiaryDeleteTestFixture.history, false),
            (
                DiaryLog(id: "no-quantity", title: "No quantity",
                         itemReference: ItemReference(itemType: .product, id: "food-1")),
                DiaryDeleteTestFixture.history, false,
            ),
            (
                DiaryLog(id: "meal", title: "Meal", quantity: NutritionQuantity(amount: "100", unit: "g"),
                         itemReference: ItemReference(itemType: .meal, id: "qa-meal-1")),
                DiaryDeleteTestFixture.history, true,
            ),
        ]
        for entry in canCopyCases {
            XCTAssertEqual(
                DiaryRowActionRules.canCopy(
                    entry.log, selectedDate: entry.date, today: DiaryDeleteTestFixture.today,
                ),
                entry.expected,
            )
        }
    }

    func testParentEntriesRejectStaleMenusBusyRowsAndStoppedWork() async {
        let story = DiaryRowActionWindowStory()
        let move = await story.move()
        XCTAssertEqual(story.diary.busyLogIDs, [move.logID])

        func sendEntries(for id: String) async {
            for entry in [
                DiaryDay.Action.moveRow(id: id, toSlot: .dinner),
                .copyRow(id: id), .deleteRow(id: id),
            ] {
                await story.store.send(.diaryTab(.diary(entry)))
            }
        }
        func failMove() async {
            await story.gate.resolve(move.id, .failure(.requestFailed))
            await story.receiveDay(.rowActions(.completed(
                intentID: move.id, logID: move.logID, .failure(.requestFailed),
            ))) {
                $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
            }
            await story.receiveDay(.rowActions(.delegate(.failed(.move(move))))) {
                $0.diaryTab.diary.rowFailure = .move(move)
            }
        }

        // Busy (in-flight move) row: editor and all entries rejected.
        await story.store.send(.diaryTab(.diary(.diary(.delegate(.openLogEditor(
            id: move.logID, date: DiaryDeleteTestFixture.history, generation: 7,
        ))))))
        XCTAssertTrue(story.store.state.diaryTab.path.isEmpty)
        await sendEntries(for: move.logID)
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        XCTAssertTrue(story.diary.deletions.records.isEmpty)
        XCTAssertEqual(story.diary.rowActions.inFlight[move.logID]?.intent, .move(move))
        let awaited6 = await story.gate.calls.count
        XCTAssertEqual(awaited6, 1)

        // Deletion-owned (committing) row: entries rejected, delete untouched.
        let deleted = await story.delete(2)
        await sendEntries(for: deleted.intent.logID)
        XCTAssertEqual(
            story.diary.deletions.records,
            [.init(id: deleted.id, intent: deleted.intent, phase: .committing)],
        )
        let awaited7 = await story.deleteGate.calls.count
        XCTAssertEqual(awaited7, 1)
        let awaited8 = await story.gate.calls.count
        XCTAssertEqual(awaited8, 1)

        await failMove()
        await story.store.send(.diaryTab(.diary(.moveRow(id: "missing-log", toSlot: .lunch))))
        await story.store.send(.diaryTab(.diary(.moveRow(id: move.logID, toSlot: .breakfast))))
        XCTAssertTrue(story.diary.rowActions.inFlight.isEmpty)
        let awaited9 = await story.gate.calls.count
        XCTAssertEqual(awaited9, 1)

        // Stale menu after a date change: entries (including retry) rejected
        // while changing date, and the failure is retained.
        await story.select(DiaryDeleteTestFixture.today, settle: false)
        XCTAssertEqual(story.diary.rowFailure, .move(move))
        await sendEntries(for: move.logID)
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        XCTAssertEqual(story.diary.rowFailure, .move(move))
        XCTAssertTrue(story.diary.rowActions.inFlight.isEmpty)
        await story.finishRead(day: DiaryDaySnapshot(date: DiaryDeleteTestFixture.today))
        await story.select(DiaryDeleteTestFixture.history)

        // Retry re-enters the captured move exactly once.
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
        let awaited10 = await story.gate.calls.count
        XCTAssertEqual(awaited10, 2)

        // While changing date again, entries for other rows are also rejected.
        await story.select(DiaryDeleteTestFixture.today, settle: false)
        await sendEntries(for: deleted.intent.logID)
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let awaited11 = await story.gate.calls.count
        XCTAssertEqual(awaited11, 2)
        XCTAssertEqual(story.diary.rowActions.inFlight[move.logID]?.intent, .move(move))
        await story.finishRead(day: DiaryDaySnapshot(date: DiaryDeleteTestFixture.today))
        await failMove()

        // Copy is ineligible on today itself.
        var todayDiary = DiaryDeleteTestFixture.diary
        todayDiary.diary.today = DiaryDeleteTestFixture.history
        let todayStory = DiaryRowActionWindowStory(
            today: DiaryDeleteTestFixture.history, diary: todayDiary,
        )
        await todayStory.store.send(.diaryTab(.diary(.copyRow(id: "hist-log-001"))))
        let awaited12 = await todayStory.gate.calls.count
        XCTAssertEqual(awaited12, 0)
        await todayStory.finish()

        // Stopped work: every entry rejected, failure cleared by stop.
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
        await sendEntries(for: "hist-log-004")
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let awaited13 = await story.gate.calls.count
        XCTAssertEqual(awaited13, 2)
        await story.finish()
    }

    func testParentEntriesRejectDeletionOwnedRowThroughCommittingAndAwaitingApply() async {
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
        func recv(
            _ matches: @escaping (DiaryDay.Action) -> Bool,
            assert: ((inout DiaryDay.State) -> Void)? = nil,
        ) async {
            let matcher: (DiaryDeleteMailbox<DiaryDay>.Action) -> Bool = { action in
                guard case let .feature(actual) = action else { return false }
                return matches(actual)
            }
            if let assert {
                await store.receive(matcher, assert: assert)
            } else {
                await store.receive(matcher)
            }
        }

        let row = DiaryDeleteTestFixture.day.logs[0]
        let intent = DiaryDeleteTestFixture.intent()
        await store.send(.feature(.deleteRow(id: row.id)))
        await recv {
            if case .deletions(.deleteNow) = $0 {
                return true
            }; return false
        } assert: {
            $0.deletions.records = [.init(id: UUID(0), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(1)
        for awaiting in [false, true] {
            if awaiting {
                await gate.resolve(UUID(0), .success(.deleted))
                await recv {
                    if case .deletions(.completed) = $0 {
                        return true
                    }; return false
                } assert: {
                    $0.deletions.records[0].phase = .awaitingApply
                }
                await store.receive { action in
                    if case .held(.deletions(.delegate(.committed))) = action {
                        return true
                    }
                    return false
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
        let awaited14 = await gate.calls.count
        XCTAssertEqual(awaited14, 1)
        await store.send(.feature(.stopRowWork)) { $0.rowWorkStopped = true }
        await recv {
            if case .deletions(.expire) = $0 {
                return true
            }; return false
        } assert: {
            $0.deletions.isStopped = true
            $0.deletions.records = []
        }
        await recv {
            if case .rowActions(.expire) = $0 {
                return true
            }; return false
        } assert: {
            $0.rowActions.isStopped = true
        }
        await store.finish()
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
        await story.finish()
    }

    func testMoveCompletionAfterDateChangeUpdatesOwnerWithoutWrongDayHighlight() async {
        let story = DiaryRowActionWindowStory()
        await story.refresh()
        guard case let .inFlight(staleToken) = story.diary.diary.cache.entry(for: DiaryDeleteTestFixture.history) else {
            return XCTFail("Expected the real prewrite H request token.")
        }
        let intent = await story.move()
        await story.select(DiaryDeleteTestFixture.today)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.isEmpty, true)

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
        XCTAssertEqual(story.diary.diary.completedFetchCount, 2)
        let finalReads = await story.reads.dates
        XCTAssertEqual(finalReads, [
            DiaryDeleteTestFixture.history, DiaryDeleteTestFixture.today, DiaryDeleteTestFixture.history,
        ])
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
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.map(\.id), ["today-log-q"])

        await story.select(DiaryDeleteTestFixture.history)
        let intent = await story.copy()
        let created = DiaryRowActionFixture.created()
        await story.finishCopy(intent, created: created)
        XCTAssertNil(story.diary.highlightedLogID)
        XCTAssertEqual(story.diary.diary.visibleDay?.date, DiaryDeleteTestFixture.history)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.count, 8)
        let afterCopy = await story.reads.dates
        XCTAssertEqual(afterCopy, [today, DiaryDeleteTestFixture.history])

        let copiedDay = DiaryDaySnapshot(
            date: today, logs: [todayLog, CalCoStoreMapping.diaryLog(from: created)],
            goal: DiaryDeleteTestFixture.day.goal, prefs: DiaryDeleteTestFixture.day.prefs,
        )
        await story.select(today, settle: false)
        await story.finishRead(day: copiedDay)
        XCTAssertEqual(story.diary.diary.visibleDay?.logs.map(\.id), ["today-log-q", "created-log-0"])
        XCTAssertEqual(story.diary.diary.completedFetchCount, 3)
        let finalReads = await story.reads.dates
        XCTAssertEqual(finalReads, [today, DiaryDeleteTestFixture.history, today])
        await story.finish()
    }

    /// Plan B.5 #14: move still highlights on the visible day and copy still
    /// invalidates Today, with no DiaryTab-level feedback delegate (the
    /// exhaustive WindowRoot store would fail on any unreceived delegate).
    func testMoveStillHighlightsAndCopyStillInvalidatesTodayWithoutFeedback() async {
        let story = DiaryRowActionWindowStory()
        let move = await story.move()
        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        await story.finishMove(move, returned: returned)
        XCTAssertEqual(story.diary.highlightedLogID, returned.id)
        XCTAssertEqual(story.diary.highlightTargetDate, DiaryDeleteTestFixture.history)
        XCTAssertEqual(story.diary.displayedDay?.logs.first?.mealSlot, .lunch)
        XCTAssertEqual(story.diary.diary.completedFetchCount, 1)

        let copy = await story.copy(2)
        let created = DiaryRowActionFixture.created(2)
        // finishCopy receives no highlight action: a copy produces no
        // highlight of its own (any prior move highlight is untouched).
        await story.finishCopy(copy, created: created)
        XCTAssertEqual(story.diary.displayedDay?.date, DiaryDeleteTestFixture.history)
        XCTAssertNotNil(story.diary.diary.savedLogOverrides[DiaryDeleteTestFixture.today]?[created.id])
        XCTAssertEqual(story.diary.diary.completedFetchCount, 1)
        let reads = await story.reads.dates
        XCTAssertEqual(reads, [DiaryDeleteTestFixture.history])
        await story.finish()
    }

    func testAlternatingDeleteMoveDeleteFailuresHaveOneRecoveryOwner() async {
        let story = DiaryRowActionWindowStory()
        func failDelete(_ deleted: (id: UUID, intent: DiaryDeleteIntent), call: Int) async {
            await story.deleteGate.waitForCalls(call)
            await story.deleteGate.resolve(deleted.id, .failure(.requestFailed))
            await story.receiveDay(.deletions(.completed(deleted.id, .failure(.requestFailed)))) {
                $0.diaryTab.diary.deletions.records = []
            }
            await story.receiveDay(.deletions(.delegate(.failed(deleted.intent)))) {
                $0.diaryTab.diary.rowFailure = .delete(deleted.intent)
            }
        }
        func failMove(_ move: DiaryMoveIntent) async {
            await story.gate.resolve(move.id, .failure(.requestFailed))
            await story.receiveDay(.rowActions(.completed(
                intentID: move.id, logID: move.logID, .failure(.requestFailed),
            ))) {
                $0.diaryTab.diary.rowActions.inFlight[move.logID] = nil
            }
            await story.receiveDay(.rowActions(.delegate(.failed(.move(move))))) {
                $0.diaryTab.diary.rowFailure = .move(move)
            }
        }
        func failCopy(_ copy: DiaryCopyIntent) async {
            await story.gate.resolve(copy.id, .failure(.requestFailed))
            await story.receiveDay(.rowActions(.completed(
                intentID: copy.id, logID: copy.sourceLogID, .failure(.requestFailed),
            ))) {
                $0.diaryTab.diary.rowActions.inFlight[copy.sourceLogID] = nil
            }
            await story.receiveDay(.rowActions(.delegate(.failed(.copy(copy))))) {
                $0.diaryTab.diary.rowFailure = .copy(copy)
            }
        }

        // Latest failure wins as the single recovery owner, across kinds.
        let first = await story.delete(0)
        await failDelete(first, call: 1)
        XCTAssertEqual(story.diary.rowFailure, .delete(first.intent))
        let move = await story.move(1)
        await failMove(move)
        XCTAssertEqual(story.diary.rowFailure, .move(move))
        let third = await story.delete(2)
        await failDelete(third, call: 2)
        XCTAssertEqual(story.diary.rowFailure, .delete(third.intent))

        await story.store.send(.diaryTab(.diary(.dismissRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.clock.advance(by: .seconds(30))
        XCTAssertNil(story.diary.rowFailure)

        let copy = await story.copy(0)
        await failCopy(copy)
        await story.store.send(.diaryTab(.diary(.retryRowFailure))) {
            $0.diaryTab.diary.rowFailure = nil
        }
        await story.receiveDay(.rowActions(.copy(copy))) {
            $0.diaryTab.diary.rowActions.inFlight[copy.sourceLogID] = .init(
                intent: .copy(copy), awaitingApply: false,
            )
        }
        await story.gate.waitForCalls(3)
        await story.store.send(.diaryTab(.diary(.retryRowFailure)))
        let awaited15 = await story.gate.calls.count
        XCTAssertEqual(awaited15, 3, "Duplicate retry must not issue a second copy.")
        await failCopy(copy)

        // Stale completions for retired intents do not clear the recovery owner.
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
        let store = TestStore(initialState: DiaryTab.State(
            sessionGeneration: 7,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
            diary: DiaryDeleteTestFixture.diary,
        )) {
            DiaryDeleteMailbox(base: DiaryTab()) { action in
                if case .diary(.delegate(.openLogEditor)) = action {
                    true
                } else {
                    false
                }
            }
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryRowActionsClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { date, _ in DiaryDaySnapshot(date: date) })
        }
        func recv(
            _ matches: @escaping (DiaryTab.Action) -> Bool,
            assert: ((inout DiaryTab.State) -> Void)? = nil,
        ) async {
            let matcher: (DiaryDeleteMailbox<DiaryTab>.Action) -> Bool = { action in
                guard case let .feature(actual) = action else { return false }
                return matches(actual)
            }
            if let assert {
                await store.receive(matcher, assert: assert)
            } else {
                await store.receive(matcher)
            }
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
        await recv { action in
            guard case let .diary(.rowActions(.move(actual))) = action else { return false }
            return actual == intent
        } assert: {
            $0.diary.rowActions.inFlight[logID] = .init(intent: .move(intent), awaitingApply: false)
        }
        await gate.waitForCalls(1)
        try await store.send(.feature(XCTUnwrap(captured)))
        XCTAssertTrue(store.state.path.isEmpty, "A busy row must not present its editor after approval.")

        await store.send(.feature(.diary(.stopRowWork))) {
            $0.diary.rowWorkStopped = true
        }
        await recv {
            if case .diary(.deletions(.expire)) = $0 {
                return true
            }; return false
        } assert: {
            $0.diary.deletions.isStopped = true
        }
        await recv {
            if case .diary(.rowActions(.expire)) = $0 {
                return true
            }; return false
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
        await story.store.send(.diaryTab(.diary(.diary(.delegate(.openLogEditor(
            id: move.logID, date: DiaryDeleteTestFixture.history, generation: 7,
        ))))))
        // The exhaustive assert closure needs the full expected editor state,
        // including its presentationID, so the generated id is spelled out.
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
                presentationID: UUID(2),
            ))
        }
        let editor = try XCTUnwrap(story.store.state.diaryTab.path.last)
        guard case let .logEditor(editorState) = editor else {
            return XCTFail("The row editor was not presented after settlement.")
        }
        XCTAssertEqual(editorState.mealSlot, .lunch)
        XCTAssertEqual(editorState.logID, move.logID)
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
            await story.receiveTab(.sessionExpired(selectedDate: DiaryDeleteTestFixture.history))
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
            XCTAssertNil(story.diary.rowFailure)
            XCTAssertNil(story.diary.highlightedLogID)
            XCTAssertTrue(story.store.state.diaryTab.path.isEmpty)
            XCTAssertEqual(story.diary.diary.completedFetchCount, 0)
            let calls = await story.gate.calls.count
            XCTAssertEqual(calls, 2)
            await story.finish()
        }
    }

    func testQueuedRowRequestsAndDelegatesCannotRestartAfterCleanup() async throws {
        // Entries: direct move, and retry of a failed copy (both reach the
        // rowActions child through a held mailbox action).
        for entry in [0, 3] {
            for cleanup in 0 ..< 2 {
                let move = DiaryRowActionFixture.move()
                let copy = DiaryRowActionFixture.copy()
                var diary = DiaryDeleteTestFixture.diary
                if entry == 3 {
                    diary.rowFailure = .copy(copy)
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
                func recv(
                    _ matches: @escaping (DiaryTab.Action) -> Bool,
                    assert: ((inout DiaryTab.State) -> Void)? = nil,
                ) async {
                    let matcher: (DiaryDeleteMailbox<DiaryTab>.Action) -> Bool = { action in
                        guard case let .feature(actual) = action else { return false }
                        return matches(actual)
                    }
                    if let assert {
                        await store.receive(matcher, assert: assert)
                    } else {
                        await store.receive(matcher)
                    }
                }

                if entry == 0 {
                    await store.send(.feature(.diary(.moveRow(id: move.logID, toSlot: .lunch))))
                } else {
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
                    await recv {
                        if case .diary(.deletions(.expire)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.deletions.isStopped = true
                    }
                    await recv {
                        if case .diary(.rowActions(.expire)) = $0 {
                            return true
                        }; return false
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
                    await recv {
                        if case .diary(.diary(.expireSession)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.diary.cache = $0.diary.diary.cache.reset()
                        $0.diary.diary.phase = .sessionExpired(
                            requestDate: DiaryDeleteTestFixture.history,
                        )
                    }
                    await recv {
                        if case .diary(.latest(.expireSession)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.latest.cache = $0.diary.latest.cache.reset()
                        $0.diary.latest.phase = .sessionExpired(
                            destinationDate: DiaryDeleteTestFixture.history,
                        )
                    }
                    await recv {
                        if case .diary(.deletions(.expire)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.deletions.isStopped = true
                    }
                    await recv {
                        if case .diary(.rowActions(.expire)) = $0 {
                            return true
                        }; return false
                    } assert: {
                        $0.diary.rowActions.isStopped = true
                        $0.diary.rowActions.inFlight = [:]
                    }
                    await recv {
                        if case .diary(.delegate(.sessionExpired)) = $0 {
                            return true
                        }; return false
                    }
                    await recv {
                        if case .delegate(.sessionExpired) = $0 {
                            return true
                        }; return false
                    }
                }
                try await store.send(.feature(XCTUnwrap(request)))
                XCTAssertTrue(store.state.diary.rowActions.inFlight.isEmpty)
                let awaited16 = await gate.calls.count
                XCTAssertEqual(awaited16, 0, "A queued request must not start after cleanup.")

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

    /// Plan B.3 #10: dismissing the sheet clears the pending feedback gate so
    /// the next sheet can open; no feedback delegate is emitted.
    func testAddFoodLogDismissesSheetClearsPendingFeedbackAndAllowsNextSheet() async {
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
        }
        await store.receive(\.applyAuthoritativeMutation, DiaryMutationDelivery(generation: generation, logs: [log]))
        await store.receive(\.diary, .latest(.invalidateCachedSuggestions(generation: generation)))
        await store.receive(\.diary, .diary(.invalidateCachedDay(generation: generation, date: otherDate))) {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.otherDate)
        }
        let diaryLog = CalCoStoreMapping.diaryLog(from: log)
        await store.receive(\.diary, .diary(.applySavedLog(
            generation: generation, log: diaryLog, replacingID: "log-2", onDate: otherDate,
        ))) {
            $0.diary.diary.savedLogOverrides[self.otherDate] = ["log-2": diaryLog]
        }
        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        XCTAssertNil(store.state.pendingFoodLogFeedback)
        await store.send(.sheetDidDismiss)

        // Next sheet opens because the pending gate was cleared. Meals sheet:
        // open carries the capture context, close dismisses, and
        // a logged payload delivers drafts+logs through the same mutation fanout.
        store.exhaustivity = .off
        await store.send(.openMeals(date: date, mealSlot: .lunch))
        guard case let .meals(mealsState) = store.state.sheet else {
            return XCTFail("Expected the meals sheet to be presented")
        }
        XCTAssertEqual(mealsState.context.date, date)
        XCTAssertEqual(mealsState.context.mealSlot, .lunch)
        XCTAssertEqual(mealsState.context.accountID, accountID)
        XCTAssertEqual(mealsState.context.generation, generation)
        XCTAssertEqual(mealsState.context.origin, .sheet)
        let sheetID = mealsState.context.id
        await store.send(.sheet(.presented(.meals(.delegate(.close(
            generation: generation, presentationID: sheetID,
        ))))))
        XCTAssertNil(store.state.sheet)

        await store.send(.openMeals(date: date, mealSlot: .lunch))
        guard case let .meals(reopened) = store.state.sheet else {
            return XCTFail("Expected the meals sheet to reopen")
        }
        let draft = LogSubmissionDraft(
            item: .product(id: "food-1"), date: date, mealSlot: .lunch,
            amount: "125", unit: "g", notes: nil, timeZone: "UTC",
        )
        let mealLog = FoodLog(
            id: "log-1", logDate: date, mealSlot: .lunch,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Soup")),
            quantity: NutritionQuantity(amount: "125", unit: "g"),
        )
        let payload = MealsLoggedPayload(
            requestID: UUID(900),
            drafts: [draft],
            context: LibraryLogContext(date: date, mealSlot: .lunch),
            accountID: accountID,
            generation: generation,
            presentationID: reopened.context.id,
            result: .success([mealLog]),
        )
        await store.send(.sheet(.presented(.meals(.delegate(.logged(payload))))))
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(generation: self.generation, drafts: [draft], logs: [mealLog])
        }
        await store.receive { action in
            if case .diary(.latest(.invalidateCachedSuggestions)) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.invalidateCachedDay)) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.diary(.applySavedLog)) = action {
                return true
            }
            return false
        }
        XCTAssertEqual(store.state.diary.diary.savedLogOverrides[date]?["log-1"]?.title, "Soup")
        await store.finish()
    }

    func testSheetDismissHighlightsVisibleLogAndForwardsOpenSettings() async {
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
            diary: loadedDiary(logs: [diaryLog(id: "highlight-log")]),
        )
        initialState.pendingFoodLogFeedback = log
        let store = TestStore(initialState: initialState) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                DiaryDaySnapshot(date: requestedDate)
            })
        }

        await store.send(.sheetDidDismiss) {
            $0.pendingFoodLogFeedback = nil
        }
        await store.receive { action in
            guard case let .diary(.highlightLog(id, date)) = action else { return false }
            return id == "highlight-log" && date == self.date
        } assert: {
            $0.diary.highlightedLogID = "highlight-log"
            $0.diary.highlightTargetDate = self.date
            $0.diary.highlightRevision = UUID(0)
            $0.diary.highlightTimerArmed = false
        }
        await store.send(.openSettingsTapped(.goals))
        await store.receive(\.delegate, .openSettings(.goals))
        await store.finish()
    }

    func testDiaryRetryFromLoadedFailureKeepsDayVisibleWhileRefreshing() async {
        let day = DiaryDaySnapshot(date: date)
        guard let (_, failureToken) = DiaryEntries.Cache().request(date) else {
            return XCTFail("Expected a scratch token")
        }
        let initialState = DiaryEntries.State(
            today: today,
            phase: .loaded(
                day: day,
                activity: .failure(requestDate: date, token: failureToken, message: "offline"),
            ),
            sessionGeneration: generation,
        )
        guard let (expectedCache, retryToken) = initialState.cache.invalidate(date).request(date) else {
            return XCTFail("Expected a retry token")
        }
        let store = TestStore(initialState: initialState) {
            DiaryEntries()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, requestedGeneration in
                XCTAssertEqual(requestedDate, self.date)
                XCTAssertEqual(requestedGeneration, self.generation)
                return day
            })
        }

        await store.send(.retry) {
            $0.cache = expectedCache
            $0.phase = .loaded(
                day: day,
                activity: .refreshing(requestDate: self.date, token: retryToken),
            )
        }
        XCTAssertEqual(store.state.visibleDay, day)
        await store.receive(.diaryReceived(
            generation: generation,
            requestDate: date,
            token: retryToken,
            day: day,
        )) {
            $0.cache = $0.cache.settling(self.date, token: retryToken, result: .success(day)) ?? $0.cache
            $0.phase = .loaded(day: day, activity: .settled)
            $0.knownPrefs = day.prefs
            $0.completedFetchCount += 1
        }
        await store.finish()
    }

    private func scannerSearch() -> FoodSearch.State {
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "oats", scope: .all, results: [])
        search.isScannerPresented = true
        search.barcode = .init(
            barcodeInput: "0012345",
            lookup: .notFound(barcode: "0012345"),
            sessionGeneration: generation,
        )
        return search
    }

    func testScannerAdHocChoicesKeepHistoricalAddFoodContext() async throws {
        let context = LibraryLogContext(date: date, mealSlot: .breakfast)
        for (action, entry, route) in [
            (
                BarcodeScan.Action.createWithAI,
                FoodCreationEntry.assistant(purpose: .adHocLog),
                FoodSearch.Delegate.createAdHocWithAI(
                    date: date, mealSlot: .breakfast, generation: generation,
                ),
            ),
            (
                BarcodeScan.Action.enterManually,
                FoodCreationEntry.adHocLog,
                FoodSearch.Delegate.enterAdHocManually(
                    date: date, mealSlot: .breakfast, generation: generation,
                ),
            ),
        ] {
            let search = scannerSearch()
            var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
            state.path.append(.addFood(search))
            let pathID = try XCTUnwrap(state.path.ids.last)
            let store = TestStore(initialState: state) { DiaryTab() } withDependencies: { $0.uuid = .incrementing }
            let sheet = CustomFoodCreate.State(
                entry: entry, accountID: accountID, generation: generation,
                today: today, logContext: context, presentationID: UUID(0),
            )

            await store.send(.path(.element(id: pathID, action: .addFood(.barcode(action))))) {
                $0.path[id: pathID, case: \.addFood]?.isScannerPresented = false
                $0.path[id: pathID, case: \.addFood]?.pendingScannerRoute = route
            }
            XCTAssertNil(store.state.sheet)
            await store.send(.path(.element(id: pathID, action: .addFood(.scannerDismissed)))) {
                $0.path[id: pathID, case: \.addFood]?.pendingScannerRoute = nil
            }
            await store.receive { action in
                guard case let .path(.element(id: id, action: .addFood(.delegate(received)))) = action
                else { return false }
                return id == pathID && received == route
            } assert: {
                $0.sheet = .foodCreation(sheet)
            }
            await store.send(.sheet(.dismiss)) { $0.sheet = nil }
            await store.finish()
        }
    }

    func testScannerManualAdHocSheetExpiresThenLoggedFlowFinishes() async throws {
        let search = scannerSearch()
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let pathID = try XCTUnwrap(state.path.ids.last)
        let store = TestStore(initialState: state) { DiaryTab() } withDependencies: { $0.uuid = .incrementing }
        let context = LibraryLogContext(date: date, mealSlot: .breakfast)
        let manual = CustomFoodCreate.State(
            entry: .adHocLog, accountID: accountID, generation: generation,
            today: today, logContext: context, presentationID: UUID(0),
        )
        let manualRoute = FoodSearch.Delegate.enterAdHocManually(
            date: date, mealSlot: .breakfast, generation: generation,
        )
        await store.send(.path(.element(id: pathID, action: .addFood(.barcode(.enterManually))))) {
            $0.path[id: pathID, case: \.addFood]?.isScannerPresented = false
            $0.path[id: pathID, case: \.addFood]?.pendingScannerRoute = manualRoute
        }
        await store.send(.path(.element(id: pathID, action: .addFood(.scannerDismissed)))) {
            $0.path[id: pathID, case: \.addFood]?.pendingScannerRoute = nil
        }
        await store.receive { action in
            guard case let .path(.element(id: id, action: .addFood(.delegate(received)))) = action
            else { return false }
            return id == pathID && received == manualRoute
        } assert: {
            $0.sheet = .foodCreation(manual)
        }

        let expiry = CustomFoodCreate.Delegate.sessionExpired(generation: generation)
        await store.send(.sheet(.presented(.foodCreation(.adHoc(.delegate(.sessionExpired(generation: generation)))))))
        await store.receive { action in
            guard case let .sheet(.presented(.foodCreation(.delegate(delegate)))) = action else { return false }
            return delegate == expiry
        } assert: { $0.sheet = nil }
        await store.receive(\.delegate, .sessionExpired(selectedDate: today))
        var dismissed = search
        dismissed.isScannerPresented = false
        XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], dismissed)

        // Success path: a logged ad-hoc food pops back to the diary, delivers
        // the mutation fanout, and finishing closes the sheet with no
        // portion-feedback delegate.
        let creation = CustomFoodCreate.State(
            entry: .adHocLog, accountID: accountID, generation: generation, today: today,
            logContext: context, presentationID: UUID(1),
        )
        await store.send(.path(.element(id: pathID, action: .addFood(.delegate(manualRoute))))) {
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
            generation: generation, date: date, slot: .breakfast, presentationID: UUID(1),
        )
        await store.send(.sheet(.presented(.foodCreation(.delegate(.logged(event: event)))))) {
            $0.path.pop(from: pathID)
        }
        await store.receive(\.applyAuthoritativeMutation, DiaryMutationDelivery(generation: generation, logs: [log]))
        await store.receive(\.diary, .latest(.invalidateCachedSuggestions(generation: generation)))
        await store.receive(\.diary, .diary(.invalidateCachedDay(generation: generation, date: date))) {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.date)
        }
        let row = CalCoStoreMapping.diaryLog(from: log)
        await store.receive(\.diary, .diary(.applySavedLog(
            generation: generation, log: row, replacingID: log.id, onDate: date,
        ))) {
            $0.diary.diary.savedLogOverrides[self.date] = [log.id: row]
        }
        await store.send(.sheet(.presented(.foodCreation(.delegate(.finished(
            generation: generation, presentationID: UUID(1),
        )))))) { $0.sheet = nil }
        await store.send(.sheetDidDismiss)
    }

    func testFoodLogSessionExpiryClosesSheetAndBubbles() async {
        let store = makeStore()
        func openFoodLog(id: String, presentationID: UUID) async {
            await store.send(.path(.element(
                id: 0,
                action: .addFood(.delegate(.selectedFood(
                    id: id, date: date, mealSlot: .breakfast, generation: generation,
                    initialQuantity: nil, shortcuts: [], lookupNote: nil,
                ))),
            ))) {
                $0.sheet = .foodLog(FoodLogCreate.State(
                    foodID: id, date: self.date, slot: .breakfast,
                    generation: self.generation, accountID: self.accountID,
                    presentationID: presentationID,
                ))
            }
        }

        await store.send(.diary(.delegate(.addFood(slot: .breakfast, date: date, generation: generation)))) {
            $0.path[id: 0] = .addFood(FoodSearch.State(
                date: self.date, mealSlot: .breakfast, generation: self.generation,
            ))
        }
        await openFoodLog(id: "food-1", presentationID: UUID(0))
        await store.send(.sheet(.presented(.foodLog(.delegate(.sessionExpired(generation: generation)))))) {
            $0.sheet = nil
        }
        await store.receive(\.delegate, .sessionExpired(selectedDate: today))
        XCTAssertEqual(store.state.path.count, 1, "Closing the sheet must preserve the Add Food route.")

        await openFoodLog(id: "food-current", presentationID: UUID(1))
        let staleLog = FoodLog(
            id: "stale-generation-log", logDate: date, mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-old", name: "Old Apple")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let staleSubmission = FoodLogSubmissionSuccess(
            log: staleLog, submissionID: "old-submission", accountID: accountID,
            foodID: "food-old", foodName: "Old Apple", date: date, mealSlot: .breakfast,
            logID: staleLog.id, replayed: false,
        )
        await store.send(.sheet(.presented(.foodLog(.delegate(.logged(
            date: date, slot: .breakfast, generation: generation - 1, submission: staleSubmission,
        ))))))
        XCTAssertNil(store.state.pendingFoodLogFeedback)
        XCTAssertEqual(store.state.sheet, .foodLog(FoodLogCreate.State(
            foodID: "food-current", date: date, slot: .breakfast,
            generation: generation, accountID: accountID, presentationID: UUID(1),
        )))
        XCTAssertTrue(store.state.diary.diary.savedLogOverrides.isEmpty)
        await store.finish()
    }

    func testDirtyEditorBackDismissesOnlyEditorAndPreservesParentRoute() async {
        let store = makeStore()
        await store.send(.diary(.delegate(.addFood(slot: .dinner, date: date, generation: generation)))) {
            $0.path[id: 0] = .addFood(FoodSearch.State(
                date: self.date, mealSlot: .dinner, generation: self.generation,
            ))
        }
        let original = diaryLog()
        func editor(amount: String? = nil, confirming: Bool = false) -> FoodLogEntry.State {
            var state = FoodLogEntry.State(
                log: original, date: date, accountID: accountID,
                sessionGeneration: generation, presentationID: UUID(0),
            )
            state.amount = amount ?? state.amount
            state.isDiscardConfirmationPresented = confirming
            return state
        }
        await store.send(.path(.push(id: 1, state: .logEditor(editor())))) {
            $0.path[id: 1] = .logEditor(editor())
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.amountChanged("275"))))) {
            $0.path[id: 1] = .logEditor(editor(amount: "275"))
            $0.diary.rowMutationsBlocked = true
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.backTapped)))) {
            $0.path[id: 1] = .logEditor(editor(amount: "275", confirming: true))
            $0.diary.rowMutationsBlocked = true
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.discardCancelled)))) {
            $0.path[id: 1] = .logEditor(editor(amount: "275"))
            $0.diary.rowMutationsBlocked = true
        }
        await store.send(.path(.element(id: 1, action: .logEditor(.discardConfirmed))))
        await store.receive { action in
            if case .path(.element(id: 1, action: .logEditor(.delegate(.dismiss)))) = action {
                return true
            }
            return false
        } assert: {
            $0.path[id: 1] = nil
            $0.diary.rowMutationsBlocked = false
        }
        XCTAssertEqual(store.state.path.count, 1)
        guard case .addFood? = store.state.path[id: 0] else {
            return XCTFail("Discarding the editor should preserve its Add Food parent")
        }
        await store.finish()
    }

    /// Plan B.4 #12: editor save/delete pop the editor and apply the
    /// authoritative change.
    func testEditorSaveAndDeletePopTheEditorAndApplyAuthoritativeChanges() async {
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
        // Re-opening the top editor is deduplicated and uses the current log.
        await store.send(.diary(.delegate(.openLogEditor(id: "log-1", date: otherDate, generation: generation))))
        XCTAssertEqual(store.state.path.count, 1)
        guard case let .logEditor(currentEditor) = store.state.path[id: 0] else {
            return XCTFail("Expected the current log editor on top")
        }
        XCTAssertEqual(currentEditor.logID, "log-1")
        XCTAssertEqual(currentEditor.amount, "150")

        let savedLog = diaryLog(amount: "225")
        await store.send(.path(.element(
            id: 0,
            action: .logEditor(.delegate(.saved(
                presentationID: UUID(0),
                logID: "log-1",
                date: otherDate,
                authoritativeDiaryLog: savedLog,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 0] = nil
        }
        await store.receive(\.applyAuthoritativeMutation, DiaryMutationDelivery(
            generation: generation,
            editor: .saved(originalID: "log-1", date: otherDate, log: savedLog),
        ))
        await store.receive(\.diary, .latest(.invalidateCachedSuggestions(generation: generation)))
        await store.receive(\.diary, .diary(.invalidateCachedDay(generation: generation, date: otherDate))) {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.otherDate)
        }
        await store.receive(\.diary, .diary(.applySavedLog(
            generation: generation, log: savedLog, replacingID: "log-1", onDate: otherDate,
        ))) {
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
        await store.send(.path(.element(
            id: 1,
            action: .logEditor(.delegate(.deleted(
                presentationID: UUID(1),
                logID: "log-1",
                date: otherDate,
                generation: generation,
            ))),
        ))) {
            $0.path[id: 1] = nil
        }
        await store.receive(\.applyAuthoritativeMutation, DiaryMutationDelivery(
            generation: generation,
            editor: .deleted(id: "log-1", date: otherDate),
        ))
        await store.receive(\.diary, .latest(.invalidateCachedSuggestions(generation: generation)))
        await store.receive(\.diary, .diary(.invalidateCachedDay(generation: generation, date: otherDate)))
        await store.receive(\.diary, .diary(.applyDeletedLog(
            generation: generation, id: "log-1", onDate: otherDate,
        ))) {
            $0.diary.diary.savedLogOverrides[self.otherDate] = nil
            $0.diary.diary.deletedIDs[self.otherDate] = ["log-1"]
        }
        await store.finish()
    }

    /// Plan B.4 #13: an editor save on the visible day triggers exactly one
    /// authoritative read and the visible day becomes authoritative.
    func testEditorSaveOnVisibleDayTriggersOneAuthoritativeRead() async {
        let reads = DiaryDeleteReadGate()
        let original = diaryLog(amount: "150")
        let saved = diaryLog(amount: "200")
        let initialDay = DiaryDaySnapshot(date: date, logs: [original])
        let authoritativeDay = DiaryDaySnapshot(date: date, logs: [saved])
        var diaryEntries = DiaryEntries.State(
            date: date, today: date, sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
        )
        diaryEntries.phase = .loaded(day: initialDay, activity: .settled)
        var editor = FoodLogEntry.State(
            log: original, date: date, accountID: accountID,
            sessionGeneration: generation, presentationID: UUID(0),
        )
        editor.amount = "200"
        var initialState = DiaryTab.State(
            sessionGeneration: generation, accountID: accountID, today: date,
            diary: DiaryDay.State(
                diary: diaryEntries,
                latest: DiaryLatest.State(
                    destinationDate: date, today: date, sessionGeneration: generation,
                    phase: .idle(destinationDate: date),
                ),
            ),
        )
        initialState.path.append(.logEditor(editor))
        let store = TestStore(initialState: initialState) { DiaryTab() } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                await reads.fetch(requestedDate)
            })
        }
        // Fanout plumbing is drained by pattern; outcomes are asserted below.
        store.exhaustivity = .off
        func receive(_ matches: @escaping (DiaryTab.Action) -> Bool) async {
            await store.receive(matches)
        }

        await store.send(.path(.element(
            id: 0,
            action: .logEditor(.delegate(.saved(
                presentationID: UUID(0), logID: "log-1", date: date,
                authoritativeDiaryLog: saved, generation: generation,
            ))),
        )))
        await receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: self.generation,
                editor: .saved(originalID: "log-1", date: self.date, log: saved),
            )
        }
        await receive {
            if case .diary(.latest(.invalidateCachedSuggestions)) = $0 {
                return true
            }; return false
        }
        await receive {
            if case .diary(.diary(.invalidateCachedDay)) = $0 {
                return true
            }; return false
        }
        await receive {
            if case .diary(.diary(.applySavedLog)) = $0 {
                return true
            }; return false
        }
        await receive {
            if case .diary(.diary(.refresh)) = $0 {
                return true
            }; return false
        }
        await reads.waitForCalls(1)
        let awaited17 = await reads.dates
        XCTAssertEqual(awaited17, [date])
        XCTAssertEqual(store.state.diary.diary.visibleDay?.logs.first?.quantity?.amount, "200")

        await reads.resolve(0, day: authoritativeDay)
        await receive {
            if case .diary(.diary(.diaryReceived)) = $0 {
                return true
            }; return false
        }
        await store.finish()
        let finalReads = await reads.dates
        XCTAssertEqual(
            finalReads, [date],
            "Resolving the read must not trigger another authoritative read.",
        )
        XCTAssertEqual(store.state.diary.diary.visibleDay?.logs.first?.quantity?.amount, "200")
    }

    func testOpenNutritionClampsFutureDateAndTodayChangedUpdatesIt() async {
        var diary = loadedDiary(logs: [])
        diary.diary.phase = .loaded(
            day: DiaryDaySnapshot(date: today.addingDays(1)),
            activity: .settled,
        )
        let store = makeStore(diary: diary)
        store.exhaustivity = .off
        let nutritionID: StackElementID = 0
        await store.send(.openNutrition)
        XCTAssertEqual(store.state.path[id: nutritionID]?.nutrition?.selectedDate, today)

        let newToday = today.addingDays(2)
        await store.send(.todayChanged(newToday))
        await store.receive { action in
            guard case let .path(.element(id, action)) = action, id == nutritionID else { return false }
            guard case .nutrition(.todayChanged(newToday)) = action else { return false }
            return true
        }
        await store.receive { action in
            if case .diary(.diary(.foregroundRefresh)) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .diary(.latest(.contextChanged)) = action {
                return true
            }
            return false
        }
        XCTAssertEqual(store.state.path[id: nutritionID]?.nutrition?.selectedDate, today)
        XCTAssertEqual(store.state.diary.diary.today, newToday)
        XCTAssertEqual(store.state.diary.latest.destinationDate, today.addingDays(1))
        XCTAssertEqual(store.state.diary.latest.today, newToday)
        await store.finish()
    }

    func testDirtyLogEditorBlocksNewSplitContext() async {
        let log = DiaryLog(
            id: "log-1",
            mealSlot: .dinner,
            title: "Oats",
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        var editor = FoodLogEntry.State(
            log: log,
            date: DiaryDeleteTestFixture.history,
            accountID: DiaryDeleteTestFixture.account,
            sessionGeneration: DiaryDeleteTestFixture.generation,
            presentationID: UUID(1),
        )
        editor.amount = "250"
        var state = DiaryTab.State(
            sessionGeneration: DiaryDeleteTestFixture.generation,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
        )
        state.path.append(.logEditor(editor))
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        // A leave-guarded editor in the path is never buried by new context;
        // both actions are no-ops and the path is preserved verbatim. The
        // first send also syncs DiaryDay's row-mutation block.
        await store.send(.openNutrition) {
            $0.diary.rowMutationsBlocked = true
        }
        await store.send(.diary(.delegate(.addFood(
            slot: .lunch,
            date: DiaryDeleteTestFixture.history,
            generation: DiaryDeleteTestFixture.generation,
        ))))
        await store.send(.diary(.delegate(.openLogEditor(
            id: "log-2",
            date: DiaryDeleteTestFixture.history,
            generation: DiaryDeleteTestFixture.generation,
        ))))
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertTrue(store.state.diary.rowMutationsBlocked)
    }

    func testCleanLogEditorAllowsNewContext() async {
        let log = DiaryLog(
            id: "log-1",
            mealSlot: .dinner,
            title: "Oats",
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        let editor = FoodLogEntry.State(
            log: log,
            date: DiaryDeleteTestFixture.history,
            accountID: DiaryDeleteTestFixture.account,
            sessionGeneration: DiaryDeleteTestFixture.generation,
            presentationID: UUID(1),
        )
        var state = DiaryTab.State(
            sessionGeneration: DiaryDeleteTestFixture.generation,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
        )
        state.path.append(.logEditor(editor))
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        // Positive control: a clean editor blocks nothing.
        store.exhaustivity = .off
        await store.send(.openNutrition)
        XCTAssertEqual(store.state.path.count, 2)
        guard case .nutrition? = store.state.path.last else {
            XCTFail("openNutrition must append atop a clean editor")
            return
        }
        await store.send(.diary(.delegate(.addFood(
            slot: .lunch,
            date: DiaryDeleteTestFixture.history,
            generation: DiaryDeleteTestFixture.generation,
        ))))
        XCTAssertEqual(store.state.path.count, 3)
        XCTAssertFalse(store.state.diary.rowMutationsBlocked)
    }

    func testBusyLogEditorBlocksNewContext() async {
        let log = DiaryLog(
            id: "log-1",
            mealSlot: .dinner,
            title: "Oats",
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
        var editor = FoodLogEntry.State(
            log: log,
            date: DiaryDeleteTestFixture.history,
            accountID: DiaryDeleteTestFixture.account,
            sessionGeneration: DiaryDeleteTestFixture.generation,
            presentationID: UUID(1),
        )
        editor.phase = .saving(requestID: UUID(9))
        var state = DiaryTab.State(
            sessionGeneration: DiaryDeleteTestFixture.generation,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
        )
        state.path.append(.logEditor(editor))
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.openNutrition) {
            $0.diary.rowMutationsBlocked = true
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertTrue(store.state.diary.rowMutationsBlocked)
    }

    func testCleanLogEditorAllowsOpenLogEditor() async {
        let first = DiaryLog(id: "log-1", mealSlot: .dinner, title: "Oats",
                             quantity: NutritionQuantity(amount: "100", unit: "g"))
        let second = DiaryLog(id: "log-2", mealSlot: .lunch, title: "Rice",
                              quantity: NutritionQuantity(amount: "150", unit: "g"))
        let editor = FoodLogEntry.State(
            log: first,
            date: DiaryDeleteTestFixture.history,
            accountID: DiaryDeleteTestFixture.account,
            sessionGeneration: DiaryDeleteTestFixture.generation,
            presentationID: UUID(1),
        )
        var state = DiaryTab.State(
            sessionGeneration: DiaryDeleteTestFixture.generation,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
            diary: loadedDiary(logs: [first, second]),
        )
        state.path.append(.logEditor(editor))
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off

        // Positive control: a clean editor does not block opening another.
        await store.send(.diary(.delegate(.openLogEditor(
            id: "log-2",
            date: DiaryDeleteTestFixture.history,
            generation: DiaryDeleteTestFixture.generation,
        ))))
        XCTAssertEqual(store.state.path.count, 2)
        guard case let .logEditor(top)? = store.state.path.last else {
            XCTFail("openLogEditor must append atop a clean editor")
            return
        }
        XCTAssertEqual(top.logID, "log-2")
        XCTAssertFalse(store.state.diary.rowMutationsBlocked)
    }

    func testBusyLogEditorBlocksAddFoodAndOpenLogEditor() async {
        let log = DiaryLog(id: "log-1", mealSlot: .dinner, title: "Oats",
                           quantity: NutritionQuantity(amount: "100", unit: "g"))
        var editor = FoodLogEntry.State(
            log: log,
            date: DiaryDeleteTestFixture.history,
            accountID: DiaryDeleteTestFixture.account,
            sessionGeneration: DiaryDeleteTestFixture.generation,
            presentationID: UUID(1),
        )
        editor.phase = .saving(requestID: UUID(9))
        var state = DiaryTab.State(
            sessionGeneration: DiaryDeleteTestFixture.generation,
            accountID: DiaryDeleteTestFixture.account,
            today: DiaryDeleteTestFixture.today,
            diary: loadedDiary(logs: [log]),
        )
        state.path.append(.logEditor(editor))
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off

        await store.send(.diary(.delegate(.addFood(
            slot: .lunch,
            date: DiaryDeleteTestFixture.history,
            generation: DiaryDeleteTestFixture.generation,
        ))))
        await store.send(.diary(.delegate(.openLogEditor(
            id: "log-1",
            date: DiaryDeleteTestFixture.history,
            generation: DiaryDeleteTestFixture.generation,
        ))))
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertTrue(store.state.diary.rowMutationsBlocked)
    }

    // MARK: - Context pane

    private func makeContextStore(
        diary: DiaryDay.State,
        deleteGate: DiaryDeleteTestGate? = nil,
        rowActionGate: DiaryRowActionTestGate? = nil,
    ) -> TestStore<DiaryTab.State, DiaryTab.Action> {
        let store = TestStore(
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
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                DiaryDaySnapshot(date: requestedDate)
            })
            if let deleteGate {
                $0.logUndoClient = deleteGate.client
            }
            if let rowActionGate {
                $0.diaryRowActionsClient = rowActionGate.client
            }
        }
        store.exhaustivity = .off
        return store
    }

    private func showContextPane(
        _ store: TestStore<DiaryTab.State, DiaryTab.Action>,
    ) async {
        await store.send(.contextPaneVisibilityChanged(true))
    }

    private func receiveDiaryReceived(
        _ store: TestStore<DiaryTab.State, DiaryTab.Action>,
    ) async {
        await store.receive { action in
            if case .diary(.diary(.diaryReceived)) = action {
                return true
            }
            return false
        }
    }

    func testDayChangeClearsAddFoodAndCleanEditorButKeepsDirtyEditor() async {
        // Add Food captured the previous day, so it closes on a day change.
        let addFoodStore = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(addFoodStore)
        await addFoodStore.send(.diary(.delegate(.addFood(
            slot: .breakfast, date: date, generation: generation,
        ))))
        XCTAssertEqual(addFoodStore.state.path.count, 1)
        await addFoodStore.send(.diary(.diary(.selectDate(otherDate))))
        await receiveDiaryReceived(addFoodStore)
        XCTAssertTrue(addFoodStore.state.path.isEmpty)
        await addFoodStore.finish()

        // A clean editor likewise closes.
        let cleanStore = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(cleanStore)
        await cleanStore.send(.diary(.delegate(.openLogEditor(
            id: "log-1", date: date, generation: generation,
        ))))
        XCTAssertEqual(cleanStore.state.path.count, 1)
        await cleanStore.send(.diary(.diary(.selectDate(otherDate))))
        await receiveDiaryReceived(cleanStore)
        XCTAssertTrue(cleanStore.state.path.isEmpty)
        await cleanStore.finish()

        // A dirty editor is kept: its unsaved work must not be lost.
        let dirtyStore = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(dirtyStore)
        await dirtyStore.send(.diary(.delegate(.openLogEditor(
            id: "log-1", date: date, generation: generation,
        ))))
        guard let editorID = dirtyStore.state.path.ids.last else {
            return XCTFail("Expected an open editor")
        }
        await dirtyStore.send(.path(.element(
            id: editorID, action: .logEditor(.amountChanged("275")),
        )))
        await dirtyStore.send(.diary(.diary(.selectDate(otherDate))))
        await receiveDiaryReceived(dirtyStore)
        XCTAssertEqual(dirtyStore.state.path.count, 1)
        guard case let .logEditor(editor)? = dirtyStore.state.path.last else {
            return XCTFail("A dirty editor must survive a day change")
        }
        XCTAssertEqual(editor.amount, "275")
        await dirtyStore.finish()
    }

    func testOpeningContextReplacesPathWhileVisibleAndAppendsWhileHidden() async {
        let visible = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(visible)
        await visible.send(.diary(.delegate(.addFood(
            slot: .breakfast, date: date, generation: generation,
        ))))
        XCTAssertEqual(visible.state.path.count, 1)
        guard case .addFood? = visible.state.path.last else {
            return XCTFail("Expected Add Food as the visible context")
        }
        await visible.send(.diary(.delegate(.openLogEditor(
            id: "log-1", date: date, generation: generation,
        ))))
        XCTAssertEqual(visible.state.path.count, 1)
        guard case .logEditor? = visible.state.path.last else {
            return XCTFail("Expected the log editor to replace Add Food")
        }
        await visible.send(.openNutrition)
        XCTAssertEqual(visible.state.path.count, 1)
        guard case .nutrition? = visible.state.path.last else {
            return XCTFail("Expected nutrition to replace the log editor")
        }
        await visible.finish()

        let hidden = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await hidden.send(.diary(.delegate(.addFood(
            slot: .breakfast, date: date, generation: generation,
        ))))
        XCTAssertEqual(hidden.state.path.count, 1)
        await hidden.send(.openNutrition)
        XCTAssertEqual(hidden.state.path.count, 2)
        guard case .nutrition? = hidden.state.path.last else {
            return XCTFail("Expected nutrition appended while hidden")
        }
        await hidden.send(.diary(.delegate(.addFood(
            slot: .lunch, date: date, generation: generation,
        ))))
        XCTAssertEqual(hidden.state.path.count, 3)
        await hidden.finish()
    }

    func testDeleteOrMoveOfEditedRowClosesCleanEditor() async {
        let deleteGate = DiaryDeleteTestGate()
        let deleteStore = makeContextStore(
            diary: loadedDiary(logs: [diaryLog(), diaryLog(id: "log-2")]),
            deleteGate: deleteGate,
        )
        await showContextPane(deleteStore)
        await deleteStore.send(.diary(.delegate(.openLogEditor(
            id: "log-1", date: date, generation: generation,
        ))))
        XCTAssertEqual(deleteStore.state.path.count, 1)
        await deleteStore.send(.diary(.deleteRow(id: "log-1")))
        XCTAssertTrue(deleteStore.state.path.isEmpty)
        await deleteGate.waitForCalls(1)
        let deleteCalls = await deleteGate.calls
        XCTAssertEqual(deleteCalls.map(\.logID), ["log-1"])
        await deleteGate.resolve(deleteCalls[0].context.ownerID, .failure(.requestFailed))
        await deleteStore.finish()

        let moveGate = DiaryRowActionTestGate()
        let moveStore = makeContextStore(
            diary: loadedDiary(logs: [diaryLog(), diaryLog(id: "log-2")]),
            rowActionGate: moveGate,
        )
        await showContextPane(moveStore)
        await moveStore.send(.diary(.delegate(.openLogEditor(
            id: "log-1", date: date, generation: generation,
        ))))
        XCTAssertEqual(moveStore.state.path.count, 1)
        await moveStore.send(.diary(.moveRow(id: "log-1", toSlot: .lunch)))
        XCTAssertTrue(moveStore.state.path.isEmpty)
        await moveGate.waitForCalls(1)
        let moveCalls = await moveGate.calls
        XCTAssertEqual(moveCalls.first?.move?.logID, "log-1")
        XCTAssertEqual(moveCalls.first?.move?.toSlot, .lunch)
        await moveGate.resolve(moveCalls[0].context.ownerID, .failure(.requestFailed))
        await moveStore.finish()

        // A dirty editor is leave-guarded, so the row actions are rejected
        // underneath it and the editor stays open.
        let dirtyStore = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(dirtyStore)
        await dirtyStore.send(.diary(.delegate(.openLogEditor(
            id: "log-1", date: date, generation: generation,
        ))))
        guard let editorID = dirtyStore.state.path.ids.last else {
            return XCTFail("Expected an open editor")
        }
        await dirtyStore.send(.path(.element(
            id: editorID, action: .logEditor(.amountChanged("275")),
        )))
        await dirtyStore.send(.diary(.deleteRow(id: "log-1")))
        await dirtyStore.send(.diary(.moveRow(id: "log-1", toSlot: .lunch)))
        XCTAssertEqual(dirtyStore.state.path.count, 1)
        await dirtyStore.finish()
    }

    func testHidingContextPaneKeepsPath() async {
        let store = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(store)
        await store.send(.diary(.delegate(.addFood(
            slot: .breakfast, date: date, generation: generation,
        ))))
        XCTAssertEqual(store.state.path.count, 1)

        await store.send(.contextPaneVisibilityChanged(false))
        XCTAssertFalse(store.state.isContextPaneVisible)
        XCTAssertNil(store.state.contextPaneDate)
        XCTAssertEqual(store.state.path.count, 1)
        guard case .addFood? = store.state.path.last else {
            return XCTFail("Hiding the pane must keep the open page")
        }
        await store.finish()
    }

    func testOpenNutritionWhilePaneVisibleKeepsSingleElementAndDayChangeClearsPath() async {
        let store = makeContextStore(diary: loadedDiary(logs: [diaryLog()]))
        await showContextPane(store)
        func nutritionElements() -> Int {
            store.state.path.filter { element in
                if case .nutrition = element {
                    return true
                }
                return false
            }.count
        }

        await store.send(.openNutrition)
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(nutritionElements(), 1)
        guard case .nutrition? = store.state.path.last else {
            return XCTFail("Expected nutrition as the visible context")
        }

        await store.send(.openNutrition)
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(nutritionElements(), 1)
        guard case .nutrition? = store.state.path.last else {
            return XCTFail("Expected a second openNutrition to replace, not stack, nutrition")
        }

        await store.send(.diary(.diary(.selectDate(otherDate))))
        await receiveDiaryReceived(store)
        XCTAssertTrue(store.state.path.isEmpty)
        await store.finish()
    }

    func testNutritionLastReportRetainedOnRefreshAndClearedOnDateChangeAndExpiry() async {
        let counter = NutritionRequestCounter()
        let store = TestStore(
            initialState: NutritionDetails.State(
                date: date, today: today, sessionGeneration: generation,
            ),
        ) {
            NutritionDetails()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.nutritionDetailsClient = NutritionDetails.Client { requestedDate in
                try await counter.fetch(requestedDate)
            }
        }
        store.exhaustivity = .off
        func receiveReport(date expectedDate: LocalDiaryDate) async {
            await store.receive { action in
                guard case let .reportReceived(requestDate, _, _) = action else { return false }
                return requestDate == expectedDate
            }
        }

        await store.send(.load)
        await receiveReport(date: date)
        XCTAssertEqual(store.state.lastReport, NutritionRequestCounter.report(date: date))

        // While a same-day refresh is in flight the old report stays visible.
        await counter.setGated(true)
        await store.send(.refresh)
        XCTAssertEqual(store.state.selectedDate, date)
        XCTAssertEqual(store.state.lastReport, NutritionRequestCounter.report(date: date))
        await counter.resumeAll()
        await receiveReport(date: date)

        // Changing day discards the previous day's report.
        await store.send(.selectDate(otherDate))
        XCTAssertNil(store.state.lastReport)
        await store.receive { action in
            if case .load = action {
                return true
            }
            return false
        }
        XCTAssertNil(store.state.lastReport)
        await counter.resumeAll()
        await receiveReport(date: otherDate)
        XCTAssertEqual(store.state.lastReport, NutritionRequestCounter.report(date: otherDate))

        // Expiry also discards it, so stale totals never reappear.
        await counter.setGated(false)
        await counter.setFailsUnauthorized(true)
        await store.send(.refresh)
        await store.receive { action in
            if case .delegate(.sessionExpired) = action {
                return true
            }
            return false
        }
        XCTAssertNil(store.state.lastReport)
        XCTAssertTrue(store.state.isSessionExpired)
        await store.finish()
    }

    func testAdHocSearchActionsOpenCreationSheetWithHistoricalContextAndSavingAllowed() async throws {
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "", scope: .all, results: [])
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let pathID = try XCTUnwrap(state.path.ids.last)
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.path(.element(id: pathID, action: .addFood(.adHocEnterManuallyTapped))))
        await store.receive { action in
            guard case let .path(.element(id, action: .addFood(.delegate(.enterAdHocManually(
                capturedDate, slot, capturedGeneration,
            ))))) = action else { return false }
            return id == pathID && capturedDate == self.date
                && slot == .breakfast && capturedGeneration == self.generation
        } assert: {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .adHocLog, accountID: self.accountID, generation: self.generation,
                today: self.today, logContext: LibraryLogContext(date: self.date, mealSlot: .breakfast),
                presentationID: UUID(0),
            ))
        }
        XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
        guard case let .foodCreation(creation)? = store.state.sheet else {
            XCTFail("Manual ad-hoc entry must open the creation sheet.")
            return
        }
        XCTAssertEqual(creation.entry, .adHocLog)
        XCTAssertEqual(creation.logContext, LibraryLogContext(date: date, mealSlot: .breakfast))
        let adHoc = try XCTUnwrap(creation.adHoc)
        XCTAssertTrue(adHoc.allowsSavingFood)
        XCTAssertEqual(adHoc.mode, .logOnly)
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }

        await store.send(.path(.element(id: pathID, action: .addFood(.adHocCreateWithAITapped))))
        await store.receive { action in
            guard case let .path(.element(id, action: .addFood(.delegate(.createAdHocWithAI(
                capturedDate, slot, capturedGeneration,
            ))))) = action else { return false }
            return id == pathID && capturedDate == self.date
                && slot == .breakfast && capturedGeneration == self.generation
        } assert: {
            $0.sheet = .foodCreation(CustomFoodCreate.State(
                entry: .assistant(purpose: .adHocLog), accountID: self.accountID,
                generation: self.generation, today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: .breakfast),
                presentationID: UUID(1),
            ))
        }
        XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
        guard case let .foodCreation(aiCreation)? = store.state.sheet else {
            XCTFail("AI ad-hoc entry must open the creation sheet.")
            return
        }
        XCTAssertEqual(aiCreation.entry, .assistant(purpose: .adHocLog))
        XCTAssertEqual(aiCreation.assistant?.assistant.purpose, .adHocLog)
        XCTAssertNil(aiCreation.adHoc)
        XCTAssertEqual(aiCreation.logContext, LibraryLogContext(date: date, mealSlot: .breakfast))
        await store.send(.sheet(.dismiss)) { $0.sheet = nil }
        await store.finish()
    }

    func testAcceptedAssistantAdHocDraftInAddFoodSheetAllowsSaving() async throws {
        let reviewed = try AssistantReviewedDraft(
            purpose: .adHocLog,
            assistantMessage: "Review",
            draft: AssistantFoodDraftPayload(
                name: "Millet",
                categories: ["Breakfast"],
                nutrients: [
                    .init(code: "ENERGY_KCAL", amountPer100g: "350"),
                    .init(code: "PROTEIN_G", amountPer100g: "10"),
                    .init(code: "CARBS_G", amountPer100g: "70"),
                    .init(code: "FAT_G", amountPer100g: "3"),
                ],
                servings: [.init(unit: "portion", gramsPerUnit: "100")],
            ),
            suggestedLog: AssistantSuggestedLog(
                amount: "300", unit: "g", totalWeightGrams: "300",
            ),
            warnings: [],
        )
        let context = LibraryLogContext(date: date, mealSlot: .breakfast)
        var search = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        search.catalog.phase = .idle(query: "", scope: .all, results: [])
        var creation = CustomFoodCreate.State(
            entry: .assistant(purpose: .adHocLog),
            accountID: accountID,
            generation: generation,
            today: today,
            logContext: context,
            presentationID: UUID(0),
        )
        creation.assistant = FoodAssistantCreation.State(
            assistant: FoodAssistant.State(
                purpose: .adHocLog,
                sessionGeneration: generation,
                draft: .ready(reviewed, accepted: true),
            ),
        )
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(search))
        let pathID = try XCTUnwrap(state.path.ids.last)
        state.sheet = .foodCreation(creation)
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.sheet(.presented(.foodCreation(.assistant(.delegate(
            .acceptedReviewedDraft(purpose: .adHocLog, sessionGeneration: generation, draft: reviewed),
        )))))) {
            var expected = creation
            expected.adHoc = FoodLogCreateAdHoc.State(
                accountID: self.accountID, generation: self.generation, today: self.today,
                logContext: LibraryLogContext(date: self.date, mealSlot: .breakfast),
                presentationID: UUID(0), assistantDraft: reviewed, allowsSavingFood: true,
            )
            expected.acceptedDraft = reviewed
            expected.isReviewPresented = true
            $0.sheet = .foodCreation(expected)
        }
        XCTAssertEqual(store.state.path[id: pathID, case: \.addFood], search)
        guard case let .foodCreation(accepted)? = store.state.sheet else {
            XCTFail("Accepting the AI ad-hoc draft must keep the creation sheet.")
            return
        }
        XCTAssertEqual(accepted.adHoc?.allowsSavingFood, true)
        XCTAssertEqual(accepted.adHoc?.initialAssistantDraft, reviewed)
        XCTAssertTrue(accepted.isReviewPresented)
    }

    func testAdHocSearchActionsOnNonLastPathElementDoNothing() async throws {
        var first = FoodSearch.State(date: date, mealSlot: .breakfast, generation: generation)
        first.catalog.phase = .idle(query: "", scope: .all, results: [])
        var second = FoodSearch.State(date: date, mealSlot: .lunch, generation: generation)
        second.catalog.phase = .idle(query: "", scope: .all, results: [])
        var state = DiaryTab.State(sessionGeneration: generation, accountID: accountID, today: today)
        state.path.append(.addFood(first))
        state.path.append(.addFood(second))
        let firstID = try XCTUnwrap(state.path.ids.first)
        let store = TestStore(initialState: state) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        for action in [FoodSearch.Action.adHocEnterManuallyTapped, .adHocCreateWithAITapped] {
            await store.send(.path(.element(id: firstID, action: .addFood(action))))
            await store.receive { received in
                guard case let .path(.element(id, action: .addFood(.delegate(delegate)))) = received
                else { return false }
                switch (action, delegate) {
                case let (.adHocEnterManuallyTapped, .enterAdHocManually(
                    capturedDate, slot, capturedGeneration,
                )),
                let (.adHocCreateWithAITapped, .createAdHocWithAI(
                    capturedDate, slot, capturedGeneration,
                )):
                    return id == firstID && capturedDate == self.date
                        && slot == .breakfast && capturedGeneration == self.generation
                default:
                    return false
                }
            }
            XCTAssertNil(store.state.sheet)
            XCTAssertEqual(store.state.path[id: firstID, case: \.addFood], first)
        }
        await store.finish()
    }
}

/// Records nutrition fetch dates and returns a report for the requested day.
/// Can be gated so a test can observe state while a fetch is in flight, or
/// made to fail with a 401 to exercise session expiry.
private actor NutritionRequestCounter {
    private(set) var dates: [LocalDiaryDate] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isGated = false
    private var failsUnauthorized = false

    func setGated(_ value: Bool) {
        isGated = value
    }

    func setFailsUnauthorized(_ value: Bool) {
        failsUnauthorized = value
    }

    func resumeAll() {
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }

    func fetch(_ date: LocalDiaryDate) async throws -> NutritionDetailsReport {
        dates.append(date)
        if failsUnauthorized {
            throw NSError(domain: "NutritionRequestCounter", code: 401)
        }
        if isGated {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        return Self.report(date: date)
    }

    static func report(date: LocalDiaryDate) -> NutritionDetailsReport {
        // The model only decodes from the server payload, so fixtures are
        // built from JSON in the wire shape.
        let json = """
        {"date":"\(date.formatted)","reference":{"code":"ref","name":"Reference",\
        "authority":"Authority","jurisdiction":"Jurisdiction",\
        "population_label":"Adults","source_url":"https://example.com"},\
        "logged_items":0,"nutrients":[]}
        """
        do {
            return try JSONDecoder().decode(NutritionDetailsReport.self, from: Data(json.utf8))
        } catch {
            preconditionFailure("The nutrition report fixture no longer decodes: \(error)")
        }
    }
}
