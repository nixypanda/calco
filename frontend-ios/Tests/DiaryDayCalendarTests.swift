@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class DiaryDayCalendarTests {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 19)
    private let history = LocalDiaryDate(year: 2026, month: 12, day: 18)
    private let generation: UInt64 = 7

    private func initialState(date: LocalDiaryDate) -> DiaryDay.State {
        DiaryDay.State(date: date, today: today, sessionGeneration: generation)
    }

    private func diaryClient(
        fetchDates: LockIsolated<[LocalDiaryDate]>,
    ) -> DiaryEntries.Client {
        DiaryEntries.Client(fetchDay: { date, _ in
            fetchDates.withValue { $0.append(date) }
            return DiaryDaySnapshot(date: date)
        })
    }

    private func calendarState(selection: LocalDiaryDate) -> DiaryCalendar.State {
        DiaryCalendar.State(
            today: today,
            selection: selection,
            sessionGeneration: generation,
        )
    }

    @Test func calendarTappedPresentsStateWithTodaySelectionAndGeneration() async {
        let store = TestStore(initialState: initialState(date: history)) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.calendarTapped) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.history,
                sessionGeneration: self.generation,
            )
        }
        #expect(store.state.calendar?.today == today)
        #expect(store.state.calendar?.selection == history)
        #expect(store.state.calendar?.sessionGeneration == generation)
        #expect(store.state.calendar?.newestMonth == DiaryMonth(year: 2026, month: 12))
        #expect(store.state.calendar?.selection != today)
        await store.finish()
    }

    @Test func calendarTappedIgnoredWhenSessionExpired() async {
        var state = initialState(date: today)
        state.diary.phase = .sessionExpired(requestDate: today)
        #expect(state.diary.isSessionExpired)
        let store = TestStore(initialState: state) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.calendarTapped)
        #expect(store.state.calendar == nil)
        await store.finish()
    }

    @Test func calendarSelectedOtherDateDismissesAndSendsSelectDate() async {
        let store = TestStore(initialState: initialState(date: today)) {
            DiaryDeleteMailbox(base: DiaryDay()) { action in
                if case .diary(.selectDate) = action {
                    return true
                }
                return false
            }
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.feature(.calendarTapped)) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.today,
                sessionGeneration: self.generation,
            )
        }
        await store.send(.feature(.calendar(.presented(.delegate(.selected(history)))))) {
            $0.calendar = nil
        }
        await store.receive { action in
            if case let .held(.diary(.selectDate(date))) = action {
                return date == self.history
            }
            return false
        }
        #expect(store.state.calendar == nil)
        await store.finish()
    }

    @Test func calendarSelectedSameDateDismissesWithoutSendingSelectDate() async {
        let store = TestStore(initialState: initialState(date: today)) {
            DiaryDeleteMailbox(base: DiaryDay()) { action in
                if case .diary(.selectDate) = action {
                    return true
                }
                return false
            }
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.feature(.calendarTapped)) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.today,
                sessionGeneration: self.generation,
            )
        }
        await store.send(.feature(.calendar(.presented(.delegate(.selected(today)))))) {
            $0.calendar = nil
        }
        #expect(store.state.calendar == nil)
        await store.finish()
    }

    @Test func calendarCancelledDismissesWithoutSelecting() async {
        let fetchDates = LockIsolated<[LocalDiaryDate]>([])
        let store = TestStore(initialState: initialState(date: history)) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryClient = self.diaryClient(fetchDates: fetchDates)
        }

        await store.send(.calendarTapped) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.history,
                sessionGeneration: self.generation,
            )
        }
        await store.send(.calendar(.presented(.delegate(.cancelled)))) {
            $0.calendar = nil
        }
        #expect(store.state.calendar == nil)
        #expect(store.state.selectedDate == history)
        #expect(fetchDates.value.isEmpty)
        await store.finish()
    }

    @Test func calendarSessionExpiredDismissesAndRunsExistingExpiryPath() async {
        let fetchDates = LockIsolated<[LocalDiaryDate]>([])
        let store = TestStore(initialState: initialState(date: today)) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryClient = self.diaryClient(fetchDates: fetchDates)
        }

        await store.send(.calendarTapped) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.today,
                sessionGeneration: self.generation,
            )
        }
        #expect(store.state.calendar != nil)
        await store.send(.calendar(.presented(.delegate(.sessionExpired(generation: 7))))) {
            $0.calendar = nil
            $0.sessionExpiryForwarded = 7
        }
        await store.receive(.diary(.expireSession)) {
            $0.diary.cache = $0.diary.cache.reset()
            $0.diary.phase = .sessionExpired(requestDate: self.today)
            $0.diary.knownPrefs = nil
            $0.diary.savedLogOverrides = [:]
            $0.diary.deletedIDs = [:]
            $0.diary.pendingGoalOverride = nil
            $0.diary.pendingPrefsOverride = nil
            $0.diary.prefetchBackoff = false
        }
        await store.receive(.latest(.expireSession)) {
            $0.latest.cache = $0.latest.cache.reset()
            $0.latest.phase = .sessionExpired(destinationDate: self.today)
        }
        await store.receive(.deletions(.expire)) {
            $0.deletions.isStopped = true
            $0.deletions.records = []
        }
        await store.receive(.rowActions(.expire)) {
            $0.rowActions.isStopped = true
            $0.rowActions.inFlight = [:]
        }
        await store.receive(.delegate(.sessionExpired(selectedDate: today, generation: generation)))
        await store.finish()

        #expect(store.state.sessionExpiryForwarded == 7)
        #expect(store.state.calendar == nil)
        #expect(store.state.diary.isSessionExpired)
        #expect(store.state.latest.phase.isSessionExpired)
        #expect(store.state.deletions.isStopped)
        #expect(store.state.rowActions.isStopped)
        #expect(fetchDates.value.isEmpty)
    }

    @Test func todayChangedOnDiaryForwardsToPresentedCalendar() async {
        let newToday = LocalDiaryDate(year: 2026, month: 12, day: 20)
        let store = TestStore(initialState: initialState(date: today)) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
        }

        await store.send(.calendarTapped) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.today,
                sessionGeneration: self.generation,
            )
        }
        await store.send(.diary(.todayChanged(newToday))) {
            $0.diary.today = newToday
        }
        await store.receive(.latest(.contextChanged(date: today, today: newToday))) {
            $0.latest.today = newToday
        }
        await store.receive(.calendar(.presented(.todayChanged(newToday)))) {
            $0.calendar?.today = newToday
        }
        #expect(store.state.diary.today == newToday)
        #expect(store.state.calendar?.today == newToday)
        await store.finish()
    }

    @Test func calendarSessionExpiredWithStaleGenerationDismissesWithoutExpiringCurrentSession() async {
        let fetchDates = LockIsolated<[LocalDiaryDate]>([])
        let store = TestStore(initialState: initialState(date: today)) {
            DiaryDay()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryClient = self.diaryClient(fetchDates: fetchDates)
        }

        await store.send(.calendarTapped) {
            $0.calendar = DiaryCalendar.State(
                today: self.today,
                selection: self.today,
                sessionGeneration: self.generation,
            )
        }
        await store.send(.calendar(.presented(.delegate(.sessionExpired(generation: 6))))) {
            $0.calendar = nil
        }
        await store.finish()

        #expect(store.state.calendar == nil)
        #expect(store.state.sessionExpiryForwarded == nil)
        #expect(!store.state.diary.isSessionExpired)
        #expect(!store.state.latest.phase.isSessionExpired)
        #expect(!store.state.deletions.isStopped)
        #expect(!store.state.rowActions.isStopped)
        #expect(fetchDates.value.isEmpty)
    }
}
