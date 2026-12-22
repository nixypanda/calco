@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class DiaryEditorBridgeTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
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
            Issue.record("Expected a refresh request token")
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

    @Test func authoritativeSavedAndDeletedLogsSurviveStaleRefetch() async {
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
                Issue.record("Expected a fresh request token")
                return
            }
            await store.send(DiaryEntries.Action.diaryReceived(
                generation: generation, requestDate: date, token: token, day: initialDay,
            ))
            #expect(store.state.visibleDay?.logs.first?.quantity?.amount == "200")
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
                Issue.record("Expected a fresh request token")
                return
            }
            await store.send(DiaryEntries.Action.diaryReceived(
                generation: generation, requestDate: date, token: token, day: initialDay,
            ))
            #expect(store.state.visibleDay?.logs.isEmpty ?? false)
        }
    }

    @Test func heldPreWriteGetInvalidatedDuplicateCoalescesAndCancelledReleases() async {
        let held = DiaryDeleteReadGate()
        let original = log(amount: "150")
        let saved = log(amount: "200")
        let stalePreWriteDay = day(logs: [original])
        let authoritativeDay = day(logs: [saved])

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
        #expect(heldCount1 == 1)
        guard case let .inFlight(preWriteToken) = store.state.cache.entry(for: date) else {
            Issue.record("Expected a held pre-write in-flight request")
            return
        }

        await store.send(.invalidateCachedDay(generation: generation, date: date)) {
            $0.cache = $0.cache.invalidate(self.date)
        }

        await held.resolve(0, day: stalePreWriteDay)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: preWriteToken, day: stalePreWriteDay,
        ))
        #expect(store.state.completedFetchCount == 0)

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

        await store.send(.refresh) { self.beginRefresh(&$0, day: self.day(logs: [saved])) }

        await held.waitForCalls(2)

        guard case let .inFlight(postWriteToken) = store.state.cache.entry(for: date) else {
            Issue.record("Expected an in-flight post-mutation authoritative read")
            return
        }
        await held.resolve(1, day: authoritativeDay)

        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: postWriteToken, day: authoritativeDay,
        )) {
            $0.savedLogOverrides = [:]
            self.settleRead(&$0, day: authoritativeDay, token: postWriteToken)
        }
        #expect(store.state.completedFetchCount == 1)

        await store.send(.refresh) { self.beginRefresh(&$0, day: authoritativeDay) }
        await held.waitForCalls(3)
        guard case let .inFlight(cancelledToken) = store.state.cache.entry(for: date) else {
            Issue.record("Expected the held refresh token")
            return
        }
        await store.send(.diaryFailed(
            generation: generation, requestDate: date, token: cancelledToken, error: .cancelled,
        )) {
            $0.cache = $0.cache.invalidate(self.date)
            $0.phase = .loaded(day: authoritativeDay, activity: .settled)
        }
        guard case .notRequested = store.state.cache.entry(for: date) else {
            Issue.record("Cancelled read left its token parked in the cache")
            return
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
        #expect(store.state.completedFetchCount == 1)
        guard case .notRequested = store.state.cache.entry(for: date) else {
            Issue.record("Late cancelled completion re-parked a token in the cache")
            return
        }
        await store.send(.refresh) { self.beginRefresh(&$0, day: authoritativeDay) }
        await held.waitForCalls(4)
        let heldCount4 = await held.dates.count
        #expect(heldCount4 == 4)
        guard case let .inFlight(retryToken) = store.state.cache.entry(for: date) else {
            Issue.record("Expected the next refresh token to be in flight")
            return
        }
        await held.resolve(3, day: authoritativeDay)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: retryToken, day: authoritativeDay,
        )) { self.settleRead(&$0, day: authoritativeDay, token: retryToken) }
    }
}
