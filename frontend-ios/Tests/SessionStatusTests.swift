@testable import CalCo
import XCTest

final class SessionStatusTests: XCTestCase {
    func testSessionStatusPoses() {
        XCTAssertEqual(AuthSessionStatus.restoring.ringoPose, .loading)
        for reason in [SessionUnavailableReason.expired, .signedOut, .notFound] {
            XCTAssertEqual(AuthSessionStatus.unavailable(reason).ringoPose, .signedOut)
        }
    }

    func testRestoreFailurePoses() {
        for failure in [SessionCoordinator.Failure.networkUnavailable, .timedOut] {
            XCTAssertEqual(failure.restorePose, .unreachable, "failure \(failure)")
        }
        let serverErrors: [SessionCoordinator.Failure] = [
            .server(message: "Boom"),
            .server(message: "   "),
            .invalidCredentials,
            .invalidServer,
            .cancelled,
            .unknown,
        ]
        for failure in serverErrors {
            XCTAssertEqual(failure.restorePose, .serverError, "failure \(failure)")
        }
    }
}
