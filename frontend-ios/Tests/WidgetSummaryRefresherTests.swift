@testable import CalCo
import ComposableArchitecture
import Foundation
import XCTest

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
final class WidgetSummaryRefresherTests: XCTestCase {
    private struct Fixture {
        let suite: String
        let defaults: UserDefaults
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
            defaults: suite.defaults,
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
        XCTAssertTrue(fixture.store.save(summary))
    }

    func testRefreshSavesAndReloadsOnceWhenChanged() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()

        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in day },
            isCurrent: { true },
        )

        XCTAssertEqual(fixture.reloads.value, 1)
        XCTAssertEqual(
            fixture.store.load(),
            WidgetDaySummary(snapshot: day, generatedAt: WidgetTestSupport.fixedGeneratedAt),
        )
    }

    func testUnchangedTotalsWithNewerNowDoNotReloadAndKeepStoredGeneratedAt() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()

        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in day },
            isCurrent: { true },
        )
        XCTAssertEqual(fixture.reloads.value, 1)

        fixture.now.withValue { $0 = WidgetTestSupport.fixedGeneratedAt.addingTimeInterval(3600) }
        let sameTotals = snapshot(logID: "log-other")
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in sameTotals },
            isCurrent: { true },
        )

        XCTAssertEqual(fixture.reloads.value, 1)
        XCTAssertEqual(fixture.store.load()?.generatedAt, WidgetTestSupport.fixedGeneratedAt)
    }

    func testChangedTotalsReloadOnceMore() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }

        let initialDay = snapshot()
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in initialDay },
            isCurrent: { true },
        )
        XCTAssertEqual(fixture.reloads.value, 1)

        fixture.now.withValue { $0 = WidgetTestSupport.fixedGeneratedAt.addingTimeInterval(60) }
        let changedDay = snapshot(kcal: 2000, protein: 100, carbs: 200, fat: 60)
        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in changedDay },
            isCurrent: { true },
        )

        XCTAssertEqual(fixture.reloads.value, 2)
        XCTAssertEqual(fixture.store.load()?.eaten.kcal, 2000)
        XCTAssertEqual(fixture.store.load()?.eaten.proteinG, 100)
    }

    func testStaleGenerationWhileFetchGatedWritesNothing() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()
        let current = LockIsolated(true)

        let task = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { current.value },
            )
        }
        await gate.waitForCalls(1)
        current.withValue { $0 = false }
        await gate.resolve(0, with: .success(snapshot(kcal: 2000)))
        await task.value

        XCTAssertNil(fixture.store.load())
        XCTAssertEqual(fixture.reloads.value, 0)
    }

    func testSecondRefreshCancelsFirstAndLateFirstResultDoesNotWrite() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()

        let first = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)

        let second = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(2)

        let secondDay = snapshot(kcal: 2000, protein: 100, carbs: 200, fat: 60, logID: "second")
        await gate.resolve(1, with: .success(secondDay))
        await second.value
        XCTAssertEqual(fixture.store.load()?.eaten.kcal, 2000)
        XCTAssertEqual(fixture.reloads.value, 1)

        let firstDay = snapshot(kcal: 500, protein: 20, carbs: 50, fat: 10, logID: "first")
        await gate.resolve(0, with: .success(firstDay))
        await first.value

        XCTAssertEqual(fixture.store.load()?.eaten.kcal, 2000)
        XCTAssertEqual(fixture.store.load()?.eaten.proteinG, 100)
        XCTAssertEqual(fixture.reloads.value, 1)
    }

    /// Regression pin: an unauthorized failure from a superseded refresh must
    /// not clear the snapshot a newer refresh has since saved. The
    /// unauthorized catch is gated on the refresh still being current.
    func testLateUnauthorizedFromSupersededRefreshDoesNotClearNewerSnapshot() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()

        let first = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)

        let second = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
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
        XCTAssertEqual(fixture.store.load(), expected)
        XCTAssertEqual(fixture.reloads.value, 1)

        await gate.resolve(0, with: .failure(DiaryServiceError.unauthorized))
        await first.value

        XCTAssertEqual(fixture.store.load(), expected)
        XCTAssertEqual(fixture.reloads.value, 1)
    }

    func testClearCancelsInFlightAndLateResolveWritesNothing() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()
        seed(fixture, snapshot())

        let task = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)

        await fixture.refresher.clear()
        XCTAssertNil(fixture.store.load())
        XCTAssertEqual(fixture.reloads.value, 1)

        await gate.resolve(0, with: .success(snapshot(kcal: 2000)))
        await task.value

        XCTAssertNil(fixture.store.load())
        XCTAssertEqual(fixture.reloads.value, 1)
    }

    func testUnauthorizedClearsAndReloadsForServiceAndNSError401() async {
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
                isCurrent: { true },
            )

            XCTAssertNil(fixture.store.load(), "error \(error)")
            XCTAssertEqual(fixture.reloads.value, 1, "error \(error)")
        }
    }

    func testUnauthorizedOnEmptyStoreDoesNotReload() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }

        await fixture.refresher.refresh(
            today: DiaryDeleteTestFixture.today,
            fetch: { _ in throw DiaryServiceError.unauthorized },
            isCurrent: { true },
        )

        XCTAssertNil(fixture.store.load())
        XCTAssertEqual(fixture.reloads.value, 0)
    }

    func testTransientAndServerErrorsLeaveSnapshotUntouched() async {
        let errors: [DiaryServiceError] = [.server("boom"), .networkUnavailable, .unknown]
        for error in errors {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            let day = snapshot()
            seed(fixture, day)

            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw error },
                isCurrent: { true },
            )

            XCTAssertEqual(
                fixture.store.load(),
                WidgetDaySummary(snapshot: day, generatedAt: WidgetTestSupport.fixedGeneratedAt),
                "error \(error)",
            )
            XCTAssertEqual(fixture.reloads.value, 0, "error \(error)")
        }
    }

    func testCancellationErrorsLeaveSnapshotUntouched() async {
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
                isCurrent: { true },
            )

            XCTAssertEqual(
                fixture.store.load(),
                WidgetDaySummary(snapshot: day, generatedAt: WidgetTestSupport.fixedGeneratedAt),
                "error \(error)",
            )
            XCTAssertEqual(fixture.reloads.value, 0, "error \(error)")
        }
    }

    func testNilStoreRefreshAndClearNeverFetchOrReload() async {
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
            isCurrent: { true },
        )
        await refresher.clear()

        let dates = await gate.dates
        XCTAssertTrue(dates.isEmpty)
        XCTAssertEqual(reloads.value, 0)
        XCTAssertEqual(begins.value, 0)
        XCTAssertEqual(ends.value, 0)
    }

    func testClearEmptyAndSecondClearDoNotReload() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }

        await fixture.refresher.clear()
        XCTAssertEqual(fixture.reloads.value, 0)

        seed(fixture, snapshot())
        await fixture.refresher.clear()
        XCTAssertEqual(fixture.reloads.value, 1)
        XCTAssertNil(fixture.store.load())

        await fixture.refresher.clear()
        XCTAssertEqual(fixture.reloads.value, 1)
    }

    func testRefreshForHistoryFetchesHistoryAndSavesSnapshotDate() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()
        let history = DiaryDeleteTestFixture.history

        let task = Task {
            await fixture.refresher.refresh(
                today: history,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)
        let dates = await gate.dates
        XCTAssertEqual(dates, [history])

        await gate.resolve(0, with: .success(snapshot(date: history)))
        await task.value

        XCTAssertEqual(fixture.store.load()?.date, history.formatted)
        XCTAssertEqual(fixture.reloads.value, 1)
    }

    func testBackgroundTaskEndsOnSuccessFailureAndUnauthorized() async {
        do {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            let day = snapshot()
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in day },
                isCurrent: { true },
            )
            XCTAssertEqual(fixture.backgroundBegins.value, 1)
            XCTAssertEqual(fixture.backgroundEnds.value, 1)
        }
        do {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            seed(fixture, snapshot())
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw DiaryServiceError.server("boom") },
                isCurrent: { true },
            )
            XCTAssertEqual(fixture.backgroundBegins.value, 1)
            XCTAssertEqual(fixture.backgroundEnds.value, 1)
            XCTAssertNotNil(fixture.store.load())
        }
        do {
            let fixture = makeFixture()
            defer { WidgetTestSupport.removeSuite(fixture.suite) }
            seed(fixture, snapshot())
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { _ in throw DiaryServiceError.unauthorized },
                isCurrent: { true },
            )
            XCTAssertEqual(fixture.backgroundBegins.value, 1)
            XCTAssertEqual(fixture.backgroundEnds.value, 1)
            XCTAssertNil(fixture.store.load())
        }
    }

    func testBackgroundTaskNotEndedWhileGatedFetchPending() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let gate = WidgetFetchGate()

        let task = Task {
            await fixture.refresher.refresh(
                today: DiaryDeleteTestFixture.today,
                fetch: { date in try await gate.fetch(date) },
                isCurrent: { true },
            )
        }
        await gate.waitForCalls(1)
        XCTAssertEqual(fixture.backgroundBegins.value, 1)
        XCTAssertEqual(fixture.backgroundEnds.value, 0)

        await gate.resolve(0, with: .success(snapshot()))
        await task.value

        XCTAssertEqual(fixture.backgroundBegins.value, 1)
        XCTAssertEqual(fixture.backgroundEnds.value, 1)
    }

    func testLiveClientRecordsGenerationsGatesSaveAndClearClearsStore() async {
        let fixture = makeFixture()
        defer { WidgetTestSupport.removeSuite(fixture.suite) }
        let day = snapshot()
        let recordedGenerations = LockIsolated<[UInt64]>([])
        let client = WidgetSummaryClient.live(
            refresher: fixture.refresher,
            fetch: { _ in day },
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
        XCTAssertEqual(recordedGenerations.value, [42])
        XCTAssertEqual(fixture.store.load(), expected)
        XCTAssertEqual(fixture.reloads.value, 1)

        await client.refresh(DiaryDeleteTestFixture.today, 7)
        XCTAssertEqual(recordedGenerations.value, [42, 7])
        XCTAssertEqual(fixture.store.load(), expected)
        XCTAssertEqual(fixture.reloads.value, 1)

        await client.clear()
        XCTAssertNil(fixture.store.load())
        XCTAssertEqual(fixture.reloads.value, 2)
    }
}
