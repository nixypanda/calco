@testable import CalCo
@_spi(Internals) import ComposableArchitecture
import Foundation
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class AppRootTests {
    @Test func sessionSnapshotBootstrapAndPhaseTransitions() async {
        do {
            let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
            continuation.yield(SessionSnapshot(phase: .idle, generation: 0))
            continuation.yield(SessionSnapshot(phase: .signedOut(.signedOut), generation: 1))
            continuation.finish()

            let store = streamStore(
                initial: .initial,
                restore: { fatalError("startup must use guarded start, not restore") },
                stream: stream,
            )

            await store.send(.task)
            await store.receive(\.sessionSnapshot)
            await store.receive(\.sessionSnapshot) {
                $0.phase = .signedOut(
                    .signedOut,
                    UsersLogin.State(sessionUnavailableReason: .signedOut),
                )
                $0.sessionGeneration = 1
            }
            await store.finish()
        }
        do {
            let signedInUser = user
            let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
            continuation.yield(SessionSnapshot(phase: .signedIn(signedInUser), generation: 5))
            continuation.finish()

            let store = streamStore(
                initial: AppRoot.State(
                    phase: .signedIn(signedInState(user: signedInUser, generation: 5)),
                    sessionGeneration: 5,
                ),
                start: { .signedIn(signedInUser) },
                restore: { fatalError("startup must not call unguarded restore") },
                stream: stream,
            )

            await store.send(.task)
            await store.receive(\.sessionSnapshot)
            #expect(store.state.sessionGeneration == 5)
            await store.finish()
        }
        do {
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
        }
        do {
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
        do {
            let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
            continuation.yield(SessionSnapshot(phase: .idle, generation: 0))

            let store = streamStore(initial: .initial, stream: stream)

            let task = await store.send(.task)
            await store.receive(\.sessionSnapshot)
            await task.cancel()
            continuation.finish()
            await store.finish()
        }
        do {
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
                    sessionUnavailableReason: .signedOut,
                ))
                $0.sessionGeneration = 2
            }
        }
    }

    @Test func signedOutSnapshotThreadsAndClearsExpiredLoginReason() async {
        let store = TestStore(
            initialState: AppRoot.State(
                phase: .signedOut(nil, UsersLogin.State()),
                sessionGeneration: 0,
            ),
        ) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.unimplemented
            $0.date = .constant(todayDate)
        }

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.expired), generation: 1))) {
            $0.phase = .signedOut(
                .expired,
                UsersLogin.State(sessionUnavailableReason: .expired),
            )
            $0.sessionGeneration = 1
        }
        #expect(store.state.login?.presentation.notice == .expiredSession)

        await store.send(.sessionSnapshot(SessionSnapshot(phase: .signedOut(.signedOut), generation: 2))) {
            $0.phase = .signedOut(
                .signedOut,
                UsersLogin.State(sessionUnavailableReason: .signedOut),
            )
            $0.sessionGeneration = 2
        }
        #expect(store.state.login?.presentation.notice == nil)
    }

    @Test func sessionReplacementDropsDeleteRecordsAndRejectsLateResults() async {
        for switchAccount in [false, true] {
            let gate = DiaryDeleteTestGate()
            let receipt = APIKeyClipboardReceipt(changeCount: 31)
            let clearedReceipts = LockIsolated<[APIKeyClipboardReceipt]>([])
            var signedIn = signedInState(user: user, generation: 7)
            signedIn.window.diaryTab.diary = DiaryDeleteTestFixture.diary
            signedIn.window.diaryTab.diary.deletions.accountID = user.id
            var apiKeys = SettingsApiKeys.State(accountID: user.id, generation: 7)
            apiKeys.clipboardReceipt = receipt
            signedIn.window.settingsTab.path.append(.accountSettings(apiKeys))
            final class StateBox { var value: AppRoot.State? }
            let box = StateBox()
            let store = TestStore(initialState: AppRoot.State(phase: .signedIn(signedIn), sessionGeneration: 7)) {
                CombineReducers {
                    AppRoot()
                    Reduce { state, _ in box.value = state; return .none }
                }
            } withDependencies: {
                $0.uuid = .incrementing
                $0.logUndoClient = gate.client
                $0.date = .constant(todayDate)
                $0.apiKeyClient = APIKeyClient(
                    listKeys: { _ in [] },
                    createKey: { _, _ in throw CancellationError() },
                    revokeKey: { _, _ in },
                    copySecret: { _, _, _ in nil },
                    clearSecret: { value in clearedReceipts.withValue { $0.append(value) } },
                    isCurrentSession: { _, _ in true },
                )
            }
            await startAppDelete(store)
            if switchAccount {
                await startAppDelete(store, index: 1, recordID: 1)
            }
            await gate.waitForCalls(switchAccount ? 2 : 1)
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
                    $0.phase = .signedOut(
                        .signedOut,
                        UsersLogin.State(sessionUnavailableReason: .signedOut),
                    )
                }
            }
            if switchAccount {
                await gate.waitForCancellations(2)
                await store.send(.window(.diaryTab(.diary(.deletions(.completed(UUID(0), .success(.deleted)))))))
                await store.send(.window(.diaryTab(.diary(.deletions(.completed(
                    UUID(0), .failure(.sessionExpired),
                ))))))
                #expect(store.state.window?.diaryTab.diary.deletions.records.isEmpty == true)
                #expect(store.state.window?.diaryTab.diary.rowFailure == nil)
            }
            let calls = await gate.calls
            #expect(calls.count == (switchAccount ? 2 : 1))
            #expect(clearedReceipts.value == [receipt])
            await store.finish()
        }
    }

    private func startAppDelete(
        _ store: TestStore<AppRoot.State, AppRoot.Action>, index: Int = 0, recordID: Int = 0,
    ) async {
        let intent = DiaryDeleteTestFixture.intent(index)
        await store.send(.window(.diaryTab(.diary(.deleteRow(id: intent.logID)))))
        await store.receive { action in
            guard case let .window(.diaryTab(.diary(.deletions(.deleteNow(actual))))) = action else {
                return false
            }
            return actual == intent
        } assert: {
            $0.window?.diaryTab.diary.deletions.records.append(
                .init(id: UUID(recordID), intent: intent, phase: .committing),
            )
        }
    }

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
    private let unsupportedUser = AuthUser(
        id: "other-1",
        username: "other",
        role: .other,
        displayName: "Other",
    )
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private var todayDate: Date {
        Calendar.gregorianInCurrentTimeZone.date(from: DateComponents(year: 2026, month: 11, day: 19))!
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

    private func streamStore(
        initial: AppRoot.State,
        start: @escaping @Sendable () async -> SessionCoordinator.Phase = { .signedOut(.signedOut) },
        restore: @escaping @Sendable () async -> SessionCoordinator.Phase = { .signedOut(.signedOut) },
        dismiss: @escaping @Sendable () async -> Void = {},
        stream: AsyncStream<SessionSnapshot>,
    ) -> TestStore<AppRoot.State, AppRoot.Action> {
        let client = makeClient(start: start, restore: restore, dismiss: dismiss, events: { stream })
        return TestStore(initialState: initial) { AppRoot() } withDependencies: {
            $0.sessionClient = client
            $0.date = .constant(todayDate)
        }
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

    @Test func dismissUnsupportedAccountUsesClientAndUpdatesFromSnapshot() async {
        let unsupportedUser = unsupportedUser
        let (stream, continuation) = AsyncStream.makeStream(of: SessionSnapshot.self)
        continuation.yield(SessionSnapshot(phase: .unsupportedAccount(unsupportedUser), generation: 1))

        let store = streamStore(
            initial: AppRoot.State(
                phase: .signedOut(nil, UsersLogin.State(username: "other", password: "secret")),
                sessionGeneration: 0,
            ),
            dismiss: {
                continuation.yield(SessionSnapshot(phase: .signedOut(.signedOut), generation: 1))
            },
            stream: stream,
        )

        let task = await store.send(.task)
        await store.receive(\.sessionSnapshot) {
            $0.phase = .unsupportedAccount(unsupportedUser)
            $0.sessionGeneration = 1
        }

        await store.send(.dismissUnsupportedAccount)
        await store.receive(\.sessionSnapshot) {
            $0.phase = .signedOut(
                .signedOut,
                UsersLogin.State(sessionUnavailableReason: .signedOut),
            )
            $0.sessionGeneration = 1
        }

        continuation.finish()
        await task.finish()
        await store.finish()
    }

    @Test func signedInSnapshotRebuildsWindowForNewGenerationOrAccountChange() async throws {
        let cases: [(AuthUser, UInt64)] = [(user, 6), (otherUser, 5)]
        for (snapshotUser, snapshotGeneration) in cases {
            let user = user
            let priorSelectedDate = LocalDiaryDate(year: 2026, month: 11, day: 17)

            var priorDiaryCache = DiaryEntries.Cache().reset()
            guard let (priorDiaryInFlight, priorDiaryToken) = priorDiaryCache.request(priorSelectedDate) else {
                fatalError("prior diary cache request should succeed")
            }
            priorDiaryCache = try #require(priorDiaryInFlight.settling(
                priorSelectedDate,
                token: priorDiaryToken,
                result: .failure(.unknown),
            ))

            var priorLatestCache = DiaryLatest.Cache().reset()
            guard let (priorLatestInFlight, priorLatestToken) = priorLatestCache.request(priorSelectedDate) else {
                fatalError("prior latest cache request should succeed")
            }
            priorLatestCache = try #require(priorLatestInFlight.settling(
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

            await store.send(.sessionSnapshot(SessionSnapshot(
                phase: .signedIn(snapshotUser),
                generation: snapshotGeneration,
            ))) {
                let actual = box.value!
                guard case let .signedIn(actualSignedIn) = actual.phase else {
                    fatalError("expected signed-in state")
                }
                let actualWindow = actualSignedIn.window
                $0.phase = .signedIn(AppRoot.SignedInState(
                    user: snapshotUser,
                    window: self.windowState(
                        user: snapshotUser,
                        generation: snapshotGeneration,
                        diaryCache: actualWindow.diaryTab.diary.diary.cache,
                        latestCache: actualWindow.diaryTab.diary.latest.cache,
                        reference: actualWindow,
                    ),
                ))
                $0.sessionGeneration = snapshotGeneration
            }

            let actualPost = store.state
            guard case let .signedIn(actualPostSignedIn) = actualPost.phase else {
                fatalError("expected signed-in state")
            }
            let actualPostWindow = actualPostSignedIn.window
            #expect(actualPostSignedIn.user == snapshotUser)
            #expect(actualPostWindow.diaryTab.diary.diary.cache.generation == 0)
            #expect(actualPostWindow.diaryTab.diary.latest.cache.generation == 0)
            for key in [today, priorSelectedDate] {
                #expect(actualPostWindow.diaryTab.diary.diary.cache.entry(for: key) == .notRequested)
                #expect(actualPostWindow.diaryTab.diary.diary.cache.cached(key) == nil)
                #expect(actualPostWindow.diaryTab.diary.latest.cache.entry(for: key) == .notRequested)
                #expect(actualPostWindow.diaryTab.diary.latest.cache.cached(key) == nil)
            }
        }
    }

    @Test func unauthorizedFromWindowUsesCurrentGenerationOnly() async {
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
        #expect(handled.value == [generation])

        await store.send(.window(.delegate(.sessionExpired(
            selectedDate: today,
            generation: generation - 1,
            reason: .expired,
        ))))
        await store.finish()
        #expect(handled.value == [generation])
    }
}
