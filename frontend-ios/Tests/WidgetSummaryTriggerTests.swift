@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class WidgetSummaryTriggerTests {
    private typealias Recorder = (events: LockIsolated<[WidgetEvent]>, client: WidgetSummaryClient)

    private var todayDate: LocalDiaryDate {
        DiaryDeleteTestFixture.today
    }

    /// The first day the medium widget no longer shows.
    private var historyDate: LocalDiaryDate {
        DiaryDeleteTestFixture.today.addingDays(-7)
    }

    private var tomorrowDate: LocalDiaryDate {
        DiaryDeleteTestFixture.today.addingDays(1)
    }

    private var generation: UInt64 {
        DiaryDeleteTestFixture.generation
    }

    private var userA: AuthUser {
        AuthUser(id: DiaryDeleteTestFixture.account, username: "user", role: .user, displayName: "User")
    }

    private var userB: AuthUser {
        AuthUser(id: "acct-2", username: "other", role: .user, displayName: "Other")
    }

    private var unsupportedUser: AuthUser {
        AuthUser(id: "other-1", username: "other", role: .other, displayName: "Other")
    }

    // MARK: - DiaryTab-level

    private func makeDiaryTabStore(recorder: Recorder) -> TestStore<DiaryTab.State, DiaryTab.Action> {
        let store = TestStore(
            initialState: DiaryTab.State(
                sessionGeneration: generation,
                accountID: DiaryDeleteTestFixture.account,
                today: todayDate,
                diary: DiaryDeleteTestFixture.diary,
            ),
        ) {
            DiaryTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.widgetSummaryClient = recorder.client
            $0.diaryClient = WidgetTestSupport.stubDiaryClient
        }
        store.exhaustivity = .off
        return store
    }

    private func delivery(logs: [LocalDiaryDate], generation: UInt64? = nil) -> DiaryMutationDelivery {
        DiaryMutationDelivery(
            generation: generation ?? self.generation,
            logs: logs.enumerated().map { index, date in
                WidgetTestSupport.foodLog(id: "log-\(index)", date: date)
            },
        )
    }

    @Test func diaryTabMutationTouchingTodayRefreshesOnce() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeDiaryTabStore(recorder: recorder)

        await store.send(.applyAuthoritativeMutation(delivery(logs: [todayDate])))
        await store.finish()

        #expect(recorder.events.value == [.refresh(todayDate, generation)])
    }

    @Test func diaryTabEditorDeliveryForTodayRefreshesOnce() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeDiaryTabStore(recorder: recorder)
        let editorLog = DiaryLog(id: "edited", mealSlot: .breakfast, title: "Oats", calories: 500)

        await store.send(.applyAuthoritativeMutation(DiaryMutationDelivery(
            generation: generation,
            editor: .saved(originalID: "edited", date: todayDate, log: editorLog),
        )))
        await store.finish()

        #expect(recorder.events.value == [.refresh(todayDate, generation)])
    }

    @Test func diaryTabEditorDeletedForTodayRefreshesOnce() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeDiaryTabStore(recorder: recorder)

        await store.send(.applyAuthoritativeMutation(DiaryMutationDelivery(
            generation: generation,
            editor: .deleted(id: "edited", date: todayDate),
        )))
        await store.finish()

        #expect(recorder.events.value == [.refresh(todayDate, generation)])
    }

    @Test func diaryTabEditorSavedForOtherDateDoesNotRefresh() async {
        for date in [historyDate, tomorrowDate] {
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)
            let editorLog = DiaryLog(id: "edited", mealSlot: .breakfast, title: "Oats", calories: 500)

            await store.send(.applyAuthoritativeMutation(DiaryMutationDelivery(
                generation: generation,
                editor: .saved(originalID: "edited", date: date, log: editorLog),
            )))
            await store.finish()

            #expect(recorder.events.value == [], "date \(date.formatted)")
        }
    }

    @Test func diaryTabDeliveriesForAnyShownDayRefresh() async {
        for offset in [-6, -1] {
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)

            await store.send(.applyAuthoritativeMutation(delivery(logs: [todayDate.addingDays(offset)])))
            await store.finish()

            #expect(recorder.events.value == [.refresh(todayDate, generation)], "offset \(offset)")
        }
    }

    @Test func diaryTabOtherDateDeliveriesDoNotRefresh() async {
        for date in [historyDate, tomorrowDate] {
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)

            await store.send(.applyAuthoritativeMutation(delivery(logs: [date])))
            await store.finish()

            #expect(recorder.events.value == [], "date \(date.formatted)")
        }
    }

    @Test func diaryTabMultiDateDeliveryContainingTodayRefreshesExactlyOnce() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeDiaryTabStore(recorder: recorder)

        await store.send(.applyAuthoritativeMutation(delivery(logs: [historyDate, todayDate, todayDate])))
        await store.finish()

        #expect(recorder.events.value == [.refresh(todayDate, generation)])
    }

    @Test func diaryTabStaleGenerationDoesNotRefresh() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeDiaryTabStore(recorder: recorder)

        await store.send(.applyAuthoritativeMutation(delivery(logs: [todayDate], generation: 6)))
        await store.finish()

        #expect(recorder.events.value.isEmpty)
    }

    @Test func diaryTabSavedGoalForTodayAndHistoryRefreshButTomorrowDoesNot() async {
        for effective in [todayDate, historyDate] {
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)
            let targets = DiaryGoalTargets(
                calorieTarget: 2200, proteinTargetG: 140, carbsTargetG: 250, fatTargetG: 70,
            )

            await store.send(.applySavedGoal(targets: targets, effectiveDate: effective))
            await store.finish()

            #expect(
                recorder.events.value ==
                    [.refresh(todayDate, generation)],
                "effective \(effective.formatted)",
            )
        }

        let recorder = WidgetTestSupport.recorder()
        let store = makeDiaryTabStore(recorder: recorder)
        await store.send(.applySavedGoal(
            targets: DiaryGoalTargets(calorieTarget: 2200),
            effectiveDate: tomorrowDate,
        ))
        await store.finish()
        #expect(recorder.events.value.isEmpty)
    }

    @Test func diaryTabCopiedDelegateToTodayRefreshesAndToHistoryDoesNot() async {
        for destination in [todayDate, todayDate.addingDays(-6)] {
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)
            let log = WidgetTestSupport.foodLog(id: "copied", date: destination)

            await store.send(.diary(.delegate(.copied(
                requestID: UUID(0),
                destinationDate: destination,
                destinationSlot: .breakfast,
                sessionGeneration: generation,
                logs: [log],
            ))))
            await store.finish()

            #expect(recorder.events.value == [.refresh(todayDate, generation)])
        }
        do {
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)
            let log = WidgetTestSupport.foodLog(id: "copied", date: historyDate)

            await store.send(.diary(.delegate(.copied(
                requestID: UUID(0),
                destinationDate: historyDate,
                destinationSlot: .breakfast,
                sessionGeneration: generation,
                logs: [log],
            ))))
            await store.finish()

            #expect(recorder.events.value.isEmpty)
        }
        do {
            // Stale payload generation (6 vs state 7) must not refresh even
            // when the destination is today.
            let recorder = WidgetTestSupport.recorder()
            let store = makeDiaryTabStore(recorder: recorder)
            let log = WidgetTestSupport.foodLog(id: "copied", date: todayDate)

            await store.send(.diary(.delegate(.copied(
                requestID: UUID(0),
                destinationDate: todayDate,
                destinationSlot: .breakfast,
                sessionGeneration: 6,
                logs: [log],
            ))))
            await store.finish()

            #expect(recorder.events.value.isEmpty)
        }
    }

    // MARK: - WindowRoot-level

    private func makeWindowStore(recorder: Recorder) -> TestStore<WindowRoot.State, WindowRoot.Action> {
        let store = TestStore(
            initialState: WindowRoot.State(
                sessionGeneration: generation,
                today: todayDate,
                sessionAccountID: DiaryDeleteTestFixture.account,
            ),
        ) {
            WindowRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.sessionClient = WidgetTestSupport.sessionClient()
            $0.widgetSummaryClient = recorder.client
            $0.diaryClient = WidgetTestSupport.stubDiaryClient
            $0.searchHistoryClient = WidgetTestSupport.stubSearchHistoryClient
        }
        store.exhaustivity = .off
        return store
    }

    @Test func windowAssistantAndLibraryTodayMutationsForwardToExactlyOneRefresh() async {
        do {
            let recorder = WidgetTestSupport.recorder()
            let store = makeWindowStore(recorder: recorder)

            await store.send(.assistantTab(.delegate(.diaryMutated(delivery(logs: [todayDate])))))
            await store.finish()

            #expect(recorder.events.value == [.refresh(todayDate, generation)])
        }
        do {
            let recorder = WidgetTestSupport.recorder()
            let store = makeWindowStore(recorder: recorder)

            await store.send(.libraryTab(.delegate(.diaryMutated(delivery(logs: [todayDate])))))
            await store.finish()

            #expect(recorder.events.value == [.refresh(todayDate, generation)])
        }
    }

    @Test func windowHistoryMutationsDoNotRefresh() async {
        for useAssistantTab in [true, false] {
            let recorder = WidgetTestSupport.recorder()
            let store = makeWindowStore(recorder: recorder)
            let action: WindowRoot.Action = useAssistantTab
                ? .assistantTab(.delegate(.diaryMutated(delivery(logs: [historyDate]))))
                : .libraryTab(.delegate(.diaryMutated(delivery(logs: [historyDate]))))

            await store.send(action)
            await store.finish()

            #expect(recorder.events.value.isEmpty)
        }
    }

    // MARK: - AppRoot-level

    private func signedInState(user: AuthUser, generation: UInt64) -> AppRoot.SignedInState {
        AppRoot.SignedInState(
            user: user,
            window: WindowRoot.State(
                sessionGeneration: generation,
                today: todayDate,
                sessionAccountID: user.id,
            ),
        )
    }

    private func makeAppRootStore(
        initial: AppRoot.State,
        date: LocalDiaryDate,
        recorder: Recorder,
        handled: LockIsolated<[UInt64?]> = LockIsolated([]),
    ) -> TestStore<AppRoot.State, AppRoot.Action> {
        let store = TestStore(initialState: initial) {
            AppRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.sessionClient = WidgetTestSupport.sessionClient(handled: handled)
            $0.date = .constant(WidgetTestSupport.date(from: date))
            $0.widgetSummaryClient = recorder.client
            $0.diaryClient = WidgetTestSupport.stubDiaryClient
            $0.searchHistoryClient = WidgetTestSupport.stubSearchHistoryClient
        }
        store.exhaustivity = .off
        return store
    }

    private func signedInInitialState(user: AuthUser, generation: UInt64) -> AppRoot.State {
        AppRoot.State(
            phase: .signedIn(signedInState(user: user, generation: generation)),
            sessionGeneration: generation,
        )
    }

    @Test func appRootEnteringSignedInClearsThenRefreshes() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: AppRoot.State(phase: .signedOut(nil, UsersLogin.State()), sessionGeneration: 0),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(userA), generation: 5)))
        await store.finish()

        // Every created-window signedIn landing clears first, then refreshes,
        // regardless of the prior phase.
        #expect(recorder.events.value == [.clear, .refresh(todayDate, 5)])
    }

    @Test func appRootSameUserSameGenerationSnapshotEmitsNoEvents() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(userA), generation: 5)))
        await store.finish()

        #expect(recorder.events.value.isEmpty)
    }

    @Test func appRootForegroundSameDateRefreshes() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.foreground)
        await store.finish()

        #expect(recorder.events.value == [.refresh(todayDate, 5)])
    }

    @Test func appRootForegroundNewDateRefreshesWithNewTodayAndUpdatesWindow() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: tomorrowDate,
            recorder: recorder,
        )

        let newToday = tomorrowDate
        await store.send(.foreground)
        // `finish()` alone does not drain this deep send chain before the
        // assertion, so receive the window fan-out explicitly (the pattern
        // WindowRootTests uses for todayChanged), then drain the rest.
        await store.receive { action in
            guard case let .window(.todayChanged(date)) = action else { return false }
            return date == newToday
        } assert: {
            $0.window?.today = newToday
        }
        await store.finish()

        #expect(recorder.events.value == [.refresh(tomorrowDate, 5)])
        #expect(store.state.window?.today == tomorrowDate)
    }

    @Test func appRootCalendarDayChangedSignedInRefreshes() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.calendarDayChanged)
        await store.finish()

        #expect(recorder.events.value == [.refresh(todayDate, 5)])
    }

    @Test func appRootForegroundAndCalendarDayChangedOutsideSignedInDoNothing() async {
        let initials: [AppRoot.State] = [
            AppRoot.State(phase: .signedOut(nil, UsersLogin.State()), sessionGeneration: 0),
            AppRoot.State(phase: .signingIn(UsersLogin.State()), sessionGeneration: 1),
            AppRoot.State.initial,
        ]
        for initial in initials {
            let recorder = WidgetTestSupport.recorder()
            let store = makeAppRootStore(initial: initial, date: todayDate, recorder: recorder)

            await store.send(.foreground)
            await store.send(.calendarDayChanged)
            await store.finish()

            #expect(recorder.events.value.isEmpty, "initial phase \(initial.phase)")
        }
    }

    @Test func appRootSignOutSnapshotClearsOnce() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.signedOut), generation: 6)))
        await store.finish()

        #expect(recorder.events.value == [.clear])
    }

    @Test func appRootExpirySnapshotClears() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.expired), generation: 6)))
        await store.finish()

        #expect(recorder.events.value == [.clear])
    }

    @Test func appRootAccountSwitchClearsThenRefreshesInOrder() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(userB), generation: 6)))
        await store.finish()

        #expect(recorder.events.value == [.clear, .refresh(todayDate, 6)])
    }

    @Test func appRootSignedInToUnsupportedAccountClears() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(unsupportedUser), generation: 6)))
        await store.finish()

        #expect(recorder.events.value == [.clear])
    }

    @Test func appRootStaleSnapshotEmitsNoEvents() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.signedOut), generation: 4)))
        await store.finish()

        #expect(recorder.events.value.isEmpty)
        #expect(store.state.sessionGeneration == 5)
    }

    @Test func appRootStaleSessionExpiredDelegateDoesNotClearDirectly() async {
        let recorder = WidgetTestSupport.recorder()
        let handled = LockIsolated<[UInt64?]>([])
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
            handled: handled,
        )

        await store.send(.window(.delegate(.sessionExpired(
            selectedDate: todayDate,
            generation: 4,
            reason: .expired,
        ))))
        await store.finish()

        #expect(recorder.events.value.isEmpty)
        #expect(handled.value.isEmpty)
    }

    @Test func appRootCurrentSessionExpiredDelegateHandlesUnauthorizedWithoutDirectClear() async {
        let recorder = WidgetTestSupport.recorder()
        let handled = LockIsolated<[UInt64?]>([])
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
            handled: handled,
        )

        await store.send(.window(.delegate(.sessionExpired(
            selectedDate: todayDate,
            generation: 5,
            reason: .expired,
        ))))
        await store.finish()

        #expect(handled.value == [5])
        #expect(recorder.events.value.isEmpty)
    }

    @Test func appRootIdleAndRestoringSnapshotsFromSignedInClear() async {
        let phases: [SessionCoordinator.Phase] = [.idle, .restoring]
        for phase in phases {
            let recorder = WidgetTestSupport.recorder()
            let store = makeAppRootStore(
                initial: signedInInitialState(user: userA, generation: 5),
                date: todayDate,
                recorder: recorder,
            )

            await store.send(.sessionSnapshot(SessionSnapshot(phase: phase, generation: 6)))
            await store.finish()

            #expect(recorder.events.value == [.clear], "phase \(phase)")
        }
    }

    @Test func appRootRestoreFailedSnapshotFromSignedInClears() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(
            phase: .restoreFailed(.invalidCredentials),
            generation: 6,
        )))
        await store.finish()

        #expect(recorder.events.value == [.clear])
    }

    @Test func appRootSameUserNewGenerationClearsThenRefreshes() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: signedInInitialState(user: userA, generation: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(userA), generation: 6)))
        await store.finish()

        #expect(recorder.events.value == [.clear, .refresh(todayDate, 6)])
    }

    @Test func appRootSignedOutReemittedSnapshotClears() async {
        let recorder = WidgetTestSupport.recorder()
        let store = makeAppRootStore(
            initial: AppRoot.State(phase: .signedOut(nil, UsersLogin.State()), sessionGeneration: 5),
            date: todayDate,
            recorder: recorder,
        )

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.signedOut), generation: 6)))
        await store.finish()

        // Every snapshot landing in a non-signedIn phase clears, even when
        // the app was already signed out.
        #expect(recorder.events.value == [.clear])
    }
}
