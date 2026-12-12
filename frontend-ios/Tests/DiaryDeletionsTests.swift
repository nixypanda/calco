@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryDeletionsTests: XCTestCase {
    private typealias Fixture = DiaryDeleteTestFixture

    private func store(
        _ gate: DiaryDeleteTestGate, clock: TestClock<Duration> = TestClock(),
    ) -> TestStore<DiaryDeletions.State, DiaryDeletions.Action> {
        TestStore(initialState: DiaryDeletions.State(accountID: Fixture.account, generation: Fixture.generation)) {
            DiaryDeletions()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.logUndoClient = gate.client
            $0.continuousClock = clock
        }
    }

    func testDeleteNowStartsImmediatelyAndSuccessAwaitsApplication() async {
        let gate = DiaryDeleteTestGate()
        let store = store(gate)
        let intent = Fixture.intent()

        await store.send(.deleteNow(intent)) {
            $0.records = [.init(id: UUID(0), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(1)
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.context, LogUndoClient.RequestContext(
            accountID: Fixture.account, generation: Fixture.generation, ownerID: UUID(0),
        ))
        XCTAssertEqual(calls.first?.logID, intent.logID)
        XCTAssertEqual(calls.first?.date, intent.date)

        // Same-log single flight while the request is held.
        await store.send(.deleteNow(intent))
        let heldCalls = await gate.calls.count
        XCTAssertEqual(heldCalls, 1)

        await gate.resolve(UUID(0), .success(.deleted))
        await store.receive(.completed(UUID(0), .success(.deleted))) {
            $0.records[0].phase = .awaitingApply
        }
        await store.receive(\.delegate, .committed(id: UUID(0), intent: intent))
        await store.send(.settled(UUID(0))) { $0.records = [] }
        await store.finish()
    }

    func testDeleteNowFailureDelegatesCapturedIntentAndExplicitRetryStartsFreshRequest() async {
        let gate = DiaryDeleteTestGate()
        let clock = TestClock()
        let store = store(gate, clock: clock)
        let intent = Fixture.intent()

        await store.send(.deleteNow(intent)) {
            $0.records = [.init(id: UUID(0), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(1)
        await gate.resolve(UUID(0), .failure(.requestFailed))
        await store.receive(.completed(UUID(0), .failure(.requestFailed))) { $0.records = [] }
        await store.receive(\.delegate, .failed(intent))

        await clock.advance(by: .seconds(30))
        let callsAfterFailure = await gate.calls.count
        XCTAssertEqual(callsAfterFailure, 1, "A failure must not auto-retry.")

        await store.send(.deleteNow(intent)) {
            $0.records = [.init(id: UUID(1), intent: intent, phase: .committing)]
        }
        await gate.waitForCalls(2)
        // A stale completion for the retired request does not complete the fresh one.
        await store.send(.completed(UUID(0), .success(.deleted)))
        await gate.resolve(UUID(1), .success(.deleted))
        await store.receive(.completed(UUID(1), .success(.deleted))) {
            $0.records[0].phase = .awaitingApply
        }
        await store.receive(\.delegate, .committed(id: UUID(1), intent: intent))
        await store.send(.settled(UUID(1))) { $0.records = [] }
        await store.finish()
    }

    func testExpireIsTerminalForImmediateDeletesAndLateCompletions() async {
        let gate = DiaryDeleteTestGate()
        let store = store(gate)
        for index in 0 ..< 3 {
            let intent = Fixture.intent(index)
            await store.send(.deleteNow(intent)) {
                $0.records.append(.init(id: UUID(index), intent: intent, phase: .committing))
            }
        }
        await gate.waitForCalls(3)
        await store.send(.expire) { $0.isStopped = true; $0.records = [] }
        await gate.waitForCancellations(3)

        await store.send(.deleteNow(Fixture.intent(3)))
        await store.send(.completed(UUID(0), .success(.deleted)))
        await store.send(.settled(UUID(0)))
        XCTAssertTrue(store.state.records.isEmpty)
        XCTAssertTrue(store.state.isStopped)
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 3)
        await store.finish()

        for failure in [LogUndoClient.Failure.sessionChanged, .sessionExpired] {
            let freshGate = DiaryDeleteTestGate()
            let fresh = self.store(freshGate)
            await fresh.send(.deleteNow(Fixture.intent())) {
                $0.records = [.init(id: UUID(0), intent: Fixture.intent(), phase: .committing)]
            }
            await freshGate.waitForCalls(1)
            await freshGate.resolve(UUID(0), .failure(failure))
            await fresh.receive(.completed(UUID(0), .failure(failure))) { $0.records = [] }
            if failure == .sessionExpired {
                await fresh.receive(\.delegate, .sessionExpired(generation: Fixture.generation))
            }
            await fresh.finish()
        }
    }
}
