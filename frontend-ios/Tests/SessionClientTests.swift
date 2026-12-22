@testable import CalCo
import Foundation
import Testing

@MainActor
final class SessionClientTests {
    private let baseURL = URL(string: "https://calco.example.com")!

    private func makeSession(service: FakeSessionService = FakeSessionService()) -> SessionCoordinator {
        SessionCoordinator(
            service: service,
            cookieBaseURL: baseURL,
            cookieClearer: RecordingCookieClearer(),
        )
    }

    /// Collects `count` snapshots while `operation` runs. Waits for the initial
    /// event before starting so operation effects cannot race the subscription.
    private func record(
        _ client: SessionClient,
        count: Int,
        while operation: @escaping @MainActor () async -> Void,
    ) async -> [SessionSnapshot] {
        let stream = await client.events()
        let (readyStream, ready) = AsyncStream<Void>.makeStream()
        let collector = Task { @MainActor in
            var values: [SessionSnapshot] = []
            var iterator = stream.makeAsyncIterator()
            guard let first = await iterator.next() else {
                ready.finish()
                return values
            }
            values.append(first)
            ready.yield()
            ready.finish()
            while values.count < count, let next = await iterator.next() {
                values.append(next)
            }
            return values
        }
        var readyIterator = readyStream.makeAsyncIterator()
        _ = await readyIterator.next()
        await operation()
        return await collector.value
    }

    @Test(arguments: [(IdentityRole.user, true), (.admin, true), (.other, false)])
    func onlyUnknownRolesAreRejected(role: IdentityRole, isSupported: Bool) async {
        let session = makeSession(service: FakeSessionService(session: LoginSession(
            identity: AuthIdentity(id: "identity-1", username: "sam", role: role),
            profile: AuthProfile(id: "profile-1", displayName: "Sam"),
        )))

        for phase in await [session.restore(), signInPhase(session)] {
            switch phase {
            case .signedIn: #expect(isSupported)
            case .unsupportedAccount: #expect(!isSupported)
            default: Issue.record("Unexpected phase \(phase)")
            }
        }
    }

    private func signInPhase(_ session: SessionCoordinator) async -> SessionCoordinator.Phase {
        _ = await session.signIn(username: "sam", password: "secret")
        return session.phase
    }

    @Test func eventStreamTracksRestoresAndSignOutGenerations() async {
        let client = SessionClient.live(session: makeSession())

        let collected = await record(client, count: 6) {
            let first = await client.restore()
            let second = await client.restore()
            let signedOut = await client.signOut()
            #expect(first == .signedOut(.signedOut))
            #expect(second == .signedOut(.signedOut))
            #expect(signedOut == .completed)
        }

        #expect(collected.map(\.phase) == [
            .idle,
            .restoring,
            .signedOut(.signedOut),
            .restoring,
            .signedOut(.signedOut),
            .signedOut(.signedOut),
        ])
        #expect(collected.map(\.generation) == [0, 1, 1, 2, 2, 3])
        let snapshot = await client.snapshot()
        #expect(snapshot.generation == 3)
        #expect(snapshot.phase == .signedOut(.signedOut))
    }

    @Test func cancelledConsumerDoesNotBlockLaterRestoresOrStreams() async {
        let client = SessionClient.live(session: makeSession())

        let firstStream = await client.events()
        let (firstReadyStream, firstReady) = AsyncStream<Void>.makeStream()
        let firstConsumer = Task { @MainActor in
            var iterator = firstStream.makeAsyncIterator()
            guard await iterator.next() != nil else {
                firstReady.finish()
                return
            }
            firstReady.yield()
            firstReady.finish()
            _ = await iterator.next()
        }
        var firstReadyIterator = firstReadyStream.makeAsyncIterator()
        _ = await firstReadyIterator.next()
        firstConsumer.cancel()
        await firstConsumer.value

        let collected = await record(client, count: 3) {
            let phase = await client.restore()
            #expect(phase == .signedOut(.signedOut))
        }
        #expect(collected.map(\.phase) == [.idle, .restoring, .signedOut(.signedOut)])
    }

    @Test func startIsGuardedAcrossClientsSharingSameCoordinator() async {
        let service = ControllableSessionService()
        let coordinator = SessionCoordinator(
            service: service,
            cookieBaseURL: baseURL,
            cookieClearer: RecordingCookieClearer(),
        )
        let clientA = SessionClient.live(session: coordinator)
        let clientB = SessionClient.live(session: coordinator)

        let firstStart = Task { @MainActor in
            await clientA.start()
        }
        await service.waitUntilRestoreStarted()

        let secondStartPhase = await clientB.start()
        #expect(secondStartPhase == .restoring)
        let pendingCalls = await service.restoreCallCount()
        #expect(pendingCalls == 1)

        await service.releaseRestore(.unauthenticated(.signedOut))
        let firstStartPhase = await firstStart.value
        #expect(firstStartPhase == .signedOut(.signedOut))

        let secondStartAfterCompletion = await clientB.start()
        #expect(secondStartAfterCompletion == .signedOut(.signedOut))
        let completedCalls = await service.restoreCallCount()
        #expect(completedCalls == 1)
        let snapshot = await clientA.snapshot()
        #expect(snapshot.generation == 1)
        #expect(snapshot.phase == .signedOut(.signedOut))
    }

    private actor ControllableSessionService: SessionServicing {
        private var restoreCalls = 0
        private var restoreStarted: CheckedContinuation<Void, Never>?
        private var restoreGate: CheckedContinuation<SessionRestoreOutcome, Never>?

        nonisolated func updateBaseURL(_: URL) {}

        func restoreCallCount() -> Int {
            restoreCalls
        }

        func waitUntilRestoreStarted() async {
            if restoreCalls > 0 {
                return
            }
            await withCheckedContinuation { restoreStarted = $0 }
        }

        func releaseRestore(_ outcome: SessionRestoreOutcome) {
            restoreGate?.resume(returning: outcome)
            restoreGate = nil
        }

        func restoreSession() async throws -> SessionRestoreOutcome {
            restoreCalls += 1
            if let restoreStarted {
                restoreStarted.resume()
                self.restoreStarted = nil
            }
            return await withCheckedContinuation { restoreGate = $0 }
        }

        func login(username _: String, password _: String) async throws -> LoginSession {
            throw CalCoAPIError.unauthorized(nil)
        }

        func logout(sessionCookies _: [HTTPCookie]) async throws {}
    }

    private final class FakeSessionService: SessionServicing, @unchecked Sendable {
        private let session: LoginSession?

        init(session: LoginSession? = nil) {
            self.session = session
        }

        func updateBaseURL(_: URL) {}

        func restoreSession() async throws -> SessionRestoreOutcome {
            session.map { .authenticated($0) } ?? .unauthenticated(.signedOut)
        }

        func login(username _: String, password _: String) async throws -> LoginSession {
            guard let session else { throw CalCoAPIError.unauthorized(nil) }
            return session
        }

        func logout(sessionCookies _: [HTTPCookie]) async throws {}
    }

    private final class RecordingCookieClearer: SessionCookieClearing, @unchecked Sendable {
        func sessionCookies(for _: URL) -> [HTTPCookie] {
            []
        }

        func clearCookies(for _: URL) {}
    }
}
