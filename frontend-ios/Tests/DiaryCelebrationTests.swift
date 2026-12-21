@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryCelebrationTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 21)
    private var history: LocalDiaryDate {
        today.addingDays(-1)
    }

    private let generation: UInt64 = 7
    private let clock = TestClock<Duration>()

    private func log(
        id: String,
        protein: Double,
        calories: Double = 100,
        carbs: Double = 0,
        fat: Double = 0,
    ) -> DiaryLog {
        DiaryLog(
            id: id,
            title: "Food \(id)",
            calories: calories,
            proteinG: protein,
            carbsG: carbs,
            fatG: fat,
        )
    }

    private func state(
        date: LocalDiaryDate? = nil,
        logs: [DiaryLog],
        proteinTarget: Double = 120,
        phase: DiaryEntries.Phase? = nil,
    ) -> DiaryDay.State {
        let date = date ?? today
        var entries = DiaryEntries.State(date: date, today: today, sessionGeneration: generation)
        entries.phase = phase ?? .loaded(
            day: DiaryDaySnapshot(
                date: date,
                logs: logs,
                goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: proteinTarget),
            ),
            activity: .settled,
        )
        return DiaryDay.State(
            diary: entries,
            latest: DiaryLatest.State(
                destinationDate: date,
                today: today,
                sessionGeneration: generation,
            ),
        )
    }

    private func makeStore(
        _ state: DiaryDay.State,
        diaryClient: DiaryEntries.Client? = nil,
    ) -> TestStoreOf<DiaryDay> {
        let clock = clock
        let store = TestStore(initialState: state) {
            DiaryDay()
        } withDependencies: {
            $0.continuousClock = clock
            $0.uuid = .incrementing
            if let diaryClient {
                $0.diaryClient = diaryClient
            }
        }
        store.exhaustivity = .off
        return store
    }

    private func save(
        _ store: TestStoreOf<DiaryDay>,
        id: String,
        protein: Double,
        calories: Double = 100,
        carbs: Double = 0,
        fat: Double = 0,
        on date: LocalDiaryDate? = nil,
    ) async {
        await store.send(.diary(.applySavedLog(
            generation: generation,
            log: log(id: id, protein: protein, calories: calories, carbs: carbs, fat: fat),
            replacingID: id,
            onDate: date ?? today,
        )))
    }

    // MARK: - Pure crossing rule

    func testReachedProteinGoalTable() {
        let cases: [(before: (Double, Double), after: (Double, Double), expected: Bool)] = [
            ((100, 120), (125, 120), true),
            ((119, 120), (120, 120), true),
            ((100, 120), (110, 120), false),
            ((125, 120), (130, 120), false),
            ((100, 0), (150, 0), false),
            ((100, 120), (125, 150), false),
            ((120, 120), (125, 120), false),
            ((100, 120), (.infinity, 120), false),
            ((.nan, 120), (125, 120), false),
            ((.infinity, 120), (125, 120), false),
        ]
        for entry in cases {
            XCTAssertEqual(
                DiaryDay.reachedProteinGoal(
                    before: DiaryDay.ProteinGoalReading(grams: entry.before.0, target: entry.before.1),
                    after: DiaryDay.ProteinGoalReading(grams: entry.after.0, target: entry.after.1),
                ),
                entry.expected,
                "before \(entry.before) after \(entry.after)",
            )
        }
    }

    func testCelebrationHapticOnlyFiresOnEntry() {
        XCTAssertTrue(DiaryDay.celebratesOnEntry(wasCelebrating: false, isCelebrating: true))
        XCTAssertFalse(DiaryDay.celebratesOnEntry(wasCelebrating: true, isCelebrating: false))
        XCTAssertFalse(DiaryDay.celebratesOnEntry(wasCelebrating: true, isCelebrating: true))
        XCTAssertFalse(DiaryDay.celebratesOnEntry(wasCelebrating: false, isCelebrating: false))
    }

    // MARK: - Reducer

    func testCrossingOnTodayCelebratesAndClearsAfterTwoSeconds() async {
        let store = makeStore(state(logs: [log(id: "a", protein: 100)]))
        await save(store, id: "b", protein: 25)
        XCTAssertTrue(store.state.isCelebratingProteinGoal)
        XCTAssertTrue(store.state.didCelebrateProteinGoal)

        await clock.advance(by: .milliseconds(1999))
        XCTAssertTrue(store.state.isCelebratingProteinGoal)
        await clock.advance(by: .milliseconds(1))
        await store.receive(.proteinCelebrationFinished) {
            $0.isCelebratingProteinGoal = false
        }
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        // No second clear is scheduled behind the first.
        await clock.advance(by: .seconds(2))
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testAlreadyAboveStillBelowAndNoGoalDoNotCelebrate() async {
        let above = makeStore(state(logs: [log(id: "a", protein: 125)]))
        await save(above, id: "b", protein: 5)
        XCTAssertFalse(above.state.isCelebratingProteinGoal)
        await above.finish()

        let below = makeStore(state(logs: [log(id: "a", protein: 100)]))
        await save(below, id: "b", protein: 10)
        XCTAssertFalse(below.state.isCelebratingProteinGoal)
        await below.finish()

        let noGoal = makeStore(state(logs: [log(id: "a", protein: 100)], proteinTarget: 0))
        await save(noGoal, id: "b", protein: 50)
        XCTAssertFalse(noGoal.state.isCelebratingProteinGoal)
        await noGoal.finish()
    }

    func testPastDayCrossingDoesNotCelebrate() async {
        let store = makeStore(state(date: history, logs: [log(id: "a", protein: 100)]))
        await save(store, id: "b", protein: 25, on: history)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testCrossingBelowTodayWhileViewingHistoryDoesNotCelebrate() async {
        let store = makeStore(state(date: history, logs: [log(id: "a", protein: 100)]))
        await save(store, id: "b", protein: 25, on: today)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testSecondCrossingInTheSameLifetimeDoesNotCelebrate() async {
        let store = makeStore(state(logs: [log(id: "a", protein: 100)]))
        await save(store, id: "b", protein: 25)
        XCTAssertTrue(store.state.isCelebratingProteinGoal)
        await clock.advance(by: .seconds(2))
        await store.receive(.proteinCelebrationFinished) {
            $0.isCelebratingProteinGoal = false
        }

        await store.send(.diary(.applyDeletedLog(
            generation: generation,
            id: "b",
            onDate: today,
        )))
        await save(store, id: "c", protein: 25)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        XCTAssertTrue(store.state.didCelebrateProteinGoal)
        await store.finish()
    }

    func testSecondCrossingWithinTwoSecondsDoesNotExtendTheCelebration() async {
        let store = makeStore(state(logs: [log(id: "a", protein: 100)]))
        await save(store, id: "b", protein: 25)
        XCTAssertTrue(store.state.isCelebratingProteinGoal)

        await clock.advance(by: .seconds(1))
        // Drop back below, then cross again inside the first celebration.
        await save(store, id: "b", protein: 0)
        await save(store, id: "c", protein: 25)
        XCTAssertTrue(store.state.isCelebratingProteinGoal)

        // Exactly one clear at t0 + 2 s: the second crossing must not restart it.
        await clock.advance(by: .seconds(1))
        await store.receive(.proteinCelebrationFinished) {
            $0.isCelebratingProteinGoal = false
        }
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testLoadAndRefreshToAboveGoalDoNotCelebrate() async {
        let client = DiaryEntries.Client(fetchDay: { date, _ in
            DiaryDaySnapshot(
                date: date,
                logs: [DiaryLog(id: "loaded", title: "Loaded", calories: 300, proteinG: 130)],
                goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 120),
            )
        })

        let loading = makeStore(
            state(logs: [], phase: .idle(requestDate: today)),
            diaryClient: client,
        )
        await loading.send(.diary(.loadIfNeeded))
        await loading.receive { action in
            if case .diary(.diaryReceived) = action {
                return true
            }
            return false
        }
        XCTAssertFalse(loading.state.isCelebratingProteinGoal)
        await loading.finish()

        let refreshing = makeStore(state(logs: [log(id: "a", protein: 100)]), diaryClient: client)
        await refreshing.send(.diary(.refresh))
        await refreshing.receive { action in
            if case .diary(.diaryReceived) = action {
                return true
            }
            return false
        }
        XCTAssertFalse(refreshing.state.isCelebratingProteinGoal)
        await refreshing.finish()
    }

    func testCaloriesCarbsOrFatCrossingAloneDoesNotCelebrate() async {
        let store = makeStore(state(logs: [log(id: "a", protein: 0)]))
        await save(store, id: "b", protein: 0, calories: 3000, carbs: 500, fat: 200)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testFallingProteinAcrossGoalDoesNotCelebrate() async {
        let store = makeStore(state(logs: [log(id: "a", protein: 125)]))
        await save(store, id: "a", protein: 100)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.send(.diary(.applyDeletedLog(
            generation: generation,
            id: "a",
            onDate: today,
        )))
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testPagingToAnAboveGoalDayDoesNotCelebrate() async {
        let client = DiaryEntries.Client(fetchDay: { date, _ in
            DiaryDaySnapshot(
                date: date,
                logs: [DiaryLog(id: "history", title: "History", calories: 300, proteinG: 300)],
                goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 120),
            )
        })
        let store = makeStore(state(logs: [log(id: "a", protein: 100)]), diaryClient: client)
        await store.send(.diary(.selectDate(history)))
        await store.receive { action in
            if case .diary(.diaryReceived) = action {
                return true
            }
            return false
        }
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }

    func testGoalEditAloneNeverCelebratesAndLaterLogUsesTheCurrentGoal() async {
        let store = makeStore(state(logs: [log(id: "a", protein: 30)]))
        await store.send(.diary(.applySavedGoal(
            generation: generation,
            targets: DiaryGoalTargets(proteinTargetG: 50),
            effectiveDate: today,
        )))
        XCTAssertFalse(store.state.isCelebratingProteinGoal)

        await save(store, id: "b", protein: 25)
        XCTAssertTrue(store.state.isCelebratingProteinGoal)
        await clock.advance(by: .seconds(2))
        await store.receive(.proteinCelebrationFinished) {
            $0.isCelebratingProteinGoal = false
        }
        await store.finish()
    }

    func testCelebrationDoesNotReturnAfterLeavingAndReturningToToday() async {
        let today = today
        let client = DiaryEntries.Client(fetchDay: { date, _ in
            DiaryDaySnapshot(
                date: date,
                logs: date == today
                    ? [DiaryLog(id: "a", title: "Food a", calories: 100, proteinG: 100)]
                    : [],
                goal: DiaryGoalTargets(proteinTargetG: 120),
            )
        })
        let store = makeStore(state(logs: [log(id: "a", protein: 100)]), diaryClient: client)
        await save(store, id: "b", protein: 25)
        await clock.advance(by: .seconds(2))
        await store.receive(.proteinCelebrationFinished) {
            $0.isCelebratingProteinGoal = false
        }

        await store.send(.diary(.selectDate(history)))
        await store.send(.diary(.selectDate(today)))
        XCTAssertTrue(store.state.didCelebrateProteinGoal)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)

        await save(store, id: "c", protein: 25)
        XCTAssertFalse(store.state.isCelebratingProteinGoal)
        await store.finish()
    }
}
