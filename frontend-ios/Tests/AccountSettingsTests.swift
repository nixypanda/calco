@testable import CalCo
import ComposableArchitecture
import Dependencies
import XCTest

@MainActor
final class AccountSettingsTests: XCTestCase {
    private let generation: UInt64 = 55
    private let accountID = "acct-5"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func request(_ id: UUID) -> APIKeyRequestContext {
        APIKeyRequestContext(accountID: accountID, generation: generation, requestID: id)
    }

    private var key: APIKey {
        APIKey(id: "key-1", name: "CI", tokenHint: "abcd…wxyz",
               scope: .read, createdAt: "2026-11-01T00:00:00Z")
    }

    private var created: CreatedAPIKey {
        CreatedAPIKey(
            key: APIKey(id: "key-2", name: "New key", tokenHint: "1234…9876",
                        scope: .readWrite, createdAt: "2026-11-26T00:00:00Z"),
            secret: APIKeySecret(value: "super-secret-value"),
        )
    }

    private var state: SettingsApiKeys.State {
        SettingsApiKeys.State(accountID: accountID, generation: generation, now: now)
    }

    private func client(
        keys: [APIKey] = [],
        listError: (any Error & Sendable)? = nil,
        createError: (any Error & Sendable)? = nil,
        revokeError: (any Error & Sendable)? = nil,
        createCalls: LockIsolated<Int>? = nil,
        revokeCalls: LockIsolated<[String]>? = nil,
        copyReceipt: APIKeyClipboardReceipt? = APIKeyClipboardReceipt(changeCount: 9),
        cleared: LockIsolated<[APIKeyClipboardReceipt]>? = nil,
        copyCalls: LockIsolated<[(String, String, UInt64)]>? = nil,
        createGate: AsyncGate? = nil,
        isCurrent: @escaping @Sendable (String, UInt64) -> Bool = { _, _ in true },
    ) -> APIKeyClient {
        let created = created
        return APIKeyClient(
            listKeys: { _ in
                if let listError {
                    throw listError
                }
                return keys
            },
            createKey: { _, _ in
                createCalls?.withValue { $0 += 1 }
                if let createError {
                    throw createError
                }
                if let createGate {
                    await createGate.wait()
                }
                return created
            },
            revokeKey: { id, _ in
                revokeCalls?.withValue { $0.append(id) }
                if let revokeError {
                    throw revokeError
                }
            },
            copySecret: { secret, accountID, generation in
                copyCalls?.withValue { $0.append((secret, accountID, generation)) }
                return copyReceipt
            },
            clearSecret: { receipt in cleared?.withValue { $0.append(receipt) } },
            isCurrentSession: isCurrent,
        )
    }

    func testUncertainCreateMetadataFailureKeepsFormAndRetriesOnlyMetadata() async {
        let createCalls = LockIsolated(0)
        var initial = state
        initial.listPhase = .loaded([key])
        initial.isCreatePresented = true
        initial.draftName = "CI"
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client(
                keys: [self.key],
                listError: APIKeyServiceError.networkUnavailable,
                createError: APIKeyServiceError.networkUnavailable,
                createCalls: createCalls,
            )
            $0.uuid = .incrementing
        }

        await store.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(0)
            $0.hasAttemptedCreate = true
        }
        await store.receive { action in
            guard case let .createFailed(context, error) = action else { return false }
            return context == self.request(UUID(0)) && error == .networkUnavailable
        } assert: {
            $0.activeCreateRequestID = nil
            $0.createState = .uncertain(String(localized: "apiKeys.create.uncertain.message"))
            $0.uncertainMetadataRefreshFailed = false
            $0.listPhase = .refreshing(previous: [self.key])
            $0.activeListRequestID = UUID(1)
            $0.isUncertainRefresh = true
        }
        await store.receive { action in
            guard case let .loadFailed(context, message, unauthorized, _) = action else { return false }
            return context == self.request(UUID(1))
                && message == String(localized: "apiKeys.error.network")
                && unauthorized == false
        } assert: {
            $0.activeListRequestID = nil
            $0.listPhase = .loaded([self.key])
            $0.listNotice = String(localized: "apiKeys.error.network")
            $0.uncertainMetadataRefreshFailed = true
            $0.isUncertainRefresh = false
        }
        XCTAssertEqual(createCalls.value, 1)
        if case .uncertain = store.state.createState {} else {
            XCTFail("An uncertain create must keep its message until explicit dismissal")
        }
    }

    func testCreateValidationTrimsNameAndDefinitiveFailureAllowsRetry() async {
        let createCalls = LockIsolated(0)
        let names = LockIsolated<[String]>([])
        let shouldFail = LockedBool(true)
        let created = created
        var initial = state
        initial.listPhase = .loaded([])
        initial.isCreatePresented = true
        initial.draftName = "   "
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = APIKeyClient(
                listKeys: { _ in [] },
                createKey: { model, _ in
                    createCalls.withValue { $0 += 1 }
                    names.withValue { $0.append(model.name) }
                    if shouldFail.current {
                        throw APIKeyServiceError.rejected("busy")
                    }
                    return created
                },
                revokeKey: { _, _ in },
                copySecret: { _, _, _ in nil },
                clearSecret: { _ in },
                isCurrentSession: { _, _ in true },
            )
            $0.uuid = .incrementing
        }

        await store.send(.submitCreate) {
            $0.hasAttemptedCreate = true
        }
        XCTAssertEqual(createCalls.value, 0)
        await store.send(.draftNameChanged(" CI ")) { $0.draftName = " CI " }
        await store.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(0)
            $0.copyState = .idle
        }
        await store.receive { action in
            guard case let .createFailed(context, error) = action else { return false }
            return context == self.request(UUID(0)) && error == .rejected("busy")
        } assert: {
            $0.activeCreateRequestID = nil
            $0.createState = .failed("busy")
        }
        XCTAssertEqual(createCalls.value, 1)

        shouldFail.current = false
        await store.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(1)
        }
        await store.receive { action in
            guard case let .createReceived(context, received) = action else { return false }
            return context == self.request(UUID(1)) && received == self.created
        } assert: {
            $0.activeCreateRequestID = nil
            $0.createdKey = self.created
            $0.isSecretObscured = false
            $0.copyState = .idle
            $0.createState = .created
            $0.listPhase = .loaded([self.created.key])
            $0.listNotice = nil
        }
        XCTAssertEqual(names.value, ["CI", "CI"])
        XCTAssertTrue(store.state.isSecretRevealed)
        XCTAssertNil(store.state.clipboardReceipt)
    }

    func testDoubleTapCreateSendsOneRequest() async {
        let createCalls = LockIsolated(0)
        let gate = AsyncGate()
        var initial = state
        initial.isCreatePresented = true
        initial.draftName = "CI"
        initial.listPhase = .loaded([key])
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client(keys: [self.key], createCalls: createCalls, createGate: gate)
            $0.uuid = .incrementing
        }

        await store.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(0)
            $0.hasAttemptedCreate = true
        }
        await store.send(.submitCreate)
        await gate.open()
        await store.receive { action in
            guard case let .createReceived(context, created) = action else { return false }
            return context == self.request(UUID(0)) && created == self.created
        } assert: {
            $0.activeCreateRequestID = nil
            $0.createState = .created
            $0.createdKey = self.created
            $0.isSecretObscured = false
            $0.copyState = .idle
            $0.listPhase = .loaded([self.created.key, self.key])
            $0.listNotice = nil
        }
        XCTAssertEqual(createCalls.value, 1)
    }

    func testCreateCompletingInactiveStartsObscuredUntilRevealed() async {
        var initial = state
        initial.listPhase = .loaded([])
        initial.isCreatePresented = true
        initial.draftName = "CI"
        initial.isSceneActive = false
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client()
            $0.uuid = .incrementing
        }

        await store.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(0)
            $0.hasAttemptedCreate = true
        }
        await store.receive { action in
            guard case let .createReceived(context, created) = action else { return false }
            return context == self.request(UUID(0)) && created == self.created
        } assert: {
            $0.activeCreateRequestID = nil
            $0.createdKey = self.created
            $0.isSecretObscured = true
            $0.copyState = .idle
            $0.createState = .created
            $0.listPhase = .loaded([self.created.key])
            $0.listNotice = nil
        }
        await store.send(.revealSecret)
        XCTAssertTrue(store.state.isSecretObscured)
        XCTAssertFalse(store.state.canCopySecret)

        await store.send(.scenePhaseChanged(isActive: true)) {
            $0.isSceneActive = true
        }
        await store.send(.revealSecret) {
            $0.isSecretObscured = false
            $0.copyState = .idle
        }
        XCTAssertTrue(store.state.isSecretRevealed)
    }

    func testCopySecretCarriesFullSecretAndCurrentSession() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 11)
        let copyCalls = LockIsolated<[(String, String, UInt64)]>([])
        var initial = state
        initial.listPhase = .loaded([])
        initial.createdKey = created
        initial.createState = .created
        let copiedStore = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client(copyReceipt: receipt, copyCalls: copyCalls)
        }
        await copiedStore.send(.copySecret) {
            $0.clipboardReceipt = receipt
            $0.copyState = .copied
        }
        let recorded = copyCalls.value
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.0, created.secret.value)
        XCTAssertEqual(recorded.first?.1, accountID)
        XCTAssertEqual(recorded.first?.2, generation)
    }

    func testStaleAndFormerSessionSecretsAreDropped() async {
        let gate = AsyncGate()
        var initial = state
        initial.listPhase = .loaded([])
        initial.isCreatePresented = true
        initial.draftName = "CI"
        let staleStore = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client(createGate: gate)
            $0.uuid = .incrementing
        }
        await staleStore.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(0)
            $0.hasAttemptedCreate = true
        }
        let oldAccountContext = APIKeyRequestContext(
            accountID: "acct-6", generation: generation, requestID: UUID(0),
        )
        await staleStore.send(.createReceived(context: oldAccountContext, created: created))
        XCTAssertNil(staleStore.state.createdKey)
        XCTAssertEqual(staleStore.state.createState, .submitting)

        await gate.open()
        await staleStore.receive { action in
            guard case let .createReceived(context, received) = action else { return false }
            return context == self.request(UUID(0)) && received == self.created
        } assert: {
            $0.activeCreateRequestID = nil
            $0.createdKey = self.created
            $0.isSecretObscured = false
            $0.copyState = .idle
            $0.createState = .created
            $0.listPhase = .loaded([self.created.key])
            $0.listNotice = nil
        }

        let current = LockedBool(true)
        let formerGate = AsyncGate()
        let formerStore = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client(
                createGate: formerGate, isCurrent: { _, _ in current.current },
            )
            $0.uuid = .incrementing
        }
        await formerStore.send(.submitCreate) {
            $0.createState = .submitting
            $0.activeCreateRequestID = UUID(0)
            $0.hasAttemptedCreate = true
        }
        current.current = false
        await formerGate.open()
        await formerStore.finish()
        XCTAssertNil(formerStore.state.createdKey)
        XCTAssertEqual(formerStore.state.createState, .submitting)
    }

    func testRevokeRequiresConfirmationAndFailureKeepsKey() async {
        let revokeCalls = LockIsolated<[String]>([])
        let shouldFail = LockedBool(true)
        var initial = state
        initial.listPhase = .loaded([key])
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = APIKeyClient(
                listKeys: { _ in [self.key] },
                createKey: { _, _ in throw APIKeyServiceError.rejected("unused") },
                revokeKey: { id, _ in
                    revokeCalls.withValue { $0.append(id) }
                    if shouldFail.current {
                        throw APIKeyServiceError.server("busy")
                    }
                },
                copySecret: { _, _, _ in nil },
                clearSecret: { _ in },
                isCurrentSession: { _, _ in true },
            )
            $0.uuid = .incrementing
        }

        await store.send(.requestRevoke(key)) { $0.revokeTarget = self.key }
        await store.send(.cancelRevoke) {
            $0.revokeTarget = nil
            $0.revokeState = .idle
        }
        XCTAssertTrue(revokeCalls.value.isEmpty)

        await store.send(.requestRevoke(key)) { $0.revokeTarget = self.key }
        await store.send(.confirmRevoke) {
            $0.revokingKeyID = self.key.id
            $0.revokeState = .revoking
            $0.revokeTarget = nil
            $0.activeRevokeRequestID = UUID(0)
        }
        await store.receive { action in
            guard case let .revokeFailed(context, error) = action else { return false }
            return context == self.request(UUID(0)) && error == .server("busy")
        } assert: {
            $0.activeRevokeRequestID = nil
            $0.revokingKeyID = nil
            $0.revokeState = .failed(String(localized: "apiKeys.error.server"))
        }
        XCTAssertEqual(store.state.keys, [key])

        shouldFail.current = false
        await store.send(.requestRevoke(key)) {
            $0.revokeTarget = self.key
            $0.revokeState = .idle
        }
        await store.send(.confirmRevoke) {
            $0.revokingKeyID = self.key.id
            $0.revokeState = .revoking
            $0.revokeTarget = nil
            $0.activeRevokeRequestID = UUID(1)
        }
        await store.receive { action in
            guard case let .revokeReceived(context, id) = action else { return false }
            return context == self.request(UUID(1)) && id == self.key.id
        } assert: {
            $0.listPhase = .loaded([])
            $0.listNotice = nil
            $0.revokingKeyID = nil
            $0.revokeState = .idle
            $0.activeRevokeRequestID = nil
        }
        XCTAssertEqual(revokeCalls.value, ["key-1", "key-1"])
    }

    func testSignOutClearsReceiptAndSessionScopedState() async {
        let receipt = APIKeyClipboardReceipt(changeCount: 9)
        let cleared = LockIsolated<[APIKeyClipboardReceipt]>([])
        var initial = state
        initial.listPhase = .loaded([key])
        initial.createdKey = created
        initial.clipboardReceipt = receipt
        initial.copyState = .copied
        initial.isCreatePresented = true
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = client(cleared: cleared)
        }

        await store.send(.signOut) { $0 = self.state }
        XCTAssertEqual(cleared.value, [receipt])
    }

    func testLoadRefreshAndStaleListResultsRespectSession() async {
        let gate = AsyncGate()
        let current = LockedBool(true)
        let calls = LockIsolated(0)
        let missing = APIKey(
            id: "gone", name: "Gone", tokenHint: "abcd",
            scope: .read, createdAt: "2026-11-01T00:00:00Z",
        )
        var initial = state
        initial.listNotice = "stale notice"
        initial.isUncertainRefresh = true
        initial.uncertainMetadataRefreshFailed = true
        initial.revokeTarget = missing
        let store = TestStore(initialState: initial) {
            SettingsApiKeys()
        } withDependencies: {
            $0.apiKeyClient = APIKeyClient(
                listKeys: { _ in
                    calls.withValue { $0 += 1 }
                    await gate.wait()
                    return [self.key]
                },
                createKey: { _, _ in throw APIKeyServiceError.rejected("unused") },
                revokeKey: { _, _ in },
                copySecret: { _, _, _ in nil },
                clearSecret: { _ in },
                isCurrentSession: { _, _ in current.current },
            )
            $0.uuid = .incrementing
        }

        await store.send(.load) {
            $0.listPhase = .loading
            $0.activeListRequestID = UUID(0)
        }
        await store.send(.keysReceived(context: request(UUID(9)), keys: []))
        XCTAssertEqual(store.state.revokeTarget, missing, "A stale list result must not touch state")

        await gate.open()
        await store.receive { action in
            guard case let .keysReceived(context, keys) = action else { return false }
            return context == self.request(UUID(0)) && keys == [self.key]
        } assert: {
            $0.listPhase = .loaded([self.key])
            $0.listNotice = nil
            $0.isUncertainRefresh = false
            $0.uncertainMetadataRefreshFailed = false
            $0.activeListRequestID = nil
            $0.revokeTarget = nil
        }
        XCTAssertNil(store.state.revokeTarget, "A key missing from the authoritative list clears its revoke target")

        await store.send(.refresh) {
            $0.listPhase = .refreshing(previous: [self.key])
            $0.activeListRequestID = UUID(1)
        }
        await store.receive { action in
            guard case let .keysReceived(context, keys) = action else { return false }
            return context == self.request(UUID(1)) && keys == [self.key]
        } assert: {
            $0.listPhase = .loaded([self.key])
            $0.activeListRequestID = nil
        }
        XCTAssertEqual(calls.value, 2)

        current.current = false
        await store.send(.load) {
            $0.listPhase = .refreshing(previous: [self.key])
            $0.activeListRequestID = UUID(2)
        }
        await store.finish()
        XCTAssertEqual(calls.value, 3)
        XCTAssertEqual(store.state.listPhase, .refreshing(previous: [key]))
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) {
        self.value = value
    }

    var current: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Deterministic in-flight gate: holds an effect open without sleeps so a
/// second tap / session change can occur while the request is pending.
private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}
