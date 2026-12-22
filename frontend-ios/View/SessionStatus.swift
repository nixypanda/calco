import SwiftUI

enum AuthSessionStatus: Equatable, Sendable {
    case restoring
    case unavailable(SessionUnavailableReason)
}

extension AuthSessionStatus {
    /// Ringo's face for the session screen: loading while restoring, and the
    /// signed-out pose whenever no usable session is available.
    var ringoPose: RingoPose {
        switch self {
        case .restoring: .loading
        case .unavailable: .signedOut
        }
    }
}

struct SessionStatus: View {
    let status: AuthSessionStatus
    var onRetry: (() -> Void)?

    var body: some View {
        Group {
            switch status {
            case .restoring:
                VStack(spacing: Spacing.l) {
                    RingoView(pose: status.ringoPose, size: 120)
                    ProgressView()
                    Text(
                        String(localized: "auth.session.restoring",
                               comment: "Shown while a stored session is being restored"),
                    )
                    .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("auth.session.restoring")

            case let .unavailable(reason):
                VStack(spacing: Spacing.l) {
                    RingoView(pose: status.ringoPose, size: 120)

                    Text(
                        String(localized: "auth.session.unavailable.title",
                               comment: "Title shown when there is no usable session"),
                    )
                    .font(.title2)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.center)

                    Text(message(for: reason))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    if let onRetry {
                        Button(
                            String(localized: "auth.session.signInAgain",
                                   comment: "Button that returns the user to the login screen"),
                            action: onRetry,
                        )
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
                .accessibilityIdentifier("auth.session.unavailable")
            }
        }
        .centeredContentWidth(480)
    }

    private func message(for reason: SessionUnavailableReason) -> String {
        switch reason {
        case .expired:
            String(localized: "auth.session.expired.message",
                   comment: "Explains that the session expired")
        case .signedOut:
            String(localized: "auth.session.signedOut.message",
                   comment: "Explains that the user has been signed out")
        case .notFound:
            String(localized: "auth.session.notFound.message",
                   comment: "Explains that no stored session was found")
        }
    }
}
