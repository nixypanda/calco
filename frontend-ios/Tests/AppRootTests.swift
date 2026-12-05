@testable import CalCo
@_spi(Internals) import ComposableArchitecture
import XCTest

@MainActor
final class AppRootTests: XCTestCase {
    func testBackgroundForwardsToWindow() async throws {
        let gate = DiaryDeleteTestGate()
        let clock = TestClock()
        var signedIn = signedInState(user: user, generation: 7)
        signedIn.window.diaryTab.diary = DiaryDeleteTestFixture.diary
        signedIn.window.diaryTab.diary.deletions.accountID = user.id
        let store = TestStore(initialState: AppRoot.State(phase: .signedIn(signedIn), sessionGeneration: 7)) {
            AppRoot()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.continuousClock = clock
            $0.logUndoClient = gate.client
            $0.diaryClient = DiaryEntries.Client(fetchDay: { _, _ in DiaryDeleteTestFixture.day })
        }
        await startAppDelete(store)
        await store.send(.background)
        await store.receive {
            if case .window(.sceneDidEnterBackground) = $0 {
                return true
            }; return false
        } assert: {
            $0.window?.toast = nil
        }
        await store.receive {
            if case .window(.diaryTab(.diary(.deletions(.commitUndoable)))) = $0 {
                return true
            }; return false
        }
        await store.receive {
            if case .window(.diaryTab(.diary(.deletions(.commit(UUID(0)))))) = $0 {
                return true
            }; return false
        } assert: { $0.window?.diaryTab.diary.deletions.records[0].phase = .committing }
        await gate.waitForCalls(1)
        await store.send(.background)
        await store.receive {
            if case .window(.sceneDidEnterBackground) = $0 {
                return true
            }; return false
        }
        await store.receive {
            if case .window(.diaryTab(.diary(.deletions(.commitUndoable)))) = $0 {
                return true
            }; return false
        }
        let intent = DiaryDeleteTestFixture.intent()
        await gate.resolve(UUID(0), .success(.deleted))
        await store.receive {
            if case .window(.diaryTab(.diary(.deletions(.completed(
                UUID(0), .success(.deleted),
            ))))) = $0 {
                return true
            }; return false
        } assert: {
            $0.window?.diaryTab.diary.deletions.records[0].phase = .awaitingApply
        }
        await store.receive { action in
            guard case let .window(.diaryTab(.diary(.deletions(.delegate(.committed(id, captured)))))) = action
            else { return false }
            return id == UUID(0) && captured == intent
        }
        await store.receive { action in
            if case .window(.diaryTab(.diary(.delegate(.deletionCommitted)))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            guard case let .window(.diaryTab(.applyAuthoritativeMutation(delivery))) = action else { return false }
            return delivery == DiaryMutationDelivery(
                generation: 7, editor: .deleted(id: intent.logID, date: intent.date, notice: nil),
            )
        }
        await store.receive { action in
            if case .window(.diaryTab(.diary(.latest(.invalidateCachedSuggestions(generation: 7))))) = action {
                return true
            }
            return false
        }
        await store.receive { action in
            if case .window(.diaryTab(.diary(.diary(.invalidateCachedDay(generation: 7, date: intent.date))))) =
                action
            {
                return true
            }
            return false
        } assert: {
            let cache = $0.window!.diaryTab.diary.diary.cache.invalidate(intent.date)
            $0.window?.diaryTab.diary.diary.cache = cache
        }
        let raw = DiaryDeleteTestFixture.day
        let filtered = DiaryDaySnapshot(
            date: raw.date, logs: Array(raw.logs.dropFirst()), goal: raw.goal, prefs: raw.prefs,
        )
        await store.receive { action in
            if case .window(.diaryTab(.diary(.diary(.applyDeletedLog(
                generation: 7, id: intent.logID, onDate: intent.date,
            ))))) = action {
                return true
            }
            return false
        } assert: {
            $0.window?.diaryTab.diary.diary.deletedIDs[intent.date] = [intent.logID]
            $0.window?.diaryTab.diary.diary.phase = .loaded(day: filtered, activity: .settled)
        }
        await store.receive { action in
            if case .window(.diaryTab(.diary(.diary(.refresh)))) = action {
                return true
            }
            return false
        } assert: {
            var entries = $0.window!.diaryTab.diary.diary
            DiaryDeleteWindowStory.beginRead(&entries)
            $0.window?.diaryTab.diary.diary = entries
        }
        await store.receive { action in
            if case .window(.diaryTab(.diary(.deletions(.settled(UUID(0)))))) = action {
                return true
            }
            return false
        } assert: { $0.window?.diaryTab.diary.deletions.records = [] }
        guard case let .inFlight(token) = try XCTUnwrap(store.state.window?.diaryTab.diary.diary.cache
            .entry(for: intent.date))
        else { return XCTFail("Expected the real mutation read") }
        await store.receive { action in
            guard case let .window(.diaryTab(.diary(.diary(.diaryReceived(generation, date, actualToken, day))))) =
                action
            else { return false }
            return generation == 7 && date == intent.date && actualToken == token && day == raw
        } assert: {
            let cache = $0.window!.diaryTab.diary.diary.cache.settling(
                intent.date, token: token, result: .success(filtered),
            )!
            $0.window?.diaryTab.diary.diary.cache = cache
            $0.window?.diaryTab.diary.diary.completedFetchCount = 1
            $0.window?.diaryTab.diary.diary.phase = .loaded(day: filtered, activity: .settled)
            $0.window?.diaryTab.diary.diary.knownPrefs = filtered.prefs
        }
        XCTAssertNil(store.state.window?.diaryTab.diary.diary.mutationNotice)
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 1)
        await store.finish()
        for phase in [AppRoot.Phase.restoring, .signedOut(nil, UsersLogin.State())] {
            let idle = TestStore(initialState: AppRoot.State(phase: phase)) { AppRoot() }
            await idle.send(.background)
            await idle.finish()
        }
    }

    func testSessionReplacementDropsDeleteRecordsAndRejectsLateResults() async throws {
        for switchAccount in [false, true] {
            let gate = DiaryDeleteTestGate()
            let clock = TestClock()
            var signedIn = signedInState(user: user, generation: 7)
            signedIn.window.diaryTab.diary = DiaryDeleteTestFixture.diary
            signedIn.window.diaryTab.diary.deletions.accountID = user.id
            final class StateBox { var value: AppRoot.State? }
            let box = StateBox()
            let store = TestStore(initialState: AppRoot.State(phase: .signedIn(signedIn), sessionGeneration: 7)) {
                CombineReducers {
                    AppRoot()
                    Reduce { state, _ in box.value = state; return .none }
                }
            } withDependencies: {
                $0.uuid = .incrementing
                $0.continuousClock = clock
                $0.logUndoClient = gate.client
                $0.date = .constant(todayDate)
            }
            await startAppDelete(store)
            if switchAccount {
                await startAppDelete(store, index: 1, recordID: 2, toastID: 3)
                await gate.waitForCalls(1)
            }
            let replacementUser = otherUser
            let phase: SessionCoordinator.Phase = switchAccount ? .signedIn(replacementUser) : .signedOut(.signedOut)
            await store.send(.sessionSnapshot(SessionSnapshot(phase: phase, generation: 8))) {
                $0.sessionGeneration = 8
                if switchAccount {
                    let actual = box.value!.window!
                    var expected = self.windowState(
                        user: replacementUser, generation: 8,
                        diaryCache: actual.diaryTab.diary.diary.cache,
                        latestCache: actual.diaryTab.diary.latest.cache, reference: actual,
                    )
                    expected.diaryTab.diary.deletions.accountID = replacementUser.id
                    $0.phase = .signedIn(AppRoot.SignedInState(user: replacementUser, window: expected))
                } else {
                    $0.phase = .signedOut(.signedOut, UsersLogin.State())
                }
            }
            if switchAccount {
                await gate.waitForCancellations(1)
                await store.send(.window(.diaryTab(.diary(.deletions(.completed(UUID(0), .success(.deleted)))))))
                await store.send(.window(.diaryTab(.diary(.deletions(.completed(
                    UUID(0), .failure(.sessionExpired),
                ))))))
                XCTAssertTrue(try XCTUnwrap(store.state.window?.diaryTab.diary.deletions.records.isEmpty))
                XCTAssertNil(store.state.window?.toast)
                XCTAssertNil(store.state.window?.diaryTab.diary.rowFailure)
            }
            let calls = await gate.calls
            XCTAssertEqual(calls.count, switchAccount ? 1 : 0)
            await store.finish()
        }
    }

    private func startAppDelete(
        _ store: TestStore<AppRoot.State, AppRoot.Action>, index: Int = 0, recordID: Int = 0, toastID: Int = 1,
    ) async {
        let intent = DiaryDeleteTestFixture.intent(index)
        let oldToast = store.state.window?.toast
        let oldID = store.state.window?.diaryTab.diary.deletions.undoableID
        await store.send(.window(.diaryTab(.diary(.deleteRow(id: intent.logID)))))
        await store.receive {
            if case .window(.diaryTab(.diary(.deletions(.delete(intent))))) = $0 {
                return true
            }; return false
        } assert: {
            if oldID != nil {
                $0.window?.diaryTab.diary.deletions.records[0].phase = .committing
            }
            $0.window?.diaryTab.diary.deletions.records.append(
                .init(id: UUID(recordID), intent: intent, phase: .undoable),
            )
        }
        await store.receive {
            if case .window(.diaryTab(.diary(.deletions(.delegate(.started))))) = $0 {
                return true
            }; return false
        }
        await store.receive {
            if case .window(.diaryTab(.diary(.delegate(.deletionStarted)))) = $0 {
                return true
            }; return false
        }
        await store.receive {
            if case .window(.diaryTab(.delegate(.logDeletePending))) = $0 {
                return true
            }; return false
        } assert: {
            $0.window?.toast = LogToast(
                id: UUID(toastID), ownerID: UUID(recordID), logID: intent.logID, date: intent.date, generation: 7,
                accountID: self.user.id, foodName: intent.foodName, phase: .shown, kind: .deleted(UUID(recordID)),
            )
        }
        if let oldToast, case let .deleted(oldID) = oldToast.kind {
            await store.receive { action in
                if case .window(.diaryTab(.diary(.deletions(.commit(oldID))))) = action {
                    return true
                }
                return false
            }
        }
    }

    private let requestID = UUID()
    private let user = AuthUser(
        id: "user-1",
        username: "user",
        role: .user,
        displayName: "User",
    )
    private let otherUser = AuthUser(
        id: "user-2",
        username: "other",
        role: .user,
        displayName: "Other",
    )
    private let admin = AuthUser(
        id: "admin-1",
        username: "admin",
        role: .admin,
        displayName: "Admin",
    )
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private var todayDate: Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 19))!
    }

    private func makeClient(
        start: @escaping @Sendable () async -> SessionCoordinator.Phase = { .signedOut(.signedOut) },
        restore: @escaping @Sendable () async -> SessionCoordinator.Phase = { .signedOut(.signedOut) },
        dismiss: @escaping @Sendable () async -> Void = {},
        handleUnauthorized: @escaping @Sendable (UInt64?, SessionUnavailableReason) async -> Bool = { _, _ in false },
        events: @escaping @Sendable () async -> AsyncStream<SessionSnapshot>,
    ) -> SessionClient {
        SessionClient(
            restore: restore,
            start: start,
            signIn: { _, _, _ in .failed(.invalidCredentials) },
            signOut: { .completed },
            returnToLogin: {},
            handleUnauthorized: handleUnauthorized,
            dismissUnsupportedAccount: dismiss,
            snapshot: { SessionSnapshot(phase: .idle, generation: 0) },
            events: events,
        )
    }

    private func signedInState(
        user: AuthUser = AuthUser(id: "user-1", username: "user", role: .user, displayName: "User"),
        generation: UInt64 = 0,
    ) -> AppRoot.SignedInState {
        AppRoot.SignedInState(
            user: user,
            window: WindowRoot.State(
                sessionGeneration: generation,
                today: today,
                sessionAccountID: user.id,
            ),
        )
    }

    private func windowState(
        user: AuthUser,
        generation: UInt64,
        diaryCache: DiaryEntries.Cache = DiaryEntries.Cache().reset(),
        latestCache: DiaryLatest.Cache = DiaryLatest.Cache().reset(),
        reference: WindowRoot.State? = nil,
    ) -> WindowRoot.State {
        var window = WindowRoot.State(
            sessionGeneration: generation,
            today: today,
            sessionAccountID: user.id,
        )
        window.diaryTab.diary = DiaryDay.State(
            date: today,
            today: today,
            sessionGeneration: generation,
            accountID: user.id,
            diaryCache: diaryCache,
            latestCache: latestCache,
        )
        if let reference {
            window.libraryTab = reference.libraryTab
            window.settingsTab = reference.settingsTab
        }
        return window
    }

    func testBootstrapInitialSnapshotTransitionsToSignedOut() async {
        let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
        continuation.yield(SessionSnapshot(phase: .idle, generation: 0))
        continuation.yield(SessionSnapshot(phase: .signedOut(.signedOut), generation: 1))
        continuation.finish()

        let client = makeClient(
            start: { .signedOut(.signedOut) },
            restore: { fatalError("startup must use guarded start, not restore") },
            events: { stream },
        )
        let store = TestStore(initialState: AppRoot.State.initial) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = client
            $0.date = .constant(todayDate)
        }

        await store.send(.task)
        await store.receive(\.sessionSnapshot)
        await store.receive(\.sessionSnapshot) {
            $0.phase = .signedOut(.signedOut, UsersLogin.State())
            $0.sessionGeneration = 1
        }
        await store.finish()
    }

    func testActiveSecondWindowStartupDoesNotResetGeneration() async {
        let signedInUser = user
        let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
        continuation.yield(SessionSnapshot(phase: .signedIn(signedInUser), generation: 5))
        continuation.finish()

        let client = makeClient(
            start: { .signedIn(signedInUser) },
            restore: { fatalError("startup must not call unguarded restore") },
            events: { stream },
        )
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(signedInState(user: signedInUser, generation: 5)),
                sessionGeneration: 5,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = client
            $0.date = .constant(todayDate)
        }

        await store.send(.task)
        await store.receive(\.sessionSnapshot)
        XCTAssertEqual(store.state.sessionGeneration, 5)
        await store.finish()
    }

    func testSignedInSnapshotTeardownsLoginState() async {
        let user = user
        final class StateBox { var value: AppRoot.State? }
        let box = StateBox()
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedOut(nil, UsersLogin.State(username: "user", password: "secret")),
                sessionGeneration: 0,
            ),
        ) {
            CombineReducers {
                AppRoot()
                Reduce { state, _ in
                    box.value = state
                    return .none
                }
            }
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(user), generation: 1))) {
            let actual = box.value!
            guard case let .signedIn(actualSignedIn) = actual.phase else {
                fatalError("expected signed-in state")
            }
            let actualWindow = actualSignedIn.window
            $0.phase = .signedIn(AppRoot.SignedInState(
                user: user,
                window: self.windowState(
                    user: user,
                    generation: 1,
                    diaryCache: actualWindow.diaryTab.diary.diary.cache,
                    latestCache: actualWindow.diaryTab.diary.latest.cache,
                    reference: actualWindow,
                ),
            ))
            $0.sessionGeneration = 1
        }

        let priorSelectedDate = LocalDiaryDate(year: 2026, month: 11, day: 17)
        let actualPost = store.state
        guard case let .signedIn(actualPostSignedIn) = actualPost.phase else {
            fatalError("expected signed-in state")
        }
        let actualPostWindow = actualPostSignedIn.window
        XCTAssertEqual(actualPostWindow.diaryTab.diary.diary.cache.generation, 0)
        XCTAssertEqual(actualPostWindow.diaryTab.diary.latest.cache.generation, 0)
        for key in [today, priorSelectedDate] {
            XCTAssertEqual(actualPostWindow.diaryTab.diary.diary.cache.entry(for: key), .notRequested)
            XCTAssertNil(actualPostWindow.diaryTab.diary.diary.cache.cached(key))
            XCTAssertEqual(actualPostWindow.diaryTab.diary.latest.cache.entry(for: key), .notRequested)
            XCTAssertNil(actualPostWindow.diaryTab.diary.latest.cache.cached(key))
        }
        let diaryProbe = actualPostWindow.diaryTab.diary.diary.cache
        XCTAssertNotNil(diaryProbe.request(today))
        let latestProbe = actualPostWindow.diaryTab.diary.latest.cache
        XCTAssertNotNil(latestProbe.request(today))
    }

    func testUnsupportedSnapshotTeardownsLoginState() async {
        let admin = admin
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedOut(nil, UsersLogin.State(username: "admin", password: "secret")),
                sessionGeneration: 0,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .unsupportedAccount(admin), generation: 1))) {
            $0.phase = .unsupportedAccount(admin)
            $0.sessionGeneration = 1
        }
    }

    func testOldGenerationSnapshotIsIgnored() async {
        let user = user
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(signedInState(user: user, generation: 2)),
                sessionGeneration: 2,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.expired), generation: 1)))
    }

    func testSubscriptionCancellationFinishesCleanly() async {
        let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
        continuation.yield(SessionSnapshot(phase: .idle, generation: 0))

        let client = makeClient(
            start: { .signedOut(.signedOut) },
            events: { stream },
        )
        let store = TestStore(initialState: AppRoot.State.initial) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = client
            $0.date = .constant(todayDate)
        }

        let task = await store.send(.task)
        await store.receive(\.sessionSnapshot)
        await task.cancel()
        continuation.finish()
        await store.finish()
    }

    func testDismissUnsupportedAccountUsesClientAndUpdatesFromSnapshot() async {
        let admin = admin
        let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
        continuation.yield(SessionSnapshot(phase: .unsupportedAccount(admin), generation: 1))

        let client = makeClient(
            dismiss: {
                continuation.yield(SessionSnapshot(phase: .signedOut(.signedOut), generation: 1))
            },
            events: { stream },
        )

        let store = TestStore(
            initialState: AppRoot.State(
                phase: .unsupportedAccount(admin),
                sessionGeneration: 1,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = client
            $0.date = .constant(todayDate)
        }

        let task = await store.send(.task)
        await store.receive(\.sessionSnapshot)

        await store.send(.dismissUnsupportedAccount)
        await store.receive(\.sessionSnapshot) {
            $0.phase = .signedOut(.signedOut, UsersLogin.State())
            $0.sessionGeneration = 1
        }

        continuation.finish()
        await task.finish()
        await store.finish()
    }

    func testSigningInSnapshotPreservesLoginStateAndTypedFailure() async {
        let loginState = UsersLogin.State(
            username: "user",
            password: "secret",
            phase: .failed(.authentication(.invalidCredentials)),
        )
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signingIn(loginState),
                sessionGeneration: 1,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.signedOut), generation: 2))) {
            $0.phase = .signedOut(.signedOut, UsersLogin.State(
                username: "user",
                password: "secret",
                phase: .failed(.authentication(.invalidCredentials)),
            ))
            $0.sessionGeneration = 2
        }
    }

    func testSignedInSnapshotPreservesWindowForSameUserAndGeneration() async {
        let user = user
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(signedInState(user: user, generation: 5)),
                sessionGeneration: 5,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(user), generation: 5)))
        XCTAssertEqual(store.state.sessionGeneration, 5)
        await store.finish()
    }

    func testSignedInSnapshotRebuildsWindowForNewGeneration() async throws {
        let user = user
        let priorSelectedDate = LocalDiaryDate(year: 2026, month: 11, day: 17)

        var priorDiaryCache = DiaryEntries.Cache().reset()
        guard let (priorDiaryInFlight, priorDiaryToken) = priorDiaryCache.request(priorSelectedDate) else {
            fatalError("prior diary cache request should succeed")
        }
        priorDiaryCache = try XCTUnwrap(priorDiaryInFlight.settling(
            priorSelectedDate,
            token: priorDiaryToken,
            result: .failure(.unknown),
        ))

        var priorLatestCache = DiaryLatest.Cache().reset()
        guard let (priorLatestInFlight, priorLatestToken) = priorLatestCache.request(priorSelectedDate) else {
            fatalError("prior latest cache request should succeed")
        }
        priorLatestCache = try XCTUnwrap(priorLatestInFlight.settling(
            priorSelectedDate,
            token: priorLatestToken,
            result: .failure(.unknown),
        ))

        final class StateBox { var value: AppRoot.State? }
        let box = StateBox()
        let priorWindow = windowState(
            user: user,
            generation: 5,
            diaryCache: priorDiaryCache,
            latestCache: priorLatestCache,
        )
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(AppRoot.SignedInState(user: user, window: priorWindow)),
                sessionGeneration: 5,
            ),
        ) {
            CombineReducers {
                AppRoot()
                Reduce { state, _ in
                    box.value = state
                    return .none
                }
            }
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(user), generation: 6))) {
            let actual = box.value!
            guard case let .signedIn(actualSignedIn) = actual.phase else {
                fatalError("expected signed-in state")
            }
            let actualWindow = actualSignedIn.window
            $0.phase = .signedIn(AppRoot.SignedInState(
                user: user,
                window: self.windowState(
                    user: user,
                    generation: 6,
                    diaryCache: actualWindow.diaryTab.diary.diary.cache,
                    latestCache: actualWindow.diaryTab.diary.latest.cache,
                    reference: actualWindow,
                ),
            ))
            $0.sessionGeneration = 6
        }

        let actualPost = store.state
        guard case let .signedIn(actualPostSignedIn) = actualPost.phase else {
            fatalError("expected signed-in state")
        }
        let actualPostWindow = actualPostSignedIn.window
        XCTAssertEqual(actualPostWindow.diaryTab.diary.diary.cache.generation, 0)
        XCTAssertEqual(actualPostWindow.diaryTab.diary.latest.cache.generation, 0)
        for key in [today, priorSelectedDate] {
            XCTAssertEqual(actualPostWindow.diaryTab.diary.diary.cache.entry(for: key), .notRequested)
            XCTAssertNil(actualPostWindow.diaryTab.diary.diary.cache.cached(key))
            XCTAssertEqual(actualPostWindow.diaryTab.diary.latest.cache.entry(for: key), .notRequested)
            XCTAssertNil(actualPostWindow.diaryTab.diary.latest.cache.cached(key))
        }
        let diaryProbe = actualPostWindow.diaryTab.diary.diary.cache
        XCTAssertNotNil(diaryProbe.request(today))
        let latestProbe = actualPostWindow.diaryTab.diary.latest.cache
        XCTAssertNotNil(latestProbe.request(today))
    }

    func testSignedInSnapshotRebuildsWindowForAccountChange() async throws {
        let priorSelectedDate = LocalDiaryDate(year: 2026, month: 11, day: 17)

        var priorDiaryCache = DiaryEntries.Cache().reset()
        guard let (priorDiaryInFlight, priorDiaryToken) = priorDiaryCache.request(priorSelectedDate) else {
            fatalError("prior diary cache request should succeed")
        }
        priorDiaryCache = try XCTUnwrap(priorDiaryInFlight.settling(
            priorSelectedDate,
            token: priorDiaryToken,
            result: .failure(.unknown),
        ))

        var priorLatestCache = DiaryLatest.Cache().reset()
        guard let (priorLatestInFlight, priorLatestToken) = priorLatestCache.request(priorSelectedDate) else {
            fatalError("prior latest cache request should succeed")
        }
        priorLatestCache = try XCTUnwrap(priorLatestInFlight.settling(
            priorSelectedDate,
            token: priorLatestToken,
            result: .failure(.unknown),
        ))

        final class StateBox { var value: AppRoot.State? }
        let box = StateBox()
        let priorWindow = windowState(
            user: user,
            generation: 5,
            diaryCache: priorDiaryCache,
            latestCache: priorLatestCache,
        )
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(AppRoot.SignedInState(user: user, window: priorWindow)),
                sessionGeneration: 5,
            ),
        ) {
            CombineReducers {
                AppRoot()
                Reduce { state, _ in
                    box.value = state
                    return .none
                }
            }
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedIn(otherUser), generation: 5))) {
            let actual = box.value!
            guard case let .signedIn(actualSignedIn) = actual.phase else {
                fatalError("expected signed-in state")
            }
            let actualWindow = actualSignedIn.window
            $0.phase = .signedIn(AppRoot.SignedInState(
                user: self.otherUser,
                window: self.windowState(
                    user: self.otherUser,
                    generation: 5,
                    diaryCache: actualWindow.diaryTab.diary.diary.cache,
                    latestCache: actualWindow.diaryTab.diary.latest.cache,
                    reference: actualWindow,
                ),
            ))
            $0.sessionGeneration = 5
        }

        let actualPost = store.state
        guard case let .signedIn(actualPostSignedIn) = actualPost.phase else {
            fatalError("expected signed-in state")
        }
        let actualPostWindow = actualPostSignedIn.window
        XCTAssertEqual(actualPostWindow.diaryTab.diary.diary.cache.generation, 0)
        XCTAssertEqual(actualPostWindow.diaryTab.diary.latest.cache.generation, 0)
        for key in [today, priorSelectedDate] {
            XCTAssertEqual(actualPostWindow.diaryTab.diary.diary.cache.entry(for: key), .notRequested)
            XCTAssertNil(actualPostWindow.diaryTab.diary.diary.cache.cached(key))
            XCTAssertEqual(actualPostWindow.diaryTab.diary.latest.cache.entry(for: key), .notRequested)
            XCTAssertNil(actualPostWindow.diaryTab.diary.latest.cache.cached(key))
        }
        let diaryProbe = actualPostWindow.diaryTab.diary.diary.cache
        XCTAssertNotNil(diaryProbe.request(today))
        let latestProbe = actualPostWindow.diaryTab.diary.latest.cache
        XCTAssertNotNil(latestProbe.request(today))
    }

    func testUnauthorizedFromWindowUsesCurrentGenerationOnly() async {
        let handled = LockIsolated<[UInt64?]>([])
        let generation: UInt64 = 5
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(signedInState(user: user, generation: generation)),
                sessionGeneration: generation,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = makeClient(
                handleUnauthorized: { receivedGeneration, _ in
                    handled.withValue { $0.append(receivedGeneration) }
                    return false
                },
                events: { AsyncStream { $0.finish() } },
            )
        }

        await store.send(.window(.delegate(.sessionExpired(
            selectedDate: today,
            generation: generation,
            reason: .expired,
        ))))
        await store.finish()
        XCTAssertEqual(handled.value, [generation])

        await store.send(.window(.delegate(.sessionExpired(
            selectedDate: today,
            generation: generation - 1,
            reason: .expired,
        ))))
        await store.finish()
        XCTAssertEqual(handled.value, [generation])
    }

    func testSignOutOrAccountSwitchClearsSettingsClipboardReceipt() async {
        let generation: UInt64 = 5
        let signedOutReceipt = APIKeyClipboardReceipt(changeCount: 41)
        let accountSwitchReceipt = APIKeyClipboardReceipt(changeCount: 42)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])

        func windowHoldingReceipt(for account: AuthUser, receipt: APIKeyClipboardReceipt) -> WindowRoot.State {
            var window = windowState(user: account, generation: generation)
            var apiKeys = SettingsApiKeys.State(accountID: account.id, generation: generation)
            apiKeys.clipboardReceipt = receipt
            window.settingsTab.path.append(.accountSettings(apiKeys))
            return window
        }

        func apiKeyClient() -> APIKeyClient {
            APIKeyClient(
                listKeys: { _ in [] },
                createKey: { _, _ in throw CancellationError() },
                revokeKey: { _, _ in },
                copySecret: { _, _, _ in nil },
                clearSecret: { receipt in cleared.withValue { $0.append(receipt) } },
                isCurrentSession: { _, _ in true },
            )
        }

        let signedOutStore = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(AppRoot.SignedInState(
                    user: user,
                    window: windowHoldingReceipt(for: user, receipt: signedOutReceipt),
                )),
                sessionGeneration: generation,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.apiKeyClient = apiKeyClient()
            $0.date = .constant(todayDate)
        }

        await signedOutStore.send(.sessionSnapshot(SessionSnapshot(
            phase: .signedOut(.signedOut),
            generation: generation + 1,
        ))) {
            $0.phase = .signedOut(.signedOut, UsersLogin.State())
            $0.sessionGeneration = generation + 1
        }
        await signedOutStore.finish()
        XCTAssertEqual(cleared.value, [signedOutReceipt])
        XCTAssertEqual(signedOutStore.state.phase, .signedOut(.signedOut, UsersLogin.State()))

        final class StateBox {
            var value: AppRoot.State?
        }
        let box = StateBox()
        let accountSwitchStore = TestStore(
            initialState: AppRoot.State(
                phase: .signedIn(AppRoot.SignedInState(
                    user: user,
                    window: windowHoldingReceipt(for: user, receipt: accountSwitchReceipt),
                )),
                sessionGeneration: generation,
            ),
        ) {
            CombineReducers {
                AppRoot()
                Reduce { state, _ in
                    box.value = state
                    return .none
                }
            }
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.apiKeyClient = apiKeyClient()
            $0.date = .constant(todayDate)
        }

        await accountSwitchStore.send(.sessionSnapshot(SessionSnapshot(
            phase: .signedIn(otherUser),
            generation: generation,
        ))) {
            guard let actual = box.value,
                  case let .signedIn(actualSignedIn) = actual.phase
            else {
                XCTFail("Expected the account switch to create a signed-in window")
                return
            }
            $0.phase = .signedIn(actualSignedIn)
            $0.sessionGeneration = actual.sessionGeneration
        }
        await accountSwitchStore.finish()
        XCTAssertEqual(cleared.value, [signedOutReceipt, accountSwitchReceipt])
        guard case let .signedIn(switchedAccount) = accountSwitchStore.state.phase else {
            return XCTFail("The account switch did not leave the app signed in")
        }
        XCTAssertEqual(switchedAccount.user, otherUser)
        XCTAssertTrue(switchedAccount.window.settingsTab.path.isEmpty)
        XCTAssertNil(switchedAccount.window.apiKeysClipboardReceipt)
    }
}
