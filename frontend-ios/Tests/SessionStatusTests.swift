@testable import CalCo
import Foundation
import Testing

final class SessionStatusTests {
    @Test func sessionStatusPoses() {
        #expect(AuthSessionStatus.restoring.ringoPose == .loading)
        for reason in [SessionUnavailableReason.expired, .signedOut, .notFound] {
            #expect(AuthSessionStatus.unavailable(reason).ringoPose == .signedOut)
        }
    }

    @Test func restoreFailurePoses() {
        for failure in [SessionCoordinator.Failure.networkUnavailable, .timedOut] {
            #expect(failure.restorePose == .unreachable, "failure \(failure)")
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
            #expect(failure.restorePose == .serverError, "failure \(failure)")
        }
    }
}
