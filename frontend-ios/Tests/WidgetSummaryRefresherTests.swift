@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

/// Gated fetch double adapted from DiaryDeleteReadGate. It deliberately
/// ignores task cancellation: a resolve after cancellation still reaches the
/// refresher, which is what proves the refresher's own guards.
actor WidgetFetchGate {
    private(set) var dates: [LocalDiaryDate] = []
    private var pending: [Int: CheckedContinuation<Result<DiaryDaySnapshot, Error>, Never>] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func fetch(_ date: LocalDiaryDate) async throws -> DiaryDaySnapshot {
        let index = dates.count
        dates.append(date)
        let result: Result<DiaryDaySnapshot, Error> = await withCheckedContinuation { continuation in
            pending[index] = continuation
            let ready = waiters.filter { dates.count >= $0.0 }
            waiters.removeAll { dates.count >= $0.0 }
            for waiter in ready {
                waiter.1.resume()
            }
        }
        return try result.get()
    }

    func waitForCalls(_ count: Int) async {
        guard dates.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func resolve(_ index: Int, with result: Result<DiaryDaySnapshot, Error>) {
        pending.removeValue(forKey: index)?.resume(returning: result)
    }
}

@MainActor
final class WidgetSummaryRefresherTests {
    private struct Fixture {
        let suite: String
        let store: WidgetSummaryStore
        let refresher: WidgetSummaryRefresher
        let reloads: LockIsolated<Int>
        let now: LockIsolated<Date>
        let backgroundBegins: LockIsolated<Int>
        let backgroundEnds: LockIsolated<Int>
    }

    private var canonicalGoal: DiaryGoalTargets {
        DiaryGoalTargets(calorieTarget: 2200, proteinTargetG: 140, carbsTargetG: 250, fatTargetG: 70)
    }

    private func makeFixture(now: Date = WidgetTestSupport.fixedGeneratedAt) -> Fixture {
        let suite = WidgetTestSupport.makeSuite()
        let store = WidgetSummaryStore(defaults: suite.defaults)
        let reloads = LockIsolated(0)
        let nowBox = LockIsolated(now)
        let begins = LockIsolated(0)
        let ends = LockIsolated(0)
        let refresher = WidgetSummaryRefresher(
            store: store,
            reload: { reloads.withValue { $0 += 1 } },
            now: { nowBox.value },
            log: { _ in },
            beginBackgroundTask: {
                begins.withValue { $0 += 1 }
                return { ends.withValue { $0 += 1 } }
            },
        )
        return Fixture(
            suite: suite.name,
            store: store,
            refresher: refresher,
            reloads: reloads,
            now: nowBox,
            backgroundBegins: begins,
            backgroundEnds: ends,
        )
    }

    private func snapshot(
        date: LocalDiaryDate = DiaryDeleteTestFixture.today,
        kcal: Double = 1560,
        protein: Double = 92,
        carbs: Double = 150,
        fat: Double = 48,
        logID: String = "log-1",
    ) -> DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: date,
            logs: [DiaryLog(
                id: logID, mealSlot: .breakfast, title: "Oats",
                calories: kcal, proteinG: protein, carbsG: carbs, fatG: fat,
            )],
            goal: canonicalGoal,
        )
    }

    private func seed(_ fixture: Fixture, _ snapshot: DiaryDaySnapshot) {
        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )
        #expect(fixture.store.save(summary))
    }

    @Test func refreshSavesAndReloadsOnceWhenChanged() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()

        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in day },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )

        #expect(fixture.reloads.value == 1)
        #expect(
            fixture.store.load() ==
                WidgetDaySummary(snapshot: day, generatedAt: WidgetTestSupport.fixedGeneratedAt),
        )
    }

    @Test func failedWeekStillSavesTodayAndKeepsKnownDays() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let today = DiaryDeleteTestFixture.today
        let yesterday = today.addingDays(-1)
        let day = snapshot()
        let week = [
            DiaryDaySummary(date: yesterday, energyKcal: 1900, proteinG: 0, carbsG: 0, fatG: 0),
            DiaryDaySummary(date: today, energyKcal: 1, proteinG: 0, carbsG: 0, fatG: 0),
        ]
        await fixture.refresher.refresh(
            today: today, fetch: { _ in day }, fetchWeek: { _ in week }, isCurrent: { true },
        )
        let expected = [WidgetDaySummary.Day(date: yesterday.formatted, kcal: 1900)]
        #expect(fixture.store.load()?.pastDays == expected, "today's total comes from the diary")

        let later = snapshot(kcal: 2000)
        await fixture.refresher.refresh(
            today: today, fetch: { _ in later }, fetchWeek: { _ in throw DiaryServiceError.server("boom") },
            isCurrent: { true },
        )
        #expect(fixture.store.load()?.eaten.kcal == 2000)
        #expect(fixture.store.load()?.pastDays == expected)
    }

    @Test func todayIsSavedBeforeASlowWeekArrives() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let today = DiaryDeleteTestFixture.today
        let yesterday = today.addingDays(-1)
        let day = snapshot()
        let (weekGate, openGate) = AsyncStream<Void>.makeStream()
        let (saved, didSave) = AsyncStream<Void>.makeStream()
        let refresher = WidgetSummaryRefresher(
            store: fixture.store, reload: { didSave.yield() }, log: { _ in }, beginBackgroundTask: { {} },
        )

        let task = Task {
            await refresher.refresh(
                today: today,
                fetch: { _ in day },
                fetchWeek: { _ in
                    for await _ in weekGate {
                        break
                    }
                    return [DiaryDaySummary(date: yesterday, energyKcal: 1900, proteinG: 0, carbsG: 0, fatG: 0)]
                },
                isCurrent: { true },
            )
        }
        for await _ in saved {
            break
        }
        #expect(fixture.store.load()?.date == today.formatted)
        #expect(fixture.store.load()?.pastDays == [])

        openGate.yield()
        await task.value
        #expect(fixture.store.load()?.pastDays == [WidgetDaySummary.Day(date: yesterday.formatted, kcal: 1900)])
    }

    @Test func unauthorizedWeekClearsTheSnapshot() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()
        seed(fixture, day)
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today, fetch: { _ in day },
            fetchWeek: { _ in throw DiaryServiceError.unauthorized }, isCurrent: { true },
        )
        #expect(fixture.store.load() == nil)
    }

    @Test func unchangedTotalsWithNewerNowDoNotReloadAndKeepStoredGeneratedAt() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()

        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in day },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )
        #expect(fixture.reloads.value == 1)

        fixture.now.withValue { $0 = WidgetTestSupport.fixedGeneratedAt.addingTimeInterval(3600) }
        let sameTotals = snapshot(logID: "log-other")
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in sameTotals },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )

        #expect(fixture.reloads.value == 1)
        #expect(fixture.store.load()?.generatedAt == WidgetTestSupport.fixedGeneratedAt)
    }

    @Test func changedTotalsReloadOnceMore() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }

        let initialDay = snapshot()
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in initialDay },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )
        #expect(fixture.reloads.value == 1)

        fixture.now.withValue { $0 = WidgetTestSupport.fixedGeneratedAt.addingTimeInterval(60) }
        let changedDay = snapshot(kcal: 2000, protein: 100, carbs: 200, fat: 60)
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in changedDay },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )

        #expect(fixture.reloads.value == 2)
        #expect(fixture.store.load()?.eaten.kcal == 2000)
        #expect(fixture.store.load()?.eaten.proteinG == 100)
    }

    @Test func staleGenerationWhileFetchGatedWritesNothing() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()
        let current = LockIsolated(true)

        let task = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { current.value },
            )
        }
        await gate.waitForCalls(1)
        current.withValue { $0 = false }
        await gate.resolve(0, with: .success(snapshot(kcal: 2000)))
        await task.value

        #expect(fixture.store.load() == nil)
        #expect(fixture.reloads.value == 0)
    }

    @Test func secondRefreshCancelsFirstAndLateFirstResultDoesNotWrite() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()

        let first = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)

        let second = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(2)

        let secondDay = snapshot(kcal: 2000, protein: 100, carbs: 200, fat: 60, logID: "second")
        await gate.resolve(1, with: .success(secondDay))
        await second.value
        #expect(fixture.store.load()?.eaten.kcal == 2000)
        #expect(fixture.reloads.value == 1)

        let firstDay = snapshot(kcal: 500, protein: 20, carbs: 50, fat: 10, logID: "first")
        await gate.resolve(0, with: .success(firstDay))
        await first.value

        #expect(fixture.store.load()?.eaten.kcal == 2000)
        #expect(fixture.store.load()?.eaten.proteinG == 100)
        #expect(fixture.reloads.value == 1)
    }

    /// Regression pin: an unauthorized failure from a superseded refresh must
    /// not clear the snapshot a newer refresh has since saved. The
    /// unauthorized catch is gated on the refresh still being current.
    @Test func lateUnauthorizedFromSupersededRefreshDoesNotClearNewerSnapshot() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()

        let first = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)

        let second = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(2)

        let secondDay = snapshot(kcal: 2000, protein: 100, carbs: 200, fat: 60, logID: "second")
        await gate.resolve(1, with: .success(secondDay))
        await second.value
        let expected = WidgetDaySummary(
            snapshot: secondDay,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )
        #expect(fixture.store.load() == expected)
        #expect(fixture.reloads.value == 1)

        await gate.resolve(0, with: .failure(DiaryServiceError.unauthorized))
        await first.value

        #expect(fixture.store.load() == expected)
        #expect(fixture.reloads.value == 1)
    }

    @Test func clearCancelsInFlightAndLateResolveWritesNothing() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()
        seed(fixture, snapshot())

        let task = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)

        await fixture.refresher.clear()
        #expect(fixture.store.load() == nil)
        #expect(fixture.reloads.value == 1)

        await gate.resolve(0, with: .success(snapshot(kcal: 2000)))
        await task.value

        #expect(fixture.store.load() == nil)
        #expect(fixture.reloads.value == 1)
    }

    @Test func unauthorizedClearsAndReloadsForServiceAndNSError401() async {
        let errors: [Error] = [
            DiaryServiceError.unauthorized,
            NSError(domain: "WidgetSummaryRefresherTests", code: 401),
        ]
        for error in errors {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            seed(fixture, snapshot())
            let thrown = error

            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw thrown },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )

            #expect(fixture.store.load() == nil, "error \(error)")
            #expect(fixture.reloads.value == 1, "error \(error)")
        }
    }

    @Test func unauthorizedOnEmptyStoreDoesNotReload() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }

        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in throw DiaryServiceError.unauthorized },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )

        #expect(fixture.store.load() == nil)
        #expect(fixture.reloads.value == 0)
    }

    @Test func transientAndServerErrorsLeaveSnapshotUntouched() async {
        let errors: [DiaryServiceError] = [.server("boom"), .networkUnavailable, .unknown]
        for error in errors {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            let day = snapshot()
            seed(fixture, day)

            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw error },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )

            #expect(
                fixture.store.load() ==
                    WidgetDaySummary(snapshot: day, generatedAt: WidgetTestSupport.fixedGeneratedAt),
                "error \(error)",
            )
            #expect(fixture.reloads.value == 0, "error \(error)")
        }
    }

    @Test func cancellationErrorsLeaveSnapshotUntouched() async {
        let errors: [Error] = [CancellationError(), DiaryServiceError.cancelled, URLError(.cancelled)]
        for error in errors {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            let day = snapshot()
            seed(fixture, day)
            let thrown = error

            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw thrown },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )

            #expect(
                fixture.store.load() ==
                    WidgetDaySummary(snapshot: day, generatedAt: WidgetTestSupport.fixedGeneratedAt),
                "error \(error)",
            )
            #expect(fixture.reloads.value == 0, "error \(error)")
        }
    }

    @Test func nilStoreRefreshAndClearNeverFetchOrReload() async {
        let gate = WidgetFetchGate()
        let reloads = LockIsolated(0)
        let begins = LockIsolated(0)
        let ends = LockIsolated(0)
        let refresher = WidgetSummaryRefresher(
            store: nil,
            reload: { reloads.withValue { $0 += 1 } },
            now: { WidgetTestSupport.fixedGeneratedAt },
            log: { _ in },
            beginBackgroundTask: {
                begins.withValue { $0 += 1 }
                return { ends.withValue { $0 += 1 } }
            },
        )

        await refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { date in try await gate.fetch(date) },
            fetchWeek: { _ in [] },
            isCurrent: { true },
        )
        await refresher.clear()

        let dates = await gate.dates
        #expect(dates.isEmpty)
        #expect(reloads.value == 0)
        #expect(begins.value == 0)
        #expect(ends.value == 0)
    }

    @Test func clearEmptyAndSecondClearDoNotReload() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }

        await fixture.refresher.clear()
        #expect(fixture.reloads.value == 0)

        seed(fixture, snapshot())
        await fixture.refresher.clear()
        #expect(fixture.reloads.value == 1)
        #expect(fixture.store.load() == nil)

        await fixture.refresher.clear()
        #expect(fixture.reloads.value == 1)
    }

    @Test func refreshForHistoryFetchesHistoryAndSavesSnapshotDate() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()
        let history = DiaryDeleteTestFixture.history

        let task = Task {
            await fixture.refresher.refresh(
                today: history,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)
        let dates = await gate.dates
        #expect(dates == [history])

        await gate.resolve(0, with: .success(snapshot(date: history)))
        await task.value

        #expect(fixture.store.load()?.date == history.formatted)
        #expect(fixture.reloads.value == 1)
    }

    @Test func backgroundTaskEndsOnSuccessFailureAndUnauthorized() async {
        do {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            let day = snapshot()
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in day },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
            #expect(fixture.backgroundBegins.value == 1)
            #expect(fixture.backgroundEnds.value == 1)
        }
        do {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            seed(fixture, snapshot())
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw DiaryServiceError.server("boom") },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
            #expect(fixture.backgroundBegins.value == 1)
            #expect(fixture.backgroundEnds.value == 1)
            #expect(fixture.store.load() != nil)
        }
        do {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            seed(fixture, snapshot())
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw DiaryServiceError.unauthorized },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
            #expect(fixture.backgroundBegins.value == 1)
            #expect(fixture.backgroundEnds.value == 1)
            #expect(fixture.store.load() == nil)
        }
    }

    @Test func backgroundTaskNotEndedWhileGatedFetchPending() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()

        let task = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                fetchWeek: { _ in [] },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)
        #expect(fixture.backgroundBegins.value == 1)
        #expect(fixture.backgroundEnds.value == 0)

        await gate.resolve(0, with: .success(snapshot()))
        await task.value

        #expect(fixture.backgroundBegins.value == 1)
        #expect(fixture.backgroundEnds.value == 1)
    }

    @Test func liveClientRecordsGenerationsGatesSaveAndClearClearsStore() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()
        let recordedGenerations = LockIsolated<[UInt64]>([])
        let client = WidgetSummaryClient.live(
            refresher: fixture.refresher,
            fetch: { _ in day },
            fetchWeek: { _ in [] },
            isCurrentGeneration: { generation in
                recordedGenerations.withValue { $0.append(generation) }
                return generation == 42
            },
        )

        await client.refresh(DiaryDeleteTestFixture.today, 42)
        let expected = WidgetDaySummary(
            snapshot: day,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )
        #expect(Set(recordedGenerations.value) == [42])
        #expect(fixture.store.load() == expected)
        #expect(fixture.reloads.value == 1)

        await client.refresh(DiaryDeleteTestFixture.today, 7)
        #expect(recordedGenerations.value.last == 7)
        #expect(fixture.store.load() == expected)
        #expect(fixture.reloads.value == 1)

        await client.clear()
        #expect(fixture.store.load() == nil)
        #expect(fixture.reloads.value == 2)
    }
}
