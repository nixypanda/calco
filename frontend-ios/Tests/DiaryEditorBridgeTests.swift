@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryEditorBridgeTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 16)
    private let generation: UInt64 = 42

    private func log(id: String = "log-1", amount: String) -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: .breakfast,
            title: "Oats",
            quantity: NutritionQuantity(amount: amount, unit: "g"),
            notes: "original",
        )
    }

    private func day(logs: [DiaryLog]) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date,
            logs: logs,
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 200, fatTargetG: 70),
            prefs: DiaryPrefs(),
        )
    }

    private func store(day: DiaryDaySnapshot) -> TestStore<DiaryEntries.State, DiaryEntries.Action> {
        TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(day: day, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(date, value: day),
            ),
        ) {
            DiaryEntries()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { _, _ in day })
        }
    }

    private func beginRefresh(_ state: inout DiaryEntries.State, day: DiaryDaySnapshot) {
        var cache = state.cache.invalidate(date)
        guard let (inFlight, token) = cache.request(date) else {
            XCTFail("Expected a refresh request token")
            return
        }
        cache = inFlight
        state.cache = cache
        state.phase = .loaded(day: day, activity: .refreshing(requestDate: date, token: token))
        state.pendingGoalOverride = nil
        state.pendingPrefsOverride = nil
    }

    private func settleRead(_ state: inout DiaryEntries.State, day: DiaryDaySnapshot, token: DiaryEntries.Token) {
        state.completedFetchCount += 1
        state.cache = state.cache.settling(date, token: token, result: .success(day)) ?? state.cache
        state.phase = .loaded(day: day, activity: .settled)
        state.knownPrefs = day.prefs
    }

    func testAuthoritativeSavedAndDeletedLogsSurviveStaleRefetch() async {
        do {
            let original = log(amount: "150")
            let saved = log(amount: "200")
            let initialDay = day(logs: [original])
            let store = store(day: initialDay)

            await store.send(.applySavedLog(
                generation: generation, log: saved, replacingID: saved.id, onDate: date,
            )) {
                let updated = self.day(logs: [saved])
                $0.savedLogOverrides = [self.date: ["log-1": saved]]
                $0.phase = .loaded(day: updated, activity: .settled)
                $0.cache = $0.cache.invalidate(self.date).seed(self.date, value: updated)
            }
            await store.send(.invalidateCachedDay(generation: generation, date: date)) {
                $0.cache = $0.cache.invalidate(self.date)
            }
            guard let (_, token) = store.state.cache.request(date) else {
                return XCTFail("Expected a fresh request token")
            }
            await store.send(DiaryEntries.Action.diaryReceived(
                generation: generation, requestDate: date, token: token, day: initialDay,
            ))
            XCTAssertEqual(store.state.visibleDay?.logs.first?.quantity?.amount, "200")
        }
        do {
            let original = log(amount: "150")
            let initialDay = day(logs: [original])
            let store = store(day: initialDay)

            await store.send(.applyDeletedLog(
                generation: generation, id: "log-1", onDate: date,
            )) {
                let updated = self.day(logs: [])
                $0.deletedIDs = [self.date: ["log-1"]]
                $0.phase = .loaded(day: updated, activity: .settled)
                $0.cache = $0.cache.invalidate(self.date).seed(self.date, value: updated)
            }

            await store.send(.invalidateCachedDay(generation: generation, date: date)) {
                $0.cache = $0.cache.invalidate(self.date)
            }
            guard let (_, token) = store.state.cache.request(date) else {
                return XCTFail("Expected a fresh request token")
            }
            await store.send(DiaryEntries.Action.diaryReceived(
                generation: generation, requestDate: date, token: token, day: initialDay,
            ))
            XCTAssertTrue(store.state.visibleDay?.logs.isEmpty ?? false)
        }
    }

    func testMutationNoticeGuardsStaleCompletionAndTabProjection() async {
        do {
            do {
                let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
                let store = store(day: day(logs: [log(amount: "150")]))

                await store.send(.showMutationNotice(
                    generation: generation + 1, date: date, notice: notice,
                ))
                await store.send(.showMutationNotice(
                    generation: generation, date: otherDate, notice: notice,
                ))
                XCTAssertNil(store.state.mutationNotice)

                await store.send(.showMutationNotice(generation: generation, date: date, notice: notice)) {
                    $0.mutationNotice = notice
                }
                await store.send(.clearMutationNotice) {
                    $0.mutationNotice = nil
                }
            }
            do {
                let cache = DiaryEntries.Cache().reset()
                guard let (inFlight, token) = cache.request(date) else {
                    return XCTFail("Expected a fresh request token")
                }
                let store = TestStore(
                    initialState: DiaryEntries.State(
                        today: date,
                        phase: .initialLoading(requestDate: date, token: token),
                        sessionGeneration: generation,
                        cache: inFlight,
                    ),
                ) {
                    DiaryEntries()
                }

                await store.send(DiaryEntries.Action.diaryReceived(
                    generation: generation + 1, requestDate: date, token: token, day: day(logs: []),
                ))
                await store.send(DiaryEntries.Action.diaryReceived(
                    generation: generation, requestDate: otherDate, token: token, day: day(logs: []),
                ))
                XCTAssertEqual(store.state.completedFetchCount, 0)
                XCTAssertEqual(store.state.phase, .initialLoading(requestDate: date, token: token))
            }
        }
        do {
            let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
            let store = TestStore(
                initialState: DiaryTab.State(
                    sessionGeneration: generation,
                    accountID: "acct-1",
                    today: date,
                    diary: DiaryDay.State(date: date, today: date, sessionGeneration: generation),
                ),
            ) {
                DiaryTab()
            }

            await store.send(.diary(.delegate(.mutationNoticeReady(
                generation: generation, date: otherDate, notice: notice,
            ))))
            XCTAssertNil(store.state.diary.diary.mutationNotice)

            await store.send(.diary(.delegate(.mutationNoticeReady(
                generation: generation + 1, date: date, notice: notice,
            ))))
            await store.receive { action in
                guard case let .diary(.diary(.showMutationNotice(
                    receivedGeneration,
                    receivedDate,
                    receivedNotice,
                ))) = action
                else { return false }
                return receivedGeneration == self.generation
                    && receivedDate == self.date
                    && receivedNotice == notice
            } assert: {
                $0.diary.diary.mutationNotice = notice
            }
        }
    }

    func testMutationNoticeWaitsForAuthoritativeReadCompletion() async {
        let cache = DiaryEntries.Cache().reset()
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected a fresh request token")
        }
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(
                    day: day(logs: []),
                    activity: .refreshing(requestDate: date, token: token),
                ),
                sessionGeneration: generation,
                cache: inFlight,
            ),
        ) {
            DiaryEntries()
        }

        await store.send(DiaryEntries.Action.queueMutationNotice(generation: generation, date: date, notice: notice)) {
            $0.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation, date: self.date, notice: notice,
            )
        }
        XCTAssertNil(store.state.mutationNotice, "A queued notice must not be shown before the GET")

        await store.send(DiaryEntries.Action.queueMutationNotice(
            generation: generation + 1, date: date, notice: notice,
        ))
        XCTAssertNotNil(store.state.pendingMutationNotice)
        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation + 1, requestDate: date, token: token, day: day(logs: []),
        ))
        XCTAssertNil(store.state.mutationNotice)

        let fresh = day(logs: [])
        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: token, day: fresh,
        )) {
            $0.pendingMutationNotice = nil
            self.settleRead(&$0, day: fresh, token: token)
        }
        await store.receive(DiaryEntries.Action.delegate(.mutationNoticeReady(
            generation: generation, date: date, notice: notice,
        )))
    }

    func testHeldPreWriteGetInvalidatedDuplicateCoalescesAndCancelledReleases() async {
        let held = DiaryDeleteReadGate()
        let original = log(amount: "150")
        let saved = log(amount: "200")
        let stalePreWriteDay = day(logs: [original])
        let authoritativeDay = day(logs: [saved])
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")

        let initialDay = day(logs: [original])
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(day: initialDay, activity: .settled),
                sessionGeneration: generation,
                cache: DiaryEntries.Cache().seed(date, value: initialDay),
            ),
        ) {
            DiaryEntries()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, _ in
                await held.fetch(requestedDate)
            })
        }

        await store.send(.refresh) { self.beginRefresh(&$0, day: initialDay) }
        await held.waitForCalls(1)
        await store.send(.refresh)
        let heldCount1 = await held.dates.count
        XCTAssertEqual(heldCount1, 1)
        guard case let .inFlight(preWriteToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected a held pre-write in-flight request")
        }

        await store.send(.invalidateCachedDay(generation: generation, date: date)) {
            $0.cache = $0.cache.invalidate(self.date)
        }

        await held.resolve(0, day: stalePreWriteDay)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: preWriteToken, day: stalePreWriteDay,
        ))
        XCTAssertNil(store.state.mutationNotice)
        XCTAssertNil(store.state.pendingMutationNotice)
        XCTAssertEqual(store.state.completedFetchCount, 0)

        await store.send(.applySavedLog(
            generation: generation, log: saved, replacingID: "log-1", onDate: date,
        )) {
            let updated = self.day(logs: [saved])
            $0.savedLogOverrides = [self.date: ["log-1": saved]]
            $0.phase = .loaded(
                day: updated,
                activity: .refreshing(requestDate: self.date, token: preWriteToken),
            )
        }

        await store.send(.queueMutationNotice(generation: generation, date: date, notice: notice)) {
            $0.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation, date: self.date, notice: notice,
            )
        }

        await store.send(.refresh) { self.beginRefresh(&$0, day: self.day(logs: [saved])) }

        await held.waitForCalls(2)

        guard case let .inFlight(postWriteToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected an in-flight post-mutation authoritative read")
        }
        await held.resolve(1, day: authoritativeDay)

        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: postWriteToken, day: authoritativeDay,
        )) {
            $0.pendingMutationNotice = nil
            $0.savedLogOverrides = [:]
            self.settleRead(&$0, day: authoritativeDay, token: postWriteToken)
        }
        await store.receive(DiaryEntries.Action.delegate(.mutationNoticeReady(
            generation: generation, date: date, notice: notice,
        )))
        XCTAssertNil(store.state.mutationNotice)
        XCTAssertEqual(store.state.completedFetchCount, 1)

        await store.send(.refresh) { self.beginRefresh(&$0, day: authoritativeDay) }
        await held.waitForCalls(3)
        guard case let .inFlight(cancelledToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected the held refresh token")
        }
        await store.send(.diaryFailed(
            generation: generation, requestDate: date, token: cancelledToken, error: .cancelled,
        )) {
            $0.cache = $0.cache.invalidate(self.date)
            $0.phase = .loaded(day: authoritativeDay, activity: .settled)
        }
        guard case .notRequested = store.state.cache.entry(for: date) else {
            return XCTFail("Cancelled read left its token parked in the cache")
        }
        // The refresh above spawned a real effect parked in the gate; a
        // manually sent diaryFailed does not cancel it (and the gate's
        // continuation ignores task cancellation). Resolve it so its late
        // completion arrives and is dropped as a stale token, leaving no
        // effect running.
        await held.resolve(2, day: authoritativeDay)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: cancelledToken, day: authoritativeDay,
        ))
        XCTAssertEqual(store.state.completedFetchCount, 1)
        guard case .notRequested = store.state.cache.entry(for: date) else {
            return XCTFail("Late cancelled completion re-parked a token in the cache")
        }
        await store.send(.refresh) { self.beginRefresh(&$0, day: authoritativeDay) }
        await held.waitForCalls(4)
        let heldCount4 = await held.dates.count
        XCTAssertEqual(heldCount4, 4)
        guard case let .inFlight(retryToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected the next refresh token to be in flight")
        }
        await held.resolve(3, day: authoritativeDay)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: retryToken, day: authoritativeDay,
        )) { self.settleRead(&$0, day: authoritativeDay, token: retryToken) }
    }
}
