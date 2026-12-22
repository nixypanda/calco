import SwiftUI

struct UnsupportedAccount: View {
    var onDismiss: (() -> Void)?

    var body: some View {
        VStack(spacing: Spacing.xl) {
            Image(systemName: "lock.circle.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)

            Text(
                String(localized: "auth.unsupported.title",
                       comment: "Title shown when an account with an unknown role tries to sign in"),
            )
            .font(.title2)
            .fontWeight(.semibold)
            .multilineTextAlignment(.center)

            Text(
                String(localized: "auth.unsupported.message",
                       comment: "Explains that this kind of account is not supported in this app"),
            )
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            Button(
                String(localized: "auth.common.ok",
                       comment: "Generic confirmation button label"),
            ) {
                onDismiss?()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("auth.unsupported.ok")
        }
        .padding()
        .centeredContentWidth(480)
    }
}
