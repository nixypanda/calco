import SwiftUI

extension SessionCoordinator.Failure {
    /// Ringo's face for a failed restore: transport failures are unreachable,
    /// and every other failure (including a server message) is a server error.
    var restorePose: RingoPose {
        switch self {
        case .networkUnavailable, .timedOut: .unreachable
        case .invalidCredentials, .invalidServer, .cancelled, .unknown, .server: .serverError
        }
    }
}

struct AuthRestoreFailure: View {
    let failure: SessionCoordinator.Failure
    let onRetry: () -> Void
    let onReturnToLogin: () -> Void

    var body: some View {
        VStack(spacing: Spacing.l) {
            RingoView(pose: failure.restorePose, size: 120)

            Text(
                String(localized: "auth.session.restoreFailed.title",
                       comment: "Title shown when a stored session could not be restored"),
            )
            .font(.title2)
            .fontWeight(.semibold)
            .multilineTextAlignment(.center)

            Text(restoreFailureMessage(failure))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(
                String(localized: "auth.session.retry",
                       comment: "Retries restoring the session after a transport failure"),
            ) {
                onRetry()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("auth.session.retry")

            Button(
                String(localized: "auth.session.changeServer",
                       comment: "Returns to login from a failed restore so the server can be changed"),
            ) {
                onReturnToLogin()
            }
            .accessibilityIdentifier("auth.session.changeServer")
        }
        .padding()
        .centeredContentWidth(480)
        .accessibilityIdentifier("auth.session.restoreFailed")
    }

    private func restoreFailureMessage(
        _ failure: SessionCoordinator.Failure,
    ) -> String {
        switch failure {
        case .networkUnavailable, .timedOut:
            return String(localized: "auth.session.restoreFailed.message",
                          comment: "Explains that session restore failed while offline")
        case let .server(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? String(localized: "auth.session.restoreFailed.message",
                         comment: "Explains that session restore failed")
                : trimmed
        case .invalidCredentials, .invalidServer, .cancelled, .unknown:
            return String(localized: "auth.session.restoreFailed.message",
                          comment: "Explains that session restore failed")
        }
    }
}
