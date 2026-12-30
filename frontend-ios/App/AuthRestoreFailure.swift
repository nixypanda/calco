import CalCoCore
import SwiftUI

struct AuthRestoreFailure: View {
    @Environment(AppCore.self) private var core
    let problem: Problem

    var body: some View {
        VStack(spacing: Spacing.l) {
            RingoView(pose: problem.pose.ringo, size: 120)

            Text(
                String(localized: "auth.session.restoreFailed.title",
                       comment: "Title shown when a stored session could not be restored"),
            )
            .font(.title2)
            .fontWeight(.semibold)
            .multilineTextAlignment(.center)

            Text(problem.message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(
                String(localized: "auth.session.retry",
                       comment: "Retries restoring the session after a transport failure"),
            ) {
                core.send(.retry)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("auth.session.retry")

            Button(
                String(localized: "auth.session.changeServer",
                       comment: "Returns to login from a failed restore so the server can be changed"),
            ) {
                core.send(.changeServer)
            }
            .accessibilityIdentifier("auth.session.changeServer")
        }
        .padding()
        .centeredContentWidth(480)
        .accessibilityIdentifier("auth.session.restoreFailed")
    }
}
