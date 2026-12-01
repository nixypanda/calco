@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class SettingsTabTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 11, day: 19)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore() -> TestStore<SettingsTab.State, SettingsTab.Action> {
        TestStore(
            initialState: SettingsTab.State(
                sessionGeneration: 7,
                accountID: "acct-1",
                today: today,
                settingsID: UUID(0),
            ),
        ) {
            SettingsTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
        }
    }

    func testOpeningAccountSettingsAndPoppingClearsOwnedClipboardReceipt() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 9)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        let childID: StackElementID = 0
        let store = TestStore(
            initialState: SettingsTab.State(
                sessionGeneration: 7,
                accountID: "acct-1",
                today: today,
                settingsID: UUID(0),
            ),
        ) {
            SettingsTab()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.date = .constant(Date(timeIntervalSince1970: 1_800_000_000))
            $0.apiKeyClient = APIKeyClient(
                listKeys: { _ in [] },
                createKey: { _, _ in throw CancellationError() },
                revokeKey: { _, _ in },
                copySecret: { _, _, _ in nil },
                clearSecret: { clearedReceipt in
                    cleared.withValue { $0.append(clearedReceipt) }
                },
                isCurrentSession: { _, _ in true },
            )
        }
        await store.send(.settings(.delegate(.openAccountSettings(settingsID: UUID(0))))) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(
                accountID: "acct-1",
                generation: 7,
                now: self.now,
            )))
        }
        await store.send(.path(.popFrom(id: childID))) {
            $0.path[id: childID] = nil
        }
        var accountState = SettingsApiKeys.State(accountID: "acct-1", generation: 7, now: now)
        accountState.clipboardReceipt = receipt
        await store.send(.path(.push(id: 1, state: .accountSettings(accountState)))) {
            $0.path[id: 1] = .accountSettings(accountState)
        }
        let receiptChildID: StackElementID = 1
        XCTAssertEqual(store.state.apiKeysClipboardReceipt, receipt)
        await store.send(.path(.popFrom(id: receiptChildID))) {
            $0.path[id: receiptChildID] = nil
        }
        XCTAssertEqual(cleared.value, [receipt])
        XCTAssertNil(store.state.apiKeysClipboardReceipt)
    }

    func testSettingsTodayChangeIsForwardedToChild() async {
        let store = makeStore()
        let nextDay = today.addingDays(1)
        await store.send(.todayChanged(nextDay))
        await store.receive(\.settings, .todayChanged(nextDay)) {
            $0.settings.today = nextDay
        }
    }

    func testGoalAndPreferencesSaveDelegateForWriteback() async {
        let store = makeStore()
        let targets = DiaryGoalTargets(calorieTarget: 2100, proteinTargetG: 140, carbsTargetG: 220, fatTargetG: 75)
        let effectiveDate = today.addingDays(1)
        let prefs = DiaryPrefs(enabledSlots: [.breakfast, .dinner])
        await store.send(.settings(.delegate(.goalSaved(
            settingsID: UUID(0),
            generation: 7,
            targets: targets,
            effectiveDate: effectiveDate,
        ))))
        await store.receive(\.delegate, .goalSaved(targets: targets, effectiveDate: effectiveDate))
        await store.send(.settings(.delegate(.preferencesSaved(
            settingsID: UUID(0),
            generation: 7,
            prefs: prefs,
        ))))
        await store.receive(\.delegate, .preferencesSaved(prefs))
    }

    func testAccountSettingsExpiryBubblesToSettingsTabDelegate() async {
        let store = makeStore()
        await store.send(.settings(.delegate(.openAccountSettings(settingsID: UUID(0))))) {
            $0.path.append(.accountSettings(SettingsApiKeys.State(
                accountID: "acct-1",
                generation: 7,
                now: self.now,
            )))
        }
        let id: StackElementID = 0
        await store.send(.path(.element(
            id: id,
            action: .accountSettings(.delegate(.sessionExpired(generation: 7))),
        )))
        await store.receive(\.delegate, .sessionExpired)
    }
}
