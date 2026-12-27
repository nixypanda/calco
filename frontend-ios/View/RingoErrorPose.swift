import Foundation
import SwiftUI

// Ringo's face for a failed page: the pose and headline for the error types the
// iOS hosts surface. The mapping follows ringo-spec.md §6:
// a typed status stays specific (401 signed out, 403 forbidden, 404 not found,
// 429 rate limited, 503 maintenance), transport failures are `unreachable`,
// and everything else is `serverError`. A cancelled or stale request has no
// presentation (`nil`) and must render no state.
//
// Message text is never inspected, so a domain error must keep a transport
// failure as its own case; a status folded into a message maps to `serverError`.

extension Error {
    /// Ringo's pose for this error, or `nil` when the work was cancelled or
    /// went stale and no failure state should be shown.
    ///
    /// The `Error` overload keeps a typed error mapping the same after it is
    /// wrapped in an existential.
    var ringoPose: RingoPose? {
        switch self {
        case let error as CalCoAPIError: error.ringoPose
        case let error as DiaryServiceError: error.ringoPose
        case let error as NutritionDetailsServiceError: error.ringoPose
        case let error as MealServiceError: error.ringoPose
        case let error as FoodDetailServiceError: error.ringoPose
        case let error as CustomFoodServiceError: error.ringoPose
        case let error as LibraryFailure: error.ringoPose
        case let error as APIKeyServiceError: error.ringoPose
        case let error as DiarySettings.Failure: error.ringoPose
        case let error as FoodDetailLoadFailure: error.ringoPose
        case let error as FoodSearchServiceError: error.ringoPose
        case let error as BarcodeServiceError: error.ringoPose
        case let error as AssistantServiceError: error.ringoPose
        case let error as URLError: error.ringoPose
        default: nil
        }
    }

    /// The localised headline paired with `ringoPose`, or `nil` when there is
    /// no failure to present.
    var ringoTitle: String? {
        ringoPose?.ringoErrorTitle
    }
}

/// A failure face that public reducer state and actions can carry.
///
/// `RingoPose` lives in `Ui/` and is internal, but a public enum case may only
/// carry public associated values. Hosts therefore pass this wrapper through
/// their phases/actions and unwrap `pose` when rendering. Its contents stay
/// internal: the rest of the app only needs equality and the static values.
public struct RingoFailurePose: Equatable, Sendable {
    let pose: RingoPose?

    init(_ pose: RingoPose?) {
        self.pose = pose
    }

    static let unreachable = RingoFailurePose(.unreachable)
    static let signedOut = RingoFailurePose(.signedOut)
    static let forbidden = RingoFailurePose(.forbidden)
    static let notFound = RingoFailurePose(.notFound)
    static let rateLimited = RingoFailurePose(.rateLimited)
    static let maintenance = RingoFailurePose(.maintenance)
    static let serverError = RingoFailurePose(.serverError)

    /// The failure face for `error`, or `nil` when the request was cancelled
    /// or went stale.
    static func from(_ error: Error) -> RingoFailurePose? {
        error.ringoPose.map(RingoFailurePose.init)
    }

    /// The pose to draw; a failure without a retained face still shows the
    /// generic server error.
    var resolvedPose: RingoPose {
        pose ?? .serverError
    }
}

extension RingoPose {
    /// The localised headline for a failure pose. Non-nil exactly for the
    /// poses an error maps to; the decorative poses (`empty`, `offline`, ...)
    /// have no error headline.
    var ringoErrorTitle: String? {
        switch self {
        case .unreachable: String(localized: "ringo.title.unreachable")
        case .signedOut: String(localized: "ringo.title.signedOut")
        case .forbidden: String(localized: "ringo.title.forbidden")
        case .notFound: String(localized: "ringo.title.notFound")
        case .rateLimited: String(localized: "ringo.title.rateLimited")
        case .maintenance: String(localized: "ringo.title.maintenance")
        case .serverError: String(localized: "ringo.title.serverError")
        case .idle, .loading, .offline, .empty, .celebrate, .stuffed, .hungry, .eating, .strong: nil
        }
    }
}

extension ContentState {
    /// A failed load: Ringo's face and headline over the message and retry.
    static func loadFailure(
        message: String,
        pose: RingoFailurePose?,
        retry: UiAction?,
        messageIdentifier: String? = nil,
    ) -> some View {
        let mascot = pose?.resolvedPose ?? .serverError
        return ContentState(
            kind: .failed(message: message, retry: retry, mascot: mascot, title: mascot.ringoErrorTitle),
            messageIdentifier: messageIdentifier,
        )
        .padding(.vertical, Spacing.s)
    }
}

// MARK: - API

extension CalCoAPIError {
    var ringoPose: RingoPose? {
        switch self {
        case .network, .timeout: .unreachable
        case .unauthorized: .signedOut
        case .rateLimited: .rateLimited
        case let .badStatus(statusCode, _):
            switch statusCode {
            case 401: .signedOut
            case 403: .forbidden
            case 404: .notFound
            case 429: .rateLimited
            case 503: .maintenance
            default: .serverError
            }
        case .invalidURL, .invalidResponse, .decoding, .encoding: .serverError
        case .cancelled: nil
        }
    }
}

// MARK: - Diary

extension DiaryServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .networkUnavailable: .unreachable
        case .unauthorized: .signedOut
        case .server, .unknown: .serverError
        case .cancelled: nil
        }
    }
}

extension DiarySettings.Failure {
    var ringoPose: RingoPose? {
        switch self {
        case .unauthorized: .signedOut
        case .unreachable: .unreachable
        case .ambiguous, .rejected, .message: .serverError
        case .cancelled: nil
        }
    }
}

// MARK: - Nutrition

extension NutritionDetailsServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .networkUnavailable: .unreachable
        case .unauthorized: .signedOut
        case .server, .invalidResponse, .unknown: .serverError
        case .cancelled: nil
        }
    }
}

extension NutritionDetails.Failure {
    var ringoPose: RingoPose? {
        switch self {
        case .unauthorized: .signedOut
        case .message: .serverError
        case .cancelled: nil
        }
    }

    /// `Failure` is not an `Error`, so it carries its own title accessor.
    var ringoTitle: String? {
        ringoPose?.ringoErrorTitle
    }
}

// MARK: - Meals

extension MealServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .network: .unreachable
        case .unauthorized: .signedOut
        case .forbidden: .forbidden
        case .notFound: .notFound
        case .rateLimited: .rateLimited
        case .missingComponents, .validation, .server: .serverError
        case .cancelled: nil
        }
    }
}

// MARK: - Food detail and library

extension FoodDetailServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .unauthorized: .signedOut
        case .rateLimited: .rateLimited
        case .unreachable: .unreachable
        case .failed, .uncertain, .conflict: .serverError
        }
    }
}

extension CustomFoodServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .unauthorized: .signedOut
        case .notFound: .notFound
        case .rateLimited: .rateLimited
        case .unreachable: .unreachable
        case .failed, .uncertain, .conflict: .serverError
        }
    }
}

extension LibraryFailure {
    var ringoPose: RingoPose? {
        switch self {
        case .unauthorized: .signedOut
        case .notFound: .notFound
        case .rateLimited: .rateLimited
        case .unreachable: .unreachable
        case .failed, .uncertain, .conflict: .serverError
        }
    }
}

extension FoodDetailLoadFailure {
    var ringoPose: RingoPose? {
        switch self {
        case .unauthorized: .signedOut
        case let .message(_, pose): pose?.resolvedPose ?? .serverError
        case .stale: nil
        }
    }
}

extension FoodSearchServiceError {
    var ringoPose: RingoPose? {
        switch cause {
        case .unauthorized: .signedOut
        case .unreachable: .unreachable
        case .rateLimited: .rateLimited
        case .other: .serverError
        case .cancelled: nil
        }
    }
}

extension BarcodeServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .networkUnavailable, .timedOut: .unreachable
        case .unauthorized: .signedOut
        case .notFound: .notFound
        case .rateLimited: .rateLimited
        case .invalidBarcode, .upstreamUnavailable, .upstreamInvalidResponse, .server, .invalidResponse:
            .serverError
        case .cancelled: nil
        }
    }
}

extension AssistantServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .networkUnavailable, .timedOut: .unreachable
        case .sessionExpired: .signedOut
        case .rateLimited: .rateLimited
        case .disabled, .invalidInput, .photosRejected, .providerUnavailable, .incomplete, .server, .invalidResponse:
            .serverError
        case .cancelled: nil
        }
    }
}

// MARK: - Settings and API keys

extension APIKeyServiceError {
    var ringoPose: RingoPose? {
        switch self {
        case .networkUnavailable, .timedOut: .unreachable
        case .unauthorized: .signedOut
        case .notFound: .notFound
        case .rateLimited: .rateLimited
        case .limitReached, .rejected, .server, .invalidResponse, .unknown: .serverError
        case .cancelled: nil
        }
    }
}

// MARK: - Transport

extension URLError {
    var ringoPose: RingoPose? {
        switch code {
        case .timedOut, .notConnectedToInternet, .networkConnectionLost,
             .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .resourceUnavailable:
            .unreachable
        default:
            .serverError
        }
    }
}
