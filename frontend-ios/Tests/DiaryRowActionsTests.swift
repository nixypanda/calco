@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class DiaryRowActionsTests: XCTestCase {
    private func makeStore(
        _ gate: DiaryRowActionTestGate,
        clock: TestClock<Duration> = TestClock(),
    ) -> TestStore<DiaryRowActions.State, DiaryRowActions.Action> {
        TestStore(initialState: DiaryRowActions.State(
            accountID: DiaryRowActionFixture.account,
            generation: DiaryRowActionFixture.generation,
        )) {
            DiaryRowActions()
        } withDependencies: {
            $0.continuousClock = clock
            $0.diaryRowActionsClient = gate.client
        }
    }

    func testSingleFlightStaleCompletionsAndRowIndependence() async {
        let gate = DiaryRowActionTestGate()
        let clock = TestClock()
        let store = makeStore(gate, clock: clock)
        let intent = DiaryRowActionFixture.move()
        let source = intent.logID

        // Single-flight per row: duplicates blocked, failure delegates and
        // never auto-retries.
        await store.send(.move(intent)) {
            $0.inFlight[source] = .init(intent: .move(intent), awaitingApply: false)
        }
        await gate.waitForCalls(1)
        await store.send(.move(intent))
        await store.send(.copy(DiaryRowActionFixture.copy()))
        let firstCallCount = await gate.calls.count
        XCTAssertEqual(firstCallCount, 1)
        await gate.resolve(intent.id, .failure(.requestFailed))
        await store.receive(.completed(intentID: intent.id, logID: source, .failure(.requestFailed))) {
            $0.inFlight = [:]
        }
        await store.receive(\.delegate, .failed(.move(intent)))
        await clock.advance(by: .seconds(30))
        let callCount1 = await gate.calls.count
        XCTAssertEqual(callCount1, 1, "A failure must not auto-retry.")
        XCTAssertTrue(store.state.inFlight.isEmpty)

        // Move success stays busy in awaitingApply until the matching settle;
        // copy success (different row) clears immediately and independently.
        let copy = DiaryRowActionFixture.copy(2)
        let copySource = copy.sourceLogID
        await store.send(.move(intent)) {
            $0.inFlight[source] = .init(intent: .move(intent), awaitingApply: false)
        }
        await store.send(.copy(copy)) {
            $0.inFlight[copySource] = .init(intent: .copy(copy), awaitingApply: false)
        }
        await gate.waitForCalls(3)
        let returned = DiaryRowActionFixture.returned(slot: .lunch)
        await gate.resolve(intent.id, .success(returned))
        await store.receive(.completed(intentID: intent.id, logID: source, .success(returned))) {
            $0.inFlight[source]?.awaitingApply = true
        }
        await store.receive(\.delegate, .moved(returned, intent))
        await store.send(.move(intent))
        await store.send(.copy(copy))
        await store.send(.completed(intentID: intent.id, logID: source, .success(returned)))
        await store.send(.settled(logID: "other-log"))
        XCTAssertEqual(store.state.inFlight[source]?.awaitingApply, true)
        let callCount2 = await gate.calls.count
        XCTAssertEqual(callCount2, 3, "Repeated entries while awaiting apply must stay single-flight.")
        await store.send(.settled(logID: source)) { $0.inFlight[source] = nil }

        // Stale same-session completions (retired intent, wrong logID) are
        // rejected without disturbing the fresh in-flight intent.
        let base = DiaryRowActionFixture.move()
        let fresh = DiaryMoveIntent(
            id: UUID(50), logID: base.logID, date: base.date,
            foodName: base.foodName, toSlot: base.toSlot,
        )
        await store.send(.move(fresh)) {
            $0.inFlight[fresh.logID] = .init(intent: .move(fresh), awaitingApply: false)
        }
        await gate.waitForCalls(4)
        let stale = DiaryRowActionFixture.returned(slot: .lunch)
        await store.send(.completed(intentID: intent.id, logID: source, .success(stale)))
        await store.send(.completed(intentID: fresh.id, logID: "hist-log-004", .success(stale)))
        XCTAssertEqual(store.state.inFlight[fresh.logID]?.intent, .move(fresh))

        let created = DiaryRowActionFixture.created(2)
        await store.send(.settled(logID: copySource))
        XCTAssertEqual(store.state.inFlight[copySource]?.awaitingApply, false)
        await gate.resolve(copy.id, .success(created))
        await store.receive(.completed(intentID: copy.id, logID: copySource, .success(created))) {
            $0.inFlight[copySource] = nil
        }
        await store.receive(\.delegate, .copied(created, copy))
        XCTAssertEqual(store.state.inFlight[fresh.logID]?.awaitingApply, false)
        await store.send(.completed(intentID: copy.id, logID: copySource, .success(created)))

        await gate.resolve(fresh.id, .success(stale))
        await store.receive(.completed(intentID: fresh.id, logID: fresh.logID, .success(stale))) {
            $0.inFlight[fresh.logID]?.awaitingApply = true
        }
        await store.receive(\.delegate, .moved(stale, fresh))
        await store.send(.settled(logID: fresh.logID)) { $0.inFlight[fresh.logID] = nil }
        let cancelledIntents = await gate.cancelled
        XCTAssertTrue(cancelledIntents.isEmpty, "Settling one row must not cancel another source.")
        XCTAssertTrue(store.state.inFlight.isEmpty)
        await store.finish()
    }

    func testExpireIsTerminalForQueuedRequestsAndLateCompletions() async {
        let gate = DiaryRowActionTestGate()
        let store = makeStore(gate)
        let move = DiaryRowActionFixture.move()
        let copy = DiaryRowActionFixture.copy(2)
        let settledMove = DiaryRowActionFixture.move(4, toSlot: .dinner)
        await store.send(.move(move)) {
            $0.inFlight[move.logID] = .init(intent: .move(move), awaitingApply: false)
        }
        await store.send(.copy(copy)) {
            $0.inFlight[copy.sourceLogID] = .init(intent: .copy(copy), awaitingApply: false)
        }
        await store.send(.move(settledMove)) {
            $0.inFlight[settledMove.logID] = .init(intent: .move(settledMove), awaitingApply: false)
        }
        await gate.waitForCalls(3)
        let returned = DiaryRowActionFixture.returned(4, slot: .dinner)
        await gate.resolve(settledMove.id, .success(returned))
        await store.receive(.completed(
            intentID: settledMove.id, logID: settledMove.logID, .success(returned),
        )) {
            $0.inFlight[settledMove.logID]?.awaitingApply = true
        }
        await store.receive(\.delegate, .moved(returned, settledMove))

        await store.send(.expire) {
            $0.isStopped = true
            $0.inFlight = [:]
        }
        await gate.waitForCancellations(2)
        await store.send(.move(move))
        await store.send(.copy(copy))
        await store.send(.completed(intentID: move.id, logID: move.logID, .success(returned)))
        for result in [
            Result<FoodLog, DiaryRowActionsClient.Failure>.success(returned),
            .failure(.sessionExpired), .failure(.requestFailed), .failure(.sessionChanged),
        ] {
            await store.send(.completed(intentID: settledMove.id, logID: settledMove.logID, result))
        }
        await store.send(.settled(logID: settledMove.logID))
        XCTAssertTrue(store.state.inFlight.isEmpty)
        XCTAssertTrue(store.state.isStopped)
        let calls = await gate.calls
        XCTAssertEqual(calls.count, 3, "Queued actions must not start after expiry.")
        await store.finish()

        for failure in [
            DiaryRowActionsClient.Failure.sessionExpired, .requestFailed, .sessionChanged,
        ] {
            let freshGate = DiaryRowActionTestGate()
            let freshStore = makeStore(freshGate)
            let intent = DiaryRowActionFixture.move()
            await freshStore.send(.move(intent)) {
                $0.inFlight[intent.logID] = .init(intent: .move(intent), awaitingApply: false)
            }
            await freshGate.waitForCalls(1)
            await freshGate.resolve(intent.id, .failure(failure))
            await freshStore.receive(.completed(
                intentID: intent.id, logID: intent.logID, .failure(failure),
            )) {
                $0.inFlight = [:]
            }
            switch failure {
            case .sessionExpired:
                await freshStore.receive(\.delegate, .sessionExpired(
                    generation: DiaryRowActionFixture.generation,
                ))
            case .requestFailed:
                await freshStore.receive(\.delegate, .failed(.move(intent)))
            case .sessionChanged:
                break
            }
            await freshStore.finish()
        }
    }
}
