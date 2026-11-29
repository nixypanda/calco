@testable import CalCo
import ComposableArchitecture
import XCTest

/// Replacement for the retired coordinator/editor-VM bridge harness. Lane D
/// deleted `AppShellCoordinator`, `DiaryEditorBridge` and the legacy editor VM;
/// the accepted behavior is now owned by the `DiaryEntries` reducer's typed
/// authoritative-apply and mutation-notice actions. These tests keep the old
/// security/content assertions: a successful local row wins over a stale
/// refetch, a delete tombstone survives reconciliation, notices are
/// generation/date guarded, and a stale completion cannot mutate newer state.
/// The held-GET-before-notice sequencing contract is tracked separately in
/// `test-migration/test-mapping.md` until D lands the completion hook.
@MainActor
final class DiaryEditorBridgeTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 16)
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

    /// Old bridge assertion: the authoritative PUT row must stay visible when
    /// a later GET still returns the old row.
    func testAuthoritativeSavedLogWinsOverStaleRefetch() async {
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
        XCTAssertEqual(store.state.visibleDay?.logs.first?.quantity?.amount, "200")

        // A stale refetch returns the old 150 g row; the local override wins.
        // The token must come from the store's live cache, not a fresh one.
        await store.send(.invalidateCachedDay(generation: generation, date: date)) {
            $0.cache = $0.cache.invalidate(self.date)
        }
        guard let (_, token) = store.state.cache.request(date) else {
            return XCTFail("Expected a fresh request token")
        }
        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: token, day: initialDay,
        ))
        XCTAssertEqual(store.state.visibleDay?.logs.first?.quantity?.amount, "200")
    }

    /// Old bridge assertion: a successful DELETE removes the row and a stale
    /// refetch cannot resurrect it.
    func testAuthoritativeDeleteTombstoneSurvivesStaleRefetch() async {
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
        XCTAssertTrue(store.state.visibleDay?.logs.isEmpty ?? false)

        await store.send(.invalidateCachedDay(generation: generation, date: date)) {
            $0.cache = $0.cache.invalidate(self.date)
        }
        guard let (_, token) = store.state.cache.request(date) else {
            return XCTFail("Expected a fresh request token")
        }
        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: token, day: initialDay,
        ))
        XCTAssertTrue(store.state.visibleDay?.logs.isEmpty ?? false)
    }

    /// Old bridge assertion: mutation feedback belongs to its captured day and
    /// generation; a stale or wrong-day notice can never rewrite current UI.
    func testMutationNoticeIsGenerationAndDateGuarded() async {
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        let store = store(day: day(logs: [log(amount: "150")]))

        await store.send(.showMutationNotice(
            generation: generation + 1, date: date, notice: notice,
        ))
        await store.send(.showMutationNotice(
            generation: generation, date: otherDate, notice: notice,
        ))
        XCTAssertNil(store.state.mutationNotice)

        await store.send(.showMutationNotice(generation: generation, date: date, notice: notice)) {
            $0.mutationNotice = notice
        }
        await store.send(.clearMutationNotice) {
            $0.mutationNotice = nil
        }
    }

    /// Old bridge assertion: a retained completion from a replaced editor
    /// cannot mutate a newer session/date.
    func testStaleCompletionCannotMutateNewerState() async {
        let cache = DiaryEntries.Cache().reset()
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected a fresh request token")
        }
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .initialLoading(requestDate: date, token: token),
                sessionGeneration: generation,
                cache: inFlight,
            ),
        ) {
            DiaryEntries()
        }

        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation + 1, requestDate: date, token: token, day: day(logs: []),
        ))
        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: otherDate, token: token, day: day(logs: []),
        ))
        XCTAssertEqual(store.state.completedFetchCount, 0)
        XCTAssertEqual(store.state.phase, .initialLoading(requestDate: date, token: token))
    }

    // MARK: - Authoritative-read-before-notice (D's completion hook)

    /// The notice is queued on the reducer but must not be displayed until the
    /// authoritative GET for that date actually settles.
    func testMutationNoticeWaitsForAuthoritativeReadCompletion() async {
        let cache = DiaryEntries.Cache().reset()
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected a fresh request token")
        }
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(
                    day: day(logs: []),
                    activity: .refreshing(requestDate: date, token: token),
                ),
                sessionGeneration: generation,
                cache: inFlight,
            ),
        ) {
            DiaryEntries()
        }

        await store.send(DiaryEntries.Action.queueMutationNotice(generation: generation, date: date, notice: notice)) {
            $0.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation, date: self.date, notice: notice,
            )
        }
        XCTAssertNil(store.state.mutationNotice, "A queued notice must not be shown before the GET")

        let fresh = day(logs: [])
        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: token, day: fresh,
        )) {
            $0.pendingMutationNotice = nil
            $0.completedFetchCount += 1
            $0.cache = inFlight.settling(self.date, token: token, result: .success(fresh)) ?? inFlight
            $0.phase = .loaded(day: fresh, activity: .settled)
        }
        await store.receive(DiaryEntries.Action.delegate(.mutationNoticeReady(
            generation: generation, date: date, notice: notice,
        )))
    }

    /// A changed date or generation before the read settles must retire the
    /// held notice rather than showing it on the wrong screen/session.
    func testMutationNoticeReadyIsRecheckedAfterRead() async {
        let cache = DiaryEntries.Cache().reset()
        guard let (inFlight, token) = cache.request(date) else {
            return XCTFail("Expected a fresh request token")
        }
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(
                    day: day(logs: []),
                    activity: .refreshing(requestDate: date, token: token),
                ),
                sessionGeneration: generation,
                cache: inFlight,
            ),
        ) {
            DiaryEntries()
        }

        await store.send(DiaryEntries.Action.queueMutationNotice(generation: generation, date: date, notice: notice)) {
            $0.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation, date: self.date, notice: notice,
            )
        }
        await store.send(DiaryEntries.Action.queueMutationNotice(
            generation: generation + 1,
            date: date,
            notice: notice,
        ))
        XCTAssertNotNil(store.state.pendingMutationNotice)

        await store.send(DiaryEntries.Action.diaryReceived(
            generation: generation + 1, requestDate: date, token: token, day: day(logs: []),
        ))
        XCTAssertNil(store.state.mutationNotice)
    }

    /// Window projects the notice only after Diary's real completion delegate,
    /// and re-checks generation/date at that point.
    func testWindowProjectsNoticeOnlyAfterCompletionDelegate() async {
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        let store = TestStore(
            initialState: WindowRoot.State(
                sessionGeneration: generation,
                today: date,
                sessionAccountID: "acct-1",
            ),
        ) {
            WindowRoot()
        }

        await store.send(.diary(.delegate(.mutationNoticeReady(
            generation: generation + 1, date: date, notice: notice,
        ))))
        await store.send(.diary(.delegate(.mutationNoticeReady(
            generation: generation, date: otherDate, notice: notice,
        ))))
        XCTAssertNil(store.state.diary.diary.mutationNotice)

        await store.send(.diary(.delegate(.mutationNoticeReady(
            generation: generation, date: date, notice: notice,
        ))))
        await store.receive { action in
            guard case let .diary(screenAction) = action,
                  case let .diary(diaryAction) = screenAction,
                  case let .showMutationNotice(receivedGeneration, receivedDate, receivedNotice) = diaryAction
            else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date
                && receivedNotice == notice
        } assert: {
            $0.diary.diary.mutationNotice = notice
        }
    }

    /// Regression: a REAL pre-write GET held in flight must not overwrite a
    /// successful mutation or release its notice. Ordered fanout invalidates
    /// the affected date before apply/notice/refresh so the stale token cannot
    /// settle, then issues exactly one authoritative post-write GET.
    func testRealPreWriteHeldGetIsInvalidatedByOrderedFanoutBeforeAuthoritativeRead() async {
        let held = HeldDiaryFetch()
        let original = log(amount: "150")
        let saved = log(amount: "200")
        let stalePreWriteDay = day(logs: [original])
        let authoritativeDay = day(logs: [saved])
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")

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
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, expectedGeneration in
                try await held.fetch(requestedDate, expectedGeneration)
            })
        }

        // Start a real pre-write GET effect and hold it.
        await store.send(.refresh) {
            var cache = $0.cache.invalidate(self.date)
            guard let (inFlight, preWriteToken) = cache.request(self.date) else {
                XCTFail("Expected a pre-write request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: initialDay,
                activity: .refreshing(requestDate: self.date, token: preWriteToken),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        await held.waitForEntry(count: 1)
        guard case let .inFlight(preWriteToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected a held pre-write in-flight request")
        }

        // Ordered mutation fanout: invalidate affected date first so stale
        // token cannot settle, even if the old response arrives before refresh.
        await store.send(.invalidateCachedDay(generation: generation, date: date)) {
            $0.cache = $0.cache.invalidate(self.date)
        }

        // Release the real pre-write GET after invalidation. Its token is dead
        // in cache; the completion must not mutate state or release notice.
        await held.release(stalePreWriteDay, at: 0)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: preWriteToken, day: stalePreWriteDay,
        ))
        XCTAssertNil(store.state.mutationNotice)
        XCTAssertNil(store.state.pendingMutationNotice)
        XCTAssertEqual(store.state.completedFetchCount, 0)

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

        await store.send(.queueMutationNotice(generation: generation, date: date, notice: notice)) {
            $0.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation, date: self.date, notice: notice,
            )
        }

        await store.send(.refresh) {
            let updated = self.day(logs: [saved])
            var refreshedCache = $0.cache.invalidate(self.date)
            guard let (inFlight, postWriteToken) = refreshedCache.request(self.date) else {
                XCTFail("Expected a post-mutation request token")
                return
            }
            refreshedCache = inFlight
            $0.cache = refreshedCache
            $0.phase = .loaded(
                day: updated,
                activity: .refreshing(requestDate: self.date, token: postWriteToken),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }

        await held.waitForEntry(count: 2)
        let calls = await held.recordedCalls()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].0, date)
        XCTAssertEqual(calls[0].1, generation)
        XCTAssertEqual(calls[1].0, date)
        XCTAssertEqual(calls[1].1, generation)

        guard case let .inFlight(postWriteToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected an in-flight post-mutation authoritative read")
        }
        await held.release(authoritativeDay, at: 1)

        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: postWriteToken, day: authoritativeDay,
        )) {
            $0.pendingMutationNotice = nil
            $0.completedFetchCount += 1
            $0.savedLogOverrides = [:]
            $0.cache = $0.cache.settling(
                self.date, token: postWriteToken, result: .success(authoritativeDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: authoritativeDay, activity: .settled)
        }
        await store.receive(DiaryEntries.Action.delegate(.mutationNoticeReady(
            generation: generation, date: date, notice: notice,
        )))
        XCTAssertNil(store.state.mutationNotice)
        XCTAssertEqual(store.state.completedFetchCount, 1)
    }

    /// Ordinary duplicate refreshes must keep coalescing while a request is
    /// already in flight; mutation invalidation is the explicit escape hatch.
    func testOrdinaryDuplicateRefreshCoalescesWhileInFlight() async {
        let held = HeldDiaryFetch()
        let initialDay = day(logs: [log(amount: "150")])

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
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, expectedGeneration in
                try await held.fetch(requestedDate, expectedGeneration)
            })
        }

        await store.send(.refresh) {
            var cache = $0.cache.invalidate(self.date)
            guard let (inFlight, token) = cache.request(self.date) else {
                XCTFail("Expected request token")
                return
            }
            cache = inFlight
            $0.cache = cache
            $0.phase = .loaded(
                day: initialDay,
                activity: .refreshing(requestDate: self.date, token: token),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        await held.waitForEntry(count: 1)

        // Duplicate ordinary refresh is coalesced: no second request/effect.
        await store.send(.refresh)
        let calls = await held.recordedCalls()
        XCTAssertEqual(calls.count, 1)

        guard case let .inFlight(token) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected original in-flight request")
        }
        await held.release(initialDay, at: 0)
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: token, day: initialDay,
        )) {
            $0.completedFetchCount += 1
            $0.cache = $0.cache.settling(
                self.date, token: token, result: .success(initialDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: initialDay, activity: .settled)
        }
    }

    /// A cancelled/superseded read must release its own in-flight token. If it
    /// stays parked in the cache, `startRequest` coalesces every later explicit
    /// `.refresh` on that date and the user's pull never issues a GET. This
    /// exercises the real seam: a cancelled token in the cache, then a real
    /// client-backed `.refresh` that must issue exactly one authoritative read.
    func testCancelledReadReleasesSlotSoNextPullRefreshIssuesExactlyOneGet() async {
        let initialDay = day(logs: [log(amount: "150")])
        var cache = DiaryEntries.Cache().seed(date, value: initialDay).invalidate(date)
        guard let (inFlight, staleToken) = cache.request(date) else {
            return XCTFail("Expected an in-flight token for the cancelled read")
        }
        cache = inFlight

        let calls = LockIsolated(0)
        let store = TestStore(
            initialState: DiaryEntries.State(
                today: date,
                phase: .loaded(
                    day: initialDay,
                    activity: .refreshing(requestDate: date, token: staleToken),
                ),
                sessionGeneration: generation,
                cache: cache,
            ),
        ) {
            DiaryEntries()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { _, _ in
                calls.withValue { $0 += 1 }
                return initialDay
            })
        }

        // Generation rejection/cancellation surfaces as `.cancelled`. The single
        // guard that matters here is token identity: only this failed token's
        // slot may be released.
        await store.send(.diaryFailed(
            generation: generation,
            requestDate: date,
            token: staleToken,
            error: .cancelled,
        )) {
            $0.cache = $0.cache.invalidate(self.date)
            $0.phase = .loaded(day: initialDay, activity: .settled)
        }
        guard case .notRequested = store.state.cache.entry(for: date) else {
            return XCTFail("Cancelled read left its token parked in the cache")
        }

        // The next real user refresh must reach the client exactly once.
        await store.send(.refresh) {
            var refreshed = $0.cache.invalidate(self.date)
            guard let (next, freshToken) = refreshed.request(self.date) else {
                XCTFail("Expected a fresh request token after cancellation")
                return
            }
            refreshed = next
            $0.cache = refreshed
            $0.phase = .loaded(
                day: initialDay,
                activity: .refreshing(requestDate: self.date, token: freshToken),
            )
            $0.pendingGoalOverride = nil
            $0.pendingPrefsOverride = nil
        }
        XCTAssertEqual(calls.value, 1, "next pull refresh did not issue one GET")
        guard case let .inFlight(freshToken) = store.state.cache.entry(for: date) else {
            return XCTFail("Expected the next refresh token to be in flight")
        }
        await store.receive(DiaryEntries.Action.diaryReceived(
            generation: generation, requestDate: date, token: freshToken, day: initialDay,
        )) {
            $0.completedFetchCount += 1
            $0.cache = $0.cache.settling(
                self.date, token: freshToken, result: .success(initialDay),
            ) ?? $0.cache
            $0.phase = .loaded(day: initialDay, activity: .settled)
        }
    }

    // MARK: - Real held dependency effect (no injected response action)

    /// Deterministic gate on the REAL `diaryClient.fetchDay` dependency. The
    /// editor's authoritative save must enter one GET, hold the notice, and
    /// only display it after the real day reply settles.
    func testWindowEditorSaveWaitsForRealAuthoritativeFetchBeforeNotice() async {
        let held = HeldDiaryFetch()
        let original = log(amount: "150")
        let saved = log(amount: "200")
        let initialDay = day(logs: [original])
        let authoritativeDay = day(logs: [saved])
        var diary = DiaryEntries.State(
            date: date,
            today: date,
            sessionGeneration: generation,
            cache: DiaryEntries.Cache().seed(date, value: initialDay),
        )
        diary.phase = .loaded(day: initialDay, activity: .settled)

        let presentationID = UUID()
        let context = WindowCaptureContext(
            date: date, slot: .breakfast, accountID: "acct-1", generation: generation,
            origin: .diary, presentationID: presentationID,
        )
        var editor = FoodLogEntry.State(
            log: original, date: date, accountID: "acct-1",
            sessionGeneration: generation, presentationID: presentationID,
        )
        editor.amount = "200"
        let notice = DiaryMutationNotice(kind: .saved, title: "Oats")
        let latest = DiaryLatest.State(
            destinationDate: date, today: date, sessionGeneration: generation,
            phase: .idle(destinationDate: date),
        )

        let store = TestStore(
            initialState: WindowRoot.State(
                sessionGeneration: generation,
                today: date,
                sessionAccountID: "acct-1",
                diary: DiaryDay.State(diary: diary, latest: latest),
                destinationStack: [.logEditor(id: "log-1", context: context)],
                logEditor: editor,
            ),
        ) {
            WindowRoot()
        } withDependencies: {
            $0.diaryClient = DiaryEntries.Client(fetchDay: { requestedDate, expectedGeneration in
                try await held.fetch(requestedDate, expectedGeneration)
            })
        }

        await store.send(WindowRoot.Action.logEditor(.delegate(.saved(
            presentationID: presentationID,
            logID: "log-1",
            date: date,
            authoritativeDiaryLog: saved,
            notice: notice,
            generation: generation,
        )))) {
            $0.logEditor = nil
            $0.destinationStack = []
        }
        await store.receive { action in
            guard case let .applyAuthoritativeMutation(delivery) = action else { return false }
            return delivery.generation == self.generation
                && delivery.affectedDates == [self.date]
                && delivery.logs.isEmpty
                && delivery.editor == .saved(
                    originalID: "log-1", date: self.date, log: saved, notice: notice,
                )
        }

        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .latest(latestAction) = screen,
                  case let .invalidateCachedSuggestions(receivedGeneration) = latestAction
            else { return false }
            return receivedGeneration == self.generation
        }
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case let .invalidateCachedDay(receivedGeneration, receivedDate) = child
            else { return false }
            return receivedGeneration == self.generation && receivedDate == self.date
        } assert: {
            $0.diary.diary.cache = $0.diary.diary.cache.invalidate(self.date)
        }
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case let .applySavedLog(receivedGeneration, log, replacingID, onDate) = child
            else { return false }
            return receivedGeneration == self.generation
                && log == saved && replacingID == "log-1" && onDate == self.date
        } assert: {
            let updated = self.day(logs: [saved])
            $0.diary.diary.savedLogOverrides = [self.date: ["log-1": saved]]
            $0.diary.diary.phase = .loaded(day: updated, activity: .settled)
        }
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case let .queueMutationNotice(receivedGeneration, receivedDate, receivedNotice) = child
            else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date && receivedNotice == notice
        } assert: {
            $0.diary.diary.pendingMutationNotice = DiaryEntries.PendingMutationNotice(
                generation: self.generation, date: self.date, notice: notice,
            )
        }
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case .refresh = child
            else { return false }
            return true
        } assert: {
            let updated = self.day(logs: [saved])
            var cache = $0.diary.diary.cache.invalidate(self.date)
            guard let (inFlight, token) = cache.request(self.date) else {
                XCTFail("Expected the refresh to issue a fresh token")
                return
            }
            cache = inFlight
            $0.diary.diary.cache = cache
            $0.diary.diary.phase = .loaded(
                day: updated,
                activity: .refreshing(requestDate: self.date, token: token),
            )
            $0.diary.diary.pendingGoalOverride = nil
            $0.diary.diary.pendingPrefsOverride = nil
        }

        // The real dependency has now been entered exactly once with the
        // captured selected date and generation. The notice is still held.
        await held.waitForEntry()
        let recordedCalls = await held.recordedCalls()
        XCTAssertEqual(recordedCalls.count, 1)
        XCTAssertEqual(recordedCalls.first?.0, date)
        XCTAssertEqual(recordedCalls.first?.1, generation)
        XCTAssertNil(store.state.diary.diary.mutationNotice)
        XCTAssertNotNil(store.state.diary.diary.pendingMutationNotice)

        guard case let .inFlight(token) = store.state.diary.diary.cache.entry(for: date) else {
            return XCTFail("Expected an in-flight authoritative read")
        }
        await held.release(authoritativeDay)

        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case let .diaryReceived(receivedGeneration, receivedDate, receivedToken, receivedDay) = child
            else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date
                && receivedToken == token
                && receivedDay == authoritativeDay
        } assert: {
            $0.diary.diary.pendingMutationNotice = nil
            $0.diary.diary.completedFetchCount += 1
            $0.diary.diary.savedLogOverrides = [:]
            $0.diary.diary.cache = $0.diary.diary.cache.settling(
                self.date, token: token, result: .success(authoritativeDay),
            ) ?? $0.diary.diary.cache
            $0.diary.diary.phase = .loaded(day: authoritativeDay, activity: .settled)
        }
        // The child DiaryEntries emits its notice-ready delegate first; the
        // composed DiaryDay then forwards the same notice upward.
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case let .delegate(delegate) = child,
                  case let .mutationNoticeReady(receivedGeneration, receivedDate, receivedNotice) = delegate
            else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date && receivedNotice == notice
        }
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .delegate(delegate) = screen,
                  case let .mutationNoticeReady(receivedGeneration, receivedDate, receivedNotice) = delegate
            else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date && receivedNotice == notice
        }
        await store.receive { action in
            guard case let .diary(screen) = action,
                  case let .diary(child) = screen,
                  case let .showMutationNotice(receivedGeneration, receivedDate, receivedNotice) = child
            else { return false }
            return receivedGeneration == self.generation
                && receivedDate == self.date && receivedNotice == notice
        } assert: {
            $0.diary.diary.mutationNotice = notice
        }
        await store.finish()
        XCTAssertEqual(store.state.diary.diary.mutationNotice, notice)
    }
}

private actor HeldDiaryFetch {
    private struct Entry {
        let date: LocalDiaryDate
        let generation: UInt64
        var continuation: CheckedContinuation<DiaryDaySnapshot, Error>?
    }

    private var entries: [Entry] = []
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func fetch(_ date: LocalDiaryDate, _ generation: UInt64) async throws -> DiaryDaySnapshot {
        let index = entries.count
        entries.append(Entry(date: date, generation: generation, continuation: nil))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                entries[index].continuation = continuation
                let waiters = entryWaiters
                entryWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        } onCancel: {
            Task { await self.cancelEntry(at: index) }
        }
    }

    func waitForEntry(count: Int = 1) async {
        while entries.count < count {
            await withCheckedContinuation { entryWaiters.append($0) }
        }
    }

    func release(_ day: DiaryDaySnapshot, at index: Int? = nil) {
        let target = index ?? entries.indices.last(where: { entries[$0].continuation != nil })
        guard let target, entries.indices.contains(target), let continuation = entries[target].continuation else {
            XCTFail("No held authoritative fetch to release")
            return
        }
        entries[target].continuation = nil
        continuation.resume(returning: day)
    }

    func recordedCalls() -> [(LocalDiaryDate, UInt64)] {
        entries.map { ($0.date, $0.generation) }
    }

    func pendingCount() -> Int {
        entries.filter { $0.continuation != nil }.count
    }

    private func cancelEntry(at index: Int) {
        guard entries.indices.contains(index), let continuation = entries[index].continuation else { return }
        entries[index].continuation = nil
        continuation.resume(throwing: CancellationError())
    }
}
