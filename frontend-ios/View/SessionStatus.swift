import SwiftUI

/// Shown while a stored session is being restored.
struct SessionStatus: View {
    var body: some View {
        VStack(spacing: Spacing.l) {
            RingoView(pose: .loading, size: 120)
            ProgressView()
            Text(String(localized: "auth.session.restoring"))
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("auth.session.restoring")
        .centeredContentWidth(480)
    }
}
