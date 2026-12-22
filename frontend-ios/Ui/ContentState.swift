import SwiftUI

struct ContentState: View {
    enum Kind {
        case loading(message: String?)
        case failed(
            message: String,
            retry: UiAction?,
            mascot: RingoPose? = nil,
            title: String? = nil,
        )
        case empty(
            title: String,
            message: String?,
            systemImage: String,
            action: UiAction?,
            mascot: RingoPose? = nil,
        )
    }

    enum Placement {
        /// Centered in the region; the caller keeps the outer frame and padding.
        case region
        /// One leading-aligned `Form`/`List` row. Only for `.loading`.
        case row
    }

    let kind: Kind
    var placement: Placement = .region
    /// Identifier for the state's primary text: the loading label, the
    /// failure message, or an empty state's description (its title when
    /// there is no description).
    var messageIdentifier: String?

    var body: some View {
        switch kind {
        case let .loading(message):
            loading(message)
        case let .failed(message, retry, _, title):
            failed(message: message, retry: retry, title: title)
        case let .empty(title, message, systemImage, action, _):
            empty(title: title, message: message, systemImage: systemImage, action: action)
        }
    }

    private func failed(message: String, retry: UiAction?, title: String?) -> some View {
        VStack(spacing: Spacing.l) {
            if case let .mascot(pose)? = artwork {
                RingoView(pose: pose, size: 120)
            }
            if let title {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if artwork == .warning {
                Label {
                    messageText(message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(warningIconColor)
                }
            } else {
                messageText(message)
            }
            if let retry {
                UiActionButton(action: retry)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func empty(
        title: String,
        message: String?,
        systemImage: String,
        action: UiAction?,
    ) -> some View {
        if case let .mascot(pose)? = artwork {
            VStack(spacing: Spacing.m) {
                RingoView(pose: pose, size: 120)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(ifPresent: identifierTarget == .title ? messageIdentifier : nil)
                if let message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(ifPresent: identifierTarget == .description ? messageIdentifier : nil)
                }
                if let action {
                    UiActionButton(action: action)
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
                    .accessibilityIdentifier(ifPresent: identifierTarget == .title ? messageIdentifier : nil)
            } description: {
                if let message {
                    Text(message)
                        .accessibilityIdentifier(ifPresent: identifierTarget == .description ? messageIdentifier : nil)
                }
            } actions: {
                if let action {
                    UiActionButton(action: action)
                }
            }
        }
    }

    private func messageText(_ message: String) -> some View {
        Text(message)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(ifPresent: identifierTarget == .message ? messageIdentifier : nil)
    }

    @ViewBuilder
    private func loading(_ message: String?) -> some View {
        switch placement {
        case .region:
            if let message {
                ProgressView(message)
                    .accessibilityIdentifier(ifPresent: identifierTarget == .message ? messageIdentifier : nil)
            } else {
                ProgressView()
            }
        case .row:
            HStack(spacing: Spacing.s) {
                ProgressView()
                if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(ifPresent: identifierTarget == .message ? messageIdentifier : nil)
                }
            }
        }
    }
}

// MARK: - Testable seams

/// The rendering helpers above read these seams directly, so a regression in
/// placement or identifier routing fails the unit tests below.
extension ContentState.Kind {
    /// The mascot the caller asked for. Placement decides whether it is drawn.
    var mascot: RingoPose? {
        switch self {
        case .loading: nil
        case let .failed(_, _, mascot, _): mascot
        case let .empty(_, _, _, _, mascot): mascot
        }
    }

    /// The optional headline shown above a failure message.
    var title: String? {
        switch self {
        case let .failed(_, _, _, title): title
        case .loading, .empty: nil
        }
    }
}

extension ContentState {
    /// Artwork drawn above the copy.
    enum Artwork: Equatable {
        case warning
        case unavailable
        case mascot(RingoPose)
    }

    /// The mascot replaces the standard artwork only in `.region` placement;
    /// `.row` stays compact (spinner/text, or the plain warning label).
    var artwork: Artwork? {
        switch kind {
        case .loading:
            nil
        case .failed:
            if placement == .region, let mascot = kind.mascot {
                .mascot(mascot)
            } else {
                .warning
            }
        case .empty:
            if placement == .region, let mascot = kind.mascot {
                .mascot(mascot)
            } else {
                .unavailable
            }
        }
    }

    /// The warning artwork's icon colour (design-spec §1 `dangerFg`).
    var warningIconColor: Color {
        Color("DangerFg")
    }

    /// The text node that carries `messageIdentifier`.
    enum IdentifierTarget: Equatable {
        case message
        case title
        case description
    }

    /// Loading and failure identifiers stay on the message; an empty state has
    /// no message of its own, so the identifier follows the description, or the
    /// title when there is no description.
    var identifierTarget: IdentifierTarget? {
        guard messageIdentifier != nil else { return nil }
        switch kind {
        case .loading, .failed:
            return .message
        case let .empty(_, message, _, _, _):
            return message == nil ? .title : .description
        }
    }
}
