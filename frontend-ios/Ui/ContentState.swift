import SwiftUI

struct ContentState: View {
    enum Kind {
        case loading(message: String?)
        case failed(message: String, retry: UiAction?)
        case empty(title: String, message: String?, systemImage: String, action: UiAction?)
    }

    enum Placement {
        /// Centered in the region; the caller keeps the outer frame and padding.
        case region
        /// One leading-aligned `Form`/`List` row. Only for `.loading`.
        case row
    }

    let kind: Kind
    var placement: Placement = .region
    /// Identifier for the message text (loading label or failure message).
    var messageIdentifier: String?

    var body: some View {
        switch kind {
        case let .loading(message):
            loading(message)
        case let .failed(message, retry):
            VStack(spacing: 16) {
                Label {
                    Text(message)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                .accessibilityIdentifier(ifPresent: messageIdentifier)
                if let retry {
                    UiActionButton(action: retry)
                }
            }
            .frame(maxWidth: .infinity)
        case let .empty(title, message, systemImage, action):
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                if let message {
                    Text(message)
                }
            } actions: {
                if let action {
                    UiActionButton(action: action)
                }
            }
        }
    }

    @ViewBuilder
    private func loading(_ message: String?) -> some View {
        switch placement {
        case .region:
            if let message {
                ProgressView(message)
                    .accessibilityIdentifier(ifPresent: messageIdentifier)
            } else {
                ProgressView()
            }
        case .row:
            HStack(spacing: 8) {
                ProgressView()
                if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(ifPresent: messageIdentifier)
                }
            }
        }
    }
}
