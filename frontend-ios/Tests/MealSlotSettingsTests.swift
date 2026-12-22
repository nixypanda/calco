@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class MealSlotSettingsTests: XCTestCase {
    private let generation = UInt64(42)
    private let accountID = "user-1"
    private let settingsID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    private var context: DiarySettings.RequestContext {
        DiarySettings.RequestContext(
            accountID: accountID,
            generation: generation,
            settingsID: settingsID,
        )
    }

    private func allSlots() -> Set<MealSlot> {
        Set(MealSlot.allCases)
    }

    private func initialState() -> MealSlotSettings.State {
        var state = MealSlotSettings.State(
            accountID: accountID,
            sessionGeneration: generation,
            id: settingsID,
        )
        state.prefsLoadToken = 1
        return state
    }

    private func makeStore(
        state: MealSlotSettings.State,
        fetchPreferences: @escaping @Sendable (DiarySettings.RequestContext) async throws -> DiaryPreferences = { _ in
            XCTFail("unexpected fetchPreferences")
            throw DiarySettingsServiceError.unknown
        },
        updatePreferences: @escaping @Sendable (DiarySettings.RequestContext, DiaryPreferences) async throws
            -> DiaryPreferences = { _, _ in
                XCTFail("unexpected updatePreferences")
                throw DiarySettingsServiceError.unknown
            },
    ) -> TestStore<MealSlotSettings.State, MealSlotSettings.Action> {
        TestStore(initialState: state) {
            MealSlotSettings()
        } withDependencies: {
            $0.diarySettingsClient = DiarySettings.Client(
                fetchGoal: { _, _ in
                    XCTFail("unexpected fetchGoal")
                    throw DiarySettingsServiceError.unknown
                },
                saveGoal: { _, _ in
                    XCTFail("unexpected saveGoal")
                    throw DiarySettingsServiceError.unknown
                },
                fetchPreferences: fetchPreferences,
                updatePreferences: updatePreferences,
            )
        }
    }

    func testTaskLoadsOnceAndIgnoresStaleLoadAndSaveContexts() async {
        let prefs = DiaryPreferences(enabledSlots: allSlots())
        let selected = allSlots().subtracting([.snack])
        let authoritative = DiaryPreferences(enabledSlots: selected)
        let loadCalls = LockIsolated(0)
        let loadGate = Gate()
        let saveGate = Gate()
        let store = makeStore(state: initialState(), fetchPreferences: { _ in
            loadCalls.withValue { $0 += 1 }
            await loadGate.wait()
            return prefs
        }, updatePreferences: { _, _ in
            await saveGate.wait()
            return authoritative
        })

        await store.send(.task)
        await store.receive(.load) {
            $0.prefsLoadToken = 2
            $0.prefsPhase = .loading
        }
        await store.send(.task)
        XCTAssertEqual(loadCalls.value, 1)

        let stale = [
            DiarySettings.RequestContext(accountID: "foreign", generation: generation, settingsID: settingsID),
            DiarySettings.RequestContext(accountID: accountID, generation: generation + 1, settingsID: settingsID),
            DiarySettings.RequestContext(accountID: accountID, generation: generation, settingsID: UUID(99)),
        ]
        for foreign in stale {
            await store.send(.prefsReceived(context: foreign, token: 2, result: .failure(.unauthorized)))
            await store.send(.prefsReceived(context: foreign, token: 2, result: .success(authoritative)))
        }
        await store.send(.prefsReceived(context: context, token: 1, result: .success(authoritative)))
        await loadGate.release()
        await store.receive(.prefsReceived(context: context, token: 2, result: .success(prefs))) {
            $0.prefsPhase = .loaded(prefs)
            $0.selectedSlots = prefs.enabledSlots
        }

        await store.send(.toggleSlot(.snack, false)) { $0.selectedSlots = selected }
        await store.send(.savePreferences) { $0.prefsSave = .saving }
        for foreign in stale {
            await store.send(.prefsSaveReceived(context: foreign, token: 2, result: .failure(.unauthorized)))
            await store.send(.prefsSaveReceived(context: foreign, token: 2, result: .success(prefs)))
        }
        await store.send(.prefsSaveReceived(context: context, token: 1, result: .failure(.unauthorized)))
        await saveGate.release()
        await store.receive(.prefsSaveReceived(context: context, token: 2, result: .success(authoritative))) {
            $0.prefsPhase = .loaded(authoritative)
            $0.prefsSave = .savedPendingDelivery
        }
        await store.receive(.delegate(.preferencesSaved(
            settingsID: settingsID, generation: generation, prefs: CalCoStoreMapping.diaryPrefs(from: authoritative),
        )))
    }

    func testUnauthorizedSaveExpiresOnlySlotsOnce() async {
        let prefs = DiaryPreferences(enabledSlots: allSlots())
        var state = initialState()
        state.prefsPhase = .loaded(prefs)
        state.selectedSlots = prefs.enabledSlots
        let store = makeStore(state: state, updatePreferences: { _, _ in
            throw DiarySettingsServiceError.unauthorized
        })
        await store.send(.toggleSlot(.snack, false)) { $0.selectedSlots.remove(.snack) }
        await store.send(.savePreferences) { $0.prefsSave = .saving }
        let message = String(localized: "diary.error.sessionExpired")
        await store.receive(.prefsSaveReceived(context: context, token: 1, result: .failure(.unauthorized))) {
            $0.prefsSave = .failed(message)
            $0.prefsPhase = .failed(message, pose: .signedOut)
            $0.lifecycle = .expired
        }
        await store.receive(.delegate(.sessionExpired(settingsID: settingsID, generation: generation)))
        await store.send(.prefsSaveReceived(context: context, token: 1, result: .success(prefs)))
        await store.send(.prefsSaveReceived(context: context, token: 1, result: .failure(.unauthorized)))
    }

    func testSaveValidatesSelectionAndDelegatesAuthoritativePrefs() async {
        let closeStore = makeStore(state: initialState())
        await closeStore.send(.closeTapped)
        await closeStore.receive(.delegate(.close(settingsID: settingsID)))

        let original = DiaryPreferences(enabledSlots: allSlots())
        let selected = allSlots().subtracting([.snack])
        let authoritative = DiaryPreferences(enabledSlots: selected)
        let captured = PrefsCapture()
        var state = initialState()
        state.prefsPhase = .loaded(original)
        state.selectedSlots = selected

        let store = makeStore(
            state: state,
            updatePreferences: { _, request in
                await captured.record(request)
                return authoritative
            },
        )
        XCTAssertTrue(store.state.canSavePreferences)

        await store.send(.savePreferences) { $0.prefsSave = .saving }
        await captured.wait()
        let savedPrefs = await captured.snapshot()
        XCTAssertEqual(savedPrefs, DiaryPreferences(enabledSlots: selected))

        await store.receive(.prefsSaveReceived(context: context, token: 1, result: .success(authoritative))) {
            $0.prefsPhase = .loaded(authoritative)
            $0.selectedSlots = selected
            $0.prefsSave = .savedPendingDelivery
        }
        await store.receive(.delegate(.preferencesSaved(
            settingsID: settingsID,
            generation: generation,
            prefs: CalCoStoreMapping.diaryPrefs(from: authoritative),
        )))
        XCTAssertTrue(store.state.isAwaitingSavedDelivery)
        XCTAssertTrue(store.state.isLeaveGuarded)
        XCTAssertFalse(store.state.hasUnsavedPreferencesChanges)
        XCTAssertFalse(store.state.canEditForm)
        await store.send(.closeTapped)
        await store.send(.load)
        await store.send(.retryPreferences)
        await store.send(.toggleSlot(.breakfast, false))

        var empty = initialState()
        empty.prefsPhase = .loaded(original)
        empty.selectedSlots = []
        let emptyStore = makeStore(state: empty)
        await emptyStore.send(.savePreferences) {
            $0.prefsSave = .failed(String(localized: "settings.slots.error.empty"))
        }
        XCTAssertEqual(
            emptyStore.state.prefsSave.errorMessage,
            String(localized: "settings.slots.error.empty"),
        )
    }

    func testAmbiguousSaveReconcileMismatchKeepsDraftAndReportsReconciled() async {
        let original = DiaryPreferences(enabledSlots: allSlots())
        let selected = allSlots().subtracting([.snack])
        let requested = DiaryPreferences(enabledSlots: selected)
        let conflicting = DiaryPreferences(enabledSlots: [.breakfast, .lunch])
        var initial = initialState()
        initial.prefsPhase = .loaded(original)
        initial.selectedSlots = selected
        let pending = MealSlotSettings.PreferencesReconciliation(
            context: context,
            requested: requested,
            previous: original,
        )
        let outcomes: [(DiaryPreferences, String)] = [
            (original, String(localized: "settings.slots.error.reconciled")),
            (conflicting, String(localized: "settings.slots.error.reconciledChanged")),
        ]
        for (canonical, message) in outcomes {
            let store = makeStore(
                state: initial,
                fetchPreferences: { _ in canonical },
                updatePreferences: { _, _ in throw DiarySettingsServiceError.server("timeout") },
            )
            await store.send(.savePreferences) { $0.prefsSave = .saving }
            await store.receive(.prefsSaveReceived(
                context: context, token: 1, result: .failure(.ambiguous("timeout")),
            )) {
                $0.prefsSave = .reconciling("timeout", pending)
            }
            await store.receive(.prefsReconcileReceived(
                context: context, token: 1, result: .success(canonical),
            )) {
                $0.prefsPhase = .loaded(canonical)
                $0.prefsSave = .failed(message)
            }
            XCTAssertEqual(store.state.selectedSlots, selected, "A loser reconcile must not overwrite the draft")
        }
    }

    private actor Gate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            if isOpen {
                return
            }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    private actor PrefsCapture {
        private var request: DiaryPreferences?
        private var recorded = false
        private var continuation: CheckedContinuation<Void, Never>?

        func record(_ request: DiaryPreferences) {
            self.request = request
            recorded = true
            continuation?.resume()
            continuation = nil
        }

        func wait() async {
            if recorded {
                return
            }
            await withCheckedContinuation { continuation = $0 }
        }

        func snapshot() -> DiaryPreferences? {
            request
        }
    }
}
