@testable import CalCo
import ComposableArchitecture
import XCTest

final class NutritionDetailsTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 12, day: 3)

    func testLoadFailureRetainsTypedPose() async {
        let cases: [(NutritionDetailsServiceError, RingoFailurePose)] = [
            (.networkUnavailable, .unreachable),
            (.server("boom"), .serverError),
            (.invalidResponse, .serverError),
            (.unknown, .serverError),
        ]
        for (error, expected) in cases {
            let store = TestStore(
                initialState: NutritionDetails.State(date: date, today: date, sessionGeneration: 1),
            ) {
                NutritionDetails()
            } withDependencies: {
                $0.nutritionDetailsClient = .init(fetch: { _ in throw error })
                $0.uuid = .incrementing
            }
            await store.send(.load) {
                $0.phase = .loading(requestDate: self.date, requestID: UUID(0))
            }
            await store.receive { action in
                guard case let .reportFailed(_, _, _, pose) = action else { return false }
                return pose == expected
            } assert: {
                $0.failurePose = expected
                $0.phase = .failed(
                    requestDate: self.date,
                    message: nutritionDetailsErrorMessage(error),
                    requestID: UUID(0),
                )
            }
            XCTAssertEqual(store.state.failurePose, expected)
            await store.finish()
        }
    }

    func testUnauthorizedShowsSignedOutSessionState() async {
        let store = TestStore(
            initialState: NutritionDetails.State(date: date, today: date, sessionGeneration: 1),
        ) {
            NutritionDetails()
        } withDependencies: {
            $0.nutritionDetailsClient = .init(fetch: { _ in
                throw NutritionDetailsServiceError.unauthorized
            })
            $0.uuid = .incrementing
        }
        await store.send(.load) {
            $0.phase = .loading(requestDate: self.date, requestID: UUID(0))
        }
        await store.receive { action in
            if case .reportFailed = action {
                true
            } else {
                false
            }
        } assert: {
            $0.phase = .sessionExpired(requestDate: self.date)
        }
        await store.receive(.delegate(.sessionExpired(selectedDate: date, generation: 1)))
        XCTAssertNil(store.state.failurePose)
        XCTAssertTrue(store.state.isSessionExpired)
    }
}
