import CalCoCore
import SwiftUI

extension ErrorPose {
    var ringo: RingoPose {
        switch self {
        case .unreachable: .unreachable
        case .rateLimited: .rateLimited
        case .serverError: .serverError
        case .notFound: .notFound
        case .forbidden: .forbidden
        case .maintenance: .maintenance
        }
    }
}

/// A failed load: Ringo's face and headline over the message and retry.
struct LoadFailure: View {
    @Environment(AppCore.self) private var core
    let problem: Problem
    var identifier: String?
    var retryIdentifier: String?
    /// Loads the page's data again unless something else failed.
    var retry: (() -> Void)?

    var body: some View {
        ContentState(
            kind: .failed(
                message: problem.message,
                retry: UiAction(String(localized: "diary.common.retry"), identifier: retryIdentifier) {
                    if let retry {
                        retry()
                    } else {
                        core.send(.retry)
                    }
                },
                mascot: problem.pose.ringo,
                title: problem.title,
            ),
            messageIdentifier: identifier,
        )
        .padding(.vertical, Spacing.s)
    }
}

/// Loading and failure as rows of a list or form, and its sections once there is something to show.
struct LoadedSections<Content: View>: View {
    let status: Status
    /// `"\(identifier).loading"`, `.error` and `.retry` name the states.
    let identifier: String
    let loading: String
    @ViewBuilder let content: Content

    var body: some View {
        switch status {
        case .loading:
            Section {
                ContentState(kind: .loading(message: loading), placement: .row)
                    .accessibilityIdentifier("\(identifier).loading")
            }
            .listRowBackground(FamilyPalette.card)
        case let .failed(problem):
            Section {
                LoadFailure(
                    problem: problem,
                    identifier: "\(identifier).error",
                    retryIdentifier: "\(identifier).retry",
                )
            }
            .listRowBackground(FamilyPalette.card)
        case .ready:
            content
        }
    }
}

/// A toolbar button that saves, and says so while it does.
struct SaveButtonLabel: View {
    let title: String
    let isBusy: Bool

    var body: some View {
        HStack(spacing: Spacing.s) {
            if isBusy {
                ProgressView()
                    .accessibilityHidden(true)
            }
            Text(isBusy ? String(localized: "diary.editor.saving") : title)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}
