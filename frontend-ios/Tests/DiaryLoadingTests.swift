@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryLoadingTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let generation: UInt64 = 42

    func testKnownPrefsDrivePlaceholderAndClearOnExpiry() async {
        var cache = DiaryEntries.Cache()
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected an initial request token")
        }
        cache = inFlight
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .initialLoading(requestDate: date, token: token),
                sessionGeneration: generation,
                cache: cache,
            ),
        ) {
            DiaryEntries()
        }

        XCTAssertEqual(
            store.state.placeholderPrefs.enabledSlots,
            Set(MealSlot.allCases),
            "The first placeholder must use all five slots.",
        )
        XCTAssertEqual(store.state.placeholderSlots, MealSlot.allCases)

        let lunchOnly = DiaryPrefs(enabledSlots: [.lunch])
        let day = DiaryDaySnapshot(
            date: date,
            logs: [],
            goal: DiaryGoalTargets(
                calorieTarget: 2000, proteinTargetG: 150,
                carbsTargetG: 250, fatTargetG: 70,
            ),
            prefs: lunchOnly,
        )
        await store.send(.diaryReceived(
            generation: generation, requestDate: date, token: token, day: day,
        )) {
            $0.phase = .loaded(day: day, activity: .settled)
            $0.cache = inFlight.settling(self.date, token: token, result: .success(day))!
            $0.completedFetchCount = 1
            $0.knownPrefs = lunchOnly
        }
        XCTAssertEqual(store.state.placeholderPrefs.enabledSlots, [.lunch])
        XCTAssertEqual(store.state.placeholderSlots, [.lunch])

        let dinnerOnly = DiaryPrefs(enabledSlots: [.dinner])
        await store.send(.applySavedPreferences(
            generation: generation, prefs: dinnerOnly,
        )) {
            $0.knownPrefs = dinnerOnly
            $0.phase = .loaded(
                day: DiaryDaySnapshot(date: self.date, logs: [], goal: day.goal, prefs: dinnerOnly),
                activity: .settled,
            )
        }
        XCTAssertEqual(store.state.placeholderPrefs.enabledSlots, [.dinner])
        XCTAssertEqual(store.state.placeholderSlots, [.dinner])

        await store.send(.expireSession) {
            $0.cache = $0.cache.reset()
            $0.phase = .sessionExpired(requestDate: self.date)
            $0.knownPrefs = nil
            $0.mutationNotice = nil
            $0.savedLogOverrides = [:]
            $0.deletedIDs = [:]
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertEqual(
            store.state.placeholderPrefs.enabledSlots,
            Set(MealSlot.allCases),
            "Sign-out must not leave the previous account's slot structure in the placeholder.",
        )
        XCTAssertEqual(store.state.placeholderSlots, MealSlot.allCases)
    }
}
