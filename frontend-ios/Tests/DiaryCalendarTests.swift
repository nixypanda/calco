@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

private struct DiaryCalendarRequestCall: Equatable, Sendable {
    let from: LocalDiaryDate
    let toDate: LocalDiaryDate
    let generation: UInt64
}

@MainActor
@Suite(.isolatedDependencies)
final class DiaryCalendarTests {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 19)
    private let generation: UInt64 = 7

    private func summary(_ date: LocalDiaryDate, _ energy: Decimal) -> DiaryDaySummary {
        DiaryDaySummary(
            date: date,
            energyKcal: energy,
            proteinG: 0,
            carbsG: 0,
            fatG: 0,
        )
    }

    private func makeState(
        todayDate: LocalDiaryDate? = nil,
        selection: LocalDiaryDate? = nil,
    ) -> DiaryCalendar.State {
        let resolvedToday = todayDate ?? today
        return DiaryCalendar.State(
            today: resolvedToday,
            selection: selection ?? resolvedToday,
            sessionGeneration: generation,
        )
    }

    private func makeStore(
        state: DiaryCalendar.State,
        calls: LockIsolated<[DiaryCalendarRequestCall]>,
        respond: @escaping @Sendable (
            _ callNumber: Int,
            _ from: LocalDiaryDate,
            _ toDate: LocalDiaryDate,
            _ generation: UInt64,
        ) async throws -> [DiaryDaySummary],
    ) -> TestStoreOf<DiaryCalendar> {
        TestStore(initialState: state) {
            DiaryCalendar()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.diaryCalendarClient = DiaryCalendar.Client(summaries: { from, toDate, generation in
                let callNumber = calls.withValue { calls -> Int in
                    calls.append(DiaryCalendarRequestCall(
                        from: from,
                        toDate: toDate,
                        generation: generation,
                    ))
                    return calls.count
                }
                return try await respond(callNumber, from, toDate, generation)
            })
        }
    }

    private func dayDifference(from startDate: LocalDiaryDate, to endDate: LocalDiaryDate) -> Int {
        guard startDate != endDate else { return 0 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let start = DiaryDateConversion.date(from: startDate, calendar: calendar),
              let end = DiaryDateConversion.date(from: endDate, calendar: calendar)
        else {
            return Int.max
        }
        return calendar.dateComponents([.day], from: start, to: end).day ?? Int.max
    }

    @Test func initialStateDefaultsOldestToNewestMinusFiveAndLoadingPhase() {
        let state = makeState()
        #expect(state.newestMonth == DiaryMonth(year: 2026, month: 12))
        #expect(state.oldestMonth == DiaryMonth(year: 2026, month: 7))
        #expect(state.phase == .loading)
        #expect(state.summaries.isEmpty)
        #expect(state.earlierError == nil)
        #expect(state.requestID == nil)
        #expect(!state.didSelect)
    }

    @Test func initialStateExtendsOldestMonthForOlderSelectionOnlyWithinElevenMonths() {
        let cases: [(selection: LocalDiaryDate, oldest: DiaryMonth)] = [
            (LocalDiaryDate(year: 2026, month: 6, day: 15), DiaryMonth(year: 2026, month: 6)),
            (LocalDiaryDate(year: 2026, month: 1, day: 5), DiaryMonth(year: 2026, month: 1)),
            (LocalDiaryDate(year: 2025, month: 12, day: 31), DiaryMonth(year: 2026, month: 7)),
            (LocalDiaryDate(year: 2026, month: 9, day: 10), DiaryMonth(year: 2026, month: 7)),
            (LocalDiaryDate(year: 2026, month: 12, day: 19), DiaryMonth(year: 2026, month: 7)),
        ]
        for entry in cases {
            let state = makeState(selection: entry.selection)
            #expect(
                state.oldestMonth ==
                    entry.oldest,
                "selection \(entry.selection.formatted)",
            )
        }
    }

    @Test func onAppearRequestsOldestFirstDayThroughTodayThenSuccessMergesAndBecomesReady() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let decemberSummary = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 1850)
        let novemberSummary = summary(LocalDiaryDate(year: 2026, month: 11, day: 30), 500)
        let store = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
            [decemberSummary, novemberSummary]
        }

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        #expect(calls.value.count == 1)
        #expect(calls.value.first == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2026, month: 7, day: 1),
            toDate: LocalDiaryDate(year: 2026, month: 12, day: 19),
            generation: 7,
        ))
        #expect(store.state.requestID == UUID(0))
        #expect(store.state.phase == .loading)

        await store.receive(.summariesLoaded(UUID(0), .success([decemberSummary, novemberSummary]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = decemberSummary
            $0.summaries[LocalDiaryDate(year: 2026, month: 11, day: 30)] = novemberSummary
            $0.phase = .ready
        }
        #expect(store.state.phase == .ready)
        #expect(store.state.earlierError == nil)
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] ==
                decemberSummary,
        )
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 11, day: 30)] ==
                novemberSummary,
        )

        let replacement = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 900)
        let october = summary(LocalDiaryDate(year: 2026, month: 10, day: 1), 300)
        await store.send(.summariesLoaded(UUID(0), .success([replacement, october]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = replacement
            $0.summaries[LocalDiaryDate(year: 2026, month: 10, day: 1)] = october
        }
        #expect(store.state.summaries.count == 3)
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)]?.energyKcal ==
                900,
        )
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 11, day: 30)] ==
                novemberSummary,
        )

        await store.send(.onAppear)
        #expect(calls.value.count == 1)
        #expect(store.state.phase == .ready)

        let inFlightCalls = LockIsolated<[DiaryCalendarRequestCall]>([])
        var inFlightState = makeState()
        inFlightState.requestID = UUID(0)
        let inFlightStore = makeStore(state: inFlightState, calls: inFlightCalls) { _, _, _, _ in
            []
        }
        await inFlightStore.send(.onAppear)
        #expect(inFlightCalls.value.isEmpty)
        await inFlightStore.finish()
        await store.finish()
    }

    @Test func staleSummariesLoadedIsIgnored() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        var state = makeState()
        state.requestID = UUID(0)
        let loaded = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 1850)
        let store = makeStore(state: state, calls: calls) { _, _, _, _ in
            [loaded]
        }
        let before = store.state

        await store.send(.summariesLoaded(UUID(1), .success([loaded])))
        await store.send(.summariesLoaded(UUID(1), .failure(.server("offline"))))

        #expect(store.state == before)
        #expect(store.state.phase == .loading)
        #expect(store.state.summaries.isEmpty)
        #expect(store.state.earlierError == nil)
        #expect(store.state.requestID == UUID(0))
        #expect(calls.value.isEmpty)
        await store.finish()
    }

    @Test func initialFailureSetsFailedAndRetryRefetchesFullRange() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let loaded = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 1850)
        let store = makeStore(state: makeState(), calls: calls) { callNumber, _, _, _ in
            if callNumber == 1 {
                throw DiaryServiceError.server("offline")
            }
            return [loaded]
        }

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .failure(.server("offline")))) {
            $0.phase = .failed("offline", pose: .serverError)
        }
        #expect(store.state.phase == .failed("offline", pose: .serverError))
        #expect(store.state.summaries.isEmpty)
        #expect(calls.value.count == 1)
        #expect(calls.value.first == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2026, month: 7, day: 1),
            toDate: LocalDiaryDate(year: 2026, month: 12, day: 19),
            generation: 7,
        ))

        await store.send(.retryTapped) {
            $0.requestID = UUID(1)
            $0.phase = .loading
        }
        #expect(calls.value.count == 2)
        #expect(calls.value.last == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2026, month: 7, day: 1),
            toDate: LocalDiaryDate(year: 2026, month: 12, day: 19),
            generation: 7,
        ))

        await store.receive(.summariesLoaded(UUID(1), .success([loaded]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = loaded
            $0.phase = .ready
        }
        #expect(store.state.phase == .ready)
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] ==
                loaded,
        )

        await store.send(.retryTapped)
        #expect(calls.value.count == 2)
        await store.finish()
    }

    @Test func unauthorizedInitialFailureEmitsSessionExpiredDelegateWithGeneration() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let store = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
            throw DiaryServiceError.unauthorized
        }

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .failure(.unauthorized)))
        await store.receive(.delegate(.sessionExpired(generation: 7)))
        #expect(store.state.phase != .ready)
        #expect(store.state.phase == .loading)
        await store.finish()
    }

    @Test func unauthorizedEarlierLoadEmitsSessionExpiredDelegateWithGeneration() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let loaded = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 1850)
        let store = makeStore(state: makeState(), calls: calls) { callNumber, _, _, _ in
            if callNumber == 1 {
                return [loaded]
            }
            throw DiaryServiceError.unauthorized
        }

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .success([loaded]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = loaded
            $0.phase = .ready
        }

        await store.send(.loadEarlierTapped) {
            $0.requestID = UUID(1)
            $0.pendingOldestMonth = DiaryMonth(year: 2026, month: 1)
            $0.earlierError = nil
            $0.phase = .loadingEarlier
        }
        await store.receive(.summariesLoaded(UUID(1), .failure(.unauthorized)))
        await store.receive(.delegate(.sessionExpired(generation: 7)))
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] ==
                loaded,
        )
        #expect(store.state.phase == .loadingEarlier)
        await store.finish()
    }

    @Test func cancelledSummariesLoadedSettlesRecoverably() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let loaded = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 1850)
        let store = makeStore(state: makeState(), calls: calls) { callNumber, _, _, _ in
            if callNumber == 1 {
                throw DiaryServiceError.cancelled
            }
            return [loaded]
        }
        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .failure(.cancelled))) {
            $0.requestID = nil
            $0.phase = .failed(diaryErrorMessage(DiaryServiceError.cancelled))
        }
        #expect(store.state.requestID == nil)
        #expect(store.state.phase == .failed(diaryErrorMessage(DiaryServiceError.cancelled)))
        #expect(store.state.summaries.isEmpty)

        await store.send(.retryTapped) {
            $0.requestID = UUID(1)
            $0.phase = .loading
        }
        await store.receive(.summariesLoaded(UUID(1), .success([loaded]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = loaded
            $0.phase = .ready
        }
        #expect(store.state.phase == .ready)
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] ==
                loaded,
        )
        await store.finish()

        let earlierCalls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let april = summary(LocalDiaryDate(year: 2025, month: 4, day: 5), 300)
        let earlierStore = makeStore(state: makeState(), calls: earlierCalls) { callNumber, _, _, _ in
            switch callNumber {
            case 1:
                return [loaded]
            case 2:
                throw DiaryServiceError.cancelled
            default:
                return [april]
            }
        }
        await earlierStore.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await earlierStore.receive(.summariesLoaded(UUID(0), .success([loaded]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = loaded
            $0.phase = .ready
        }
        await earlierStore.send(.loadEarlierTapped) {
            $0.requestID = UUID(1)
            $0.pendingOldestMonth = DiaryMonth(year: 2026, month: 1)
            $0.earlierError = nil
            $0.phase = .loadingEarlier
        }
        await earlierStore.receive(.summariesLoaded(UUID(1), .failure(.cancelled))) {
            $0.phase = .ready
            $0.pendingOldestMonth = nil
            $0.requestID = nil
        }
        #expect(earlierStore.state.phase == .ready)
        #expect(earlierStore.state.pendingOldestMonth == nil)
        #expect(earlierStore.state.requestID == nil)
        #expect(earlierStore.state.oldestMonth == DiaryMonth(year: 2026, month: 7))
        #expect(
            earlierStore.state.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] ==
                loaded,
        )

        await earlierStore.send(.loadEarlierTapped) {
            $0.requestID = UUID(2)
            $0.pendingOldestMonth = DiaryMonth(year: 2026, month: 1)
            $0.earlierError = nil
            $0.phase = .loadingEarlier
        }
        await earlierStore.receive(.summariesLoaded(UUID(2), .success([april]))) {
            $0.summaries[LocalDiaryDate(year: 2025, month: 4, day: 5)] = april
            $0.phase = .ready
            $0.oldestMonth = DiaryMonth(year: 2026, month: 1)
            $0.pendingOldestMonth = nil
        }
        #expect(earlierStore.state.phase == .ready)
        #expect(earlierStore.state.oldestMonth == DiaryMonth(year: 2026, month: 1))
        await earlierStore.finish()
    }

    @Test func todayChangedInSameMonthUpdatesTodayWithoutRefetch() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let loaded = summary(LocalDiaryDate(year: 2026, month: 12, day: 5), 1850)
        let store = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
            [loaded]
        }
        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .success([loaded]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 12, day: 5)] = loaded
            $0.phase = .ready
        }

        let newToday = LocalDiaryDate(year: 2026, month: 12, day: 20)
        await store.send(.todayChanged(newToday)) {
            $0.today = newToday
        }
        #expect(store.state.today == newToday)
        #expect(store.state.phase == .ready)
        #expect(store.state.requestID == UUID(0))
        #expect(calls.value.count == 1)
        await store.send(.todayChanged(newToday))
        #expect(calls.value.count == 1)
        await store.finish()
    }

    @Test func todayChangedAcrossMonthBoundaryStartsFreshFullRangeRequest() async {
        let startToday = LocalDiaryDate(year: 2026, month: 12, day: 31)
        let newToday = LocalDiaryDate(year: 2027, month: 1, day: 1)
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let december = summary(startToday, 100)
        let january = summary(newToday, 200)
        let store = makeStore(state: makeState(todayDate: startToday), calls: calls) { callNumber, _, _, _ in
            if callNumber == 1 {
                return [december]
            }
            return [january]
        }
        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .success([december]))) {
            $0.summaries[startToday] = december
            $0.phase = .ready
        }

        await store.send(.todayChanged(newToday)) {
            $0.today = newToday
            $0.newestMonth = DiaryMonth(year: 2027, month: 1)
            $0.requestID = UUID(1)
            $0.phase = .loading
            $0.earlierError = nil
        }
        #expect(store.state.newestMonth == DiaryMonth(year: 2027, month: 1))
        #expect(store.state.oldestMonth == DiaryMonth(year: 2026, month: 7))
        #expect(calls.value.count == 2)
        #expect(calls.value.last == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2026, month: 7, day: 1),
            toDate: newToday,
            generation: 7,
        ))
        await store.receive(.summariesLoaded(UUID(1), .success([january]))) {
            $0.summaries[newToday] = january
            $0.phase = .ready
        }
        #expect(store.state.phase == .ready)
        #expect(store.state.summaries.count == 2)
        await store.finish()
    }

    @Test func todayChangedRolloverResetsOldestWhenRangeWouldExceedTwelveMonths() async {
        let startToday = LocalDiaryDate(year: 2026, month: 12, day: 1)
        let selection = LocalDiaryDate(year: 2026, month: 1, day: 15)
        let newToday = LocalDiaryDate(year: 2027, month: 1, day: 1)
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let loaded = summary(selection, 100)
        let store = makeStore(
            state: makeState(todayDate: startToday, selection: selection),
            calls: calls,
        ) { _, _, _, _ in
            [loaded]
        }
        #expect(store.state.oldestMonth == DiaryMonth(year: 2026, month: 1))

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .success([loaded]))) {
            $0.summaries[selection] = loaded
            $0.phase = .ready
        }

        await store.send(.todayChanged(newToday)) {
            $0.today = newToday
            $0.newestMonth = DiaryMonth(year: 2027, month: 1)
            $0.oldestMonth = DiaryMonth(year: 2026, month: 8)
            $0.requestID = UUID(1)
            $0.phase = .loading
            $0.earlierError = nil
        }
        #expect(store.state.oldestMonth == DiaryMonth(year: 2026, month: 8))
        #expect(calls.value.count == 2)
        #expect(calls.value.last == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2026, month: 8, day: 1),
            toDate: newToday,
            generation: 7,
        ))
        await store.receive(.summariesLoaded(UUID(1), .success([loaded]))) {
            $0.phase = .ready
        }
        await store.finish()
    }

    @Test func daySelectedAndCancelTappedCancelInFlightSummaryRequest() async {
        for useDaySelected in [true, false] {
            let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
            let gate = DiaryCalendarSummaryGate()
            let store = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
                try await gate.fetch()
            }
            await store.send(.onAppear) {
                $0.requestID = UUID(0)
            }
            await gate.waitForStart()

            if useDaySelected {
                let date = LocalDiaryDate(year: 2026, month: 12, day: 18)
                await store.send(.daySelected(date)) {
                    $0.didSelect = true
                }
                await store.receive(.delegate(.selected(date)))
            } else {
                await store.send(.cancelTapped)
                await store.receive(.delegate(.cancelled))
            }
            await gate.waitForCancellation()
            await store.finish()

            #expect(calls.value.count == 1)
            #expect(store.state.requestID == UUID(0))
            #expect(store.state.phase == .loading)
            #expect(store.state.summaries.isEmpty)
        }
    }

    @Test func loadEarlierIgnoredUnlessReady() async {
        let cases: [DiaryCalendar.Phase] = [
            .loading,
            .failed("offline"),
            .loadingEarlier,
        ]
        for phase in cases {
            let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
            var state = makeState()
            state.phase = phase
            let store = makeStore(state: state, calls: calls) { _, _, _, _ in
                []
            }
            let before = store.state
            await store.send(.loadEarlierTapped)
            #expect(store.state == before, "phase \(phase)")
            #expect(calls.value.isEmpty, "phase \(phase)")
            await store.finish()
        }
    }

    @Test func loadEarlierRequestsSixMonthsAcrossYearBoundaryAndCommitsOldestMonthOnlyOnSuccess() async {
        let fixtureToday = LocalDiaryDate(year: 2026, month: 2, day: 15)
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let january = summary(LocalDiaryDate(year: 2026, month: 1, day: 10), 500)
        let april = summary(LocalDiaryDate(year: 2025, month: 4, day: 5), 300)
        let updatedJanuary = summary(LocalDiaryDate(year: 2026, month: 1, day: 10), 700)
        let store = makeStore(
            state: makeState(todayDate: fixtureToday),
            calls: calls,
        ) { callNumber, _, _, _ in
            if callNumber == 1 {
                return [january]
            }
            return [april, updatedJanuary]
        }
        #expect(store.state.newestMonth == DiaryMonth(year: 2026, month: 2))
        #expect(store.state.oldestMonth == DiaryMonth(year: 2025, month: 9))

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .success([january]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 1, day: 10)] = january
            $0.phase = .ready
        }
        #expect(store.state.phase == .ready)
        #expect(calls.value.count == 1)
        #expect(calls.value.first == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2025, month: 9, day: 1),
            toDate: fixtureToday,
            generation: 7,
        ))

        await store.send(.loadEarlierTapped) {
            $0.requestID = UUID(1)
            $0.pendingOldestMonth = DiaryMonth(year: 2025, month: 3)
            $0.earlierError = nil
            $0.phase = .loadingEarlier
        }
        #expect(store.state.phase == .loadingEarlier)
        #expect(store.state.oldestMonth == DiaryMonth(year: 2025, month: 9))
        #expect(store.state.earlierError == nil)
        #expect(calls.value.count == 2)
        #expect(calls.value.last == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2025, month: 3, day: 1),
            toDate: LocalDiaryDate(year: 2025, month: 8, day: 31),
            generation: 7,
        ))

        await store.receive(.summariesLoaded(UUID(1), .success([april, updatedJanuary]))) {
            $0.summaries[LocalDiaryDate(year: 2025, month: 4, day: 5)] = april
            $0.summaries[LocalDiaryDate(year: 2026, month: 1, day: 10)] = updatedJanuary
            $0.phase = .ready
            $0.oldestMonth = DiaryMonth(year: 2025, month: 3)
            $0.pendingOldestMonth = nil
        }
        #expect(store.state.phase == .ready)
        #expect(store.state.oldestMonth == DiaryMonth(year: 2025, month: 3))
        #expect(store.state.earlierError == nil)
        #expect(store.state.summaries.count == 2)
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2025, month: 4, day: 5)] ==
                april,
        )
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 1, day: 10)]?.energyKcal ==
                700,
        )
        await store.finish()
    }

    @Test func loadEarlierFailureKeepsOldestMonthAndSetsEarlierError() async {
        let fixtureToday = LocalDiaryDate(year: 2026, month: 2, day: 15)
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let january = summary(LocalDiaryDate(year: 2026, month: 1, day: 10), 500)
        let april = summary(LocalDiaryDate(year: 2025, month: 4, day: 5), 300)
        let store = makeStore(
            state: makeState(todayDate: fixtureToday),
            calls: calls,
        ) { callNumber, _, _, _ in
            switch callNumber {
            case 1:
                return [january]
            case 2:
                throw DiaryServiceError.server("offline")
            default:
                return [april]
            }
        }

        await store.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await store.receive(.summariesLoaded(UUID(0), .success([january]))) {
            $0.summaries[LocalDiaryDate(year: 2026, month: 1, day: 10)] = january
            $0.phase = .ready
        }

        await store.send(.loadEarlierTapped) {
            $0.requestID = UUID(1)
            $0.pendingOldestMonth = DiaryMonth(year: 2025, month: 3)
            $0.earlierError = nil
            $0.phase = .loadingEarlier
        }
        await store.receive(.summariesLoaded(UUID(1), .failure(.server("offline")))) {
            $0.phase = .ready
            $0.earlierError = "offline"
            $0.pendingOldestMonth = nil
        }
        #expect(store.state.phase == .ready)
        #expect(store.state.oldestMonth == DiaryMonth(year: 2025, month: 9))
        #expect(store.state.earlierError == "offline")
        #expect(
            store.state.summaries[LocalDiaryDate(year: 2026, month: 1, day: 10)] ==
                january,
        )

        await store.send(.loadEarlierTapped) {
            $0.requestID = UUID(2)
            $0.pendingOldestMonth = DiaryMonth(year: 2025, month: 3)
            $0.earlierError = nil
            $0.phase = .loadingEarlier
        }
        #expect(calls.value.count == 3)
        #expect(calls.value.last == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2025, month: 3, day: 1),
            toDate: LocalDiaryDate(year: 2025, month: 8, day: 31),
            generation: 7,
        ))
        await store.receive(.summariesLoaded(UUID(2), .success([april]))) {
            $0.summaries[LocalDiaryDate(year: 2025, month: 4, day: 5)] = april
            $0.phase = .ready
            $0.oldestMonth = DiaryMonth(year: 2025, month: 3)
            $0.pendingOldestMonth = nil
        }
        #expect(store.state.earlierError == nil)
        #expect(store.state.oldestMonth == DiaryMonth(year: 2025, month: 3))
        await store.finish()
    }

    @Test func daySelectedEmitsSelectedOnceAndIgnoresFutureDates() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let futureStore = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
            []
        }
        await futureStore.send(.daySelected(LocalDiaryDate(year: 2026, month: 12, day: 20)))
        #expect(!futureStore.state.didSelect)
        #expect(calls.value.isEmpty)
        await futureStore.finish()

        let pastStore = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
            []
        }
        let past = LocalDiaryDate(year: 2026, month: 12, day: 18)
        await pastStore.send(.daySelected(past)) {
            $0.didSelect = true
        }
        #expect(pastStore.state.didSelect)
        await pastStore.receive(.delegate(.selected(past)))
        await pastStore.send(.daySelected(LocalDiaryDate(year: 2026, month: 12, day: 17)))
        #expect(pastStore.state.didSelect)
        #expect(calls.value.isEmpty)
        await pastStore.finish()
    }

    @Test func cancelTappedEmitsCancelledDelegate() async {
        let calls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let store = makeStore(state: makeState(), calls: calls) { _, _, _, _ in
            []
        }
        await store.send(.cancelTapped)
        #expect(!store.state.didSelect)
        await store.receive(.delegate(.cancelled))
        #expect(calls.value.isEmpty)
        await store.finish()
    }

    @Test func everyRequestedRangeStaysWithinBackendLimitOf366Days() async {
        // Scenario A: an older selection extends the initial range to 11 months.
        let longToday = LocalDiaryDate(year: 2028, month: 12, day: 31)
        let longSelection = LocalDiaryDate(year: 2028, month: 1, day: 1)
        let longCalls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let longStore = makeStore(
            state: makeState(todayDate: longToday, selection: longSelection),
            calls: longCalls,
        ) { _, _, _, _ in
            []
        }
        #expect(longStore.state.oldestMonth == DiaryMonth(year: 2028, month: 1))

        await longStore.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await longStore.receive(.summariesLoaded(UUID(0), .success([]))) {
            $0.phase = .ready
        }
        await longStore.send(.loadEarlierTapped) {
            $0.requestID = UUID(1)
            $0.pendingOldestMonth = DiaryMonth(year: 2027, month: 7)
            $0.phase = .loadingEarlier
        }
        await longStore.receive(.summariesLoaded(UUID(1), .success([]))) {
            $0.phase = .ready
            $0.oldestMonth = DiaryMonth(year: 2027, month: 7)
            $0.pendingOldestMonth = nil
        }
        #expect(longCalls.value.count == 2)
        #expect(longCalls.value[0] == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2028, month: 1, day: 1),
            toDate: LocalDiaryDate(year: 2028, month: 12, day: 31),
            generation: 7,
        ))
        #expect(longCalls.value[1] == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2027, month: 7, day: 1),
            toDate: LocalDiaryDate(year: 2027, month: 12, day: 31),
            generation: 7,
        ))
        for call in longCalls.value {
            #expect(call.from <= call.toDate)
            #expect(dayDifference(from: call.from, to: call.toDate) <= 366)
        }
        await longStore.finish()

        // Scenario B: a selection older than 11 months keeps the default 6-month load.
        let yearToday = LocalDiaryDate(year: 2026, month: 12, day: 31)
        let olderSelection = LocalDiaryDate(year: 2025, month: 12, day: 31)
        let yearCalls = LockIsolated<[DiaryCalendarRequestCall]>([])
        let yearStore = makeStore(
            state: makeState(todayDate: yearToday, selection: olderSelection),
            calls: yearCalls,
        ) { _, _, _, _ in
            []
        }
        #expect(yearStore.state.oldestMonth == DiaryMonth(year: 2026, month: 7))

        await yearStore.send(.onAppear) {
            $0.requestID = UUID(0)
        }
        await yearStore.receive(.summariesLoaded(UUID(0), .success([]))) {
            $0.phase = .ready
        }
        await yearStore.send(.loadEarlierTapped) {
            $0.requestID = UUID(1)
            $0.pendingOldestMonth = DiaryMonth(year: 2026, month: 1)
            $0.phase = .loadingEarlier
        }
        await yearStore.receive(.summariesLoaded(UUID(1), .success([]))) {
            $0.phase = .ready
            $0.oldestMonth = DiaryMonth(year: 2026, month: 1)
            $0.pendingOldestMonth = nil
        }
        #expect(yearCalls.value.count == 2)
        #expect(yearCalls.value[0] == DiaryCalendarRequestCall(
            from: LocalDiaryDate(year: 2026, month: 7, day: 1),
            toDate: LocalDiaryDate(year: 2026, month: 12, day: 31),
            generation: 7,
        ))
        for call in yearCalls.value {
            #expect(call.from <= call.toDate)
            #expect(dayDifference(from: call.from, to: call.toDate) <= 366)
        }
        await yearStore.finish()
    }
}

private actor DiaryCalendarSummaryGate {
    private var continuation: CheckedContinuation<[DiaryDaySummary], Error>?
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelled = false
    private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

    func fetch() async throws -> [DiaryDaySummary] {
        markStarted()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: {
            Task { await self.markCancelled() }
        }
    }

    func waitForStart() async {
        if started {
            return
        }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func waitForCancellation() async {
        if cancelled {
            return
        }
        await withCheckedContinuation { cancelWaiters.append($0) }
    }

    private func markStarted() {
        started = true
        for waiter in startedWaiters {
            waiter.resume()
        }
        startedWaiters.removeAll()
    }

    private func markCancelled() {
        cancelled = true
        for waiter in cancelWaiters {
            waiter.resume()
        }
        cancelWaiters.removeAll()
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}
