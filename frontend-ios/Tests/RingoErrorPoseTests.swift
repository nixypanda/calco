@testable import CalCo
import Foundation
import Testing

final class RingoErrorPoseTests {
    // MARK: - API

    @Test func calCoAPIErrorMapping() {
        let payload = APIErrorPayload(code: "problem", message: "Problem")
        assertMapping([
            (CalCoAPIError.network("offline"), .unreachable),
            (.timeout, .unreachable),
            (.unauthorized(nil), .signedOut),
            (.unauthorized(payload), .signedOut),
            (.rateLimited(retryAfterSeconds: nil), .rateLimited),
            (.rateLimited(retryAfterSeconds: 30), .rateLimited),
            (.badStatus(statusCode: 401, payload: payload), .signedOut),
            (.badStatus(statusCode: 403, payload: payload), .forbidden),
            (.badStatus(statusCode: 404, payload: payload), .notFound),
            (.badStatus(statusCode: 429, payload: payload), .rateLimited),
            (.badStatus(statusCode: 503, payload: payload), .maintenance),
            (.badStatus(statusCode: 400, payload: payload), .serverError),
            (.badStatus(statusCode: 500, payload: payload), .serverError),
            (.invalidURL, .serverError),
            (.invalidResponse, .serverError),
            (.decoding("bad json"), .serverError),
            (.encoding("bad body"), .serverError),
            (.cancelled, nil),
        ], pose: \CalCoAPIError.ringoPose)
    }

    // MARK: - Diary

    @Test func diaryServiceErrorMapping() {
        assertMapping([
            (DiaryServiceError.networkUnavailable, .unreachable),
            (.unauthorized, .signedOut),
            (.server("boom"), .serverError),
            (.unknown, .serverError),
            (.cancelled, nil),
        ], pose: \DiaryServiceError.ringoPose)
    }

    @Test func diarySettingsFailureMapping() {
        assertMapping([
            (DiarySettings.Failure.unauthorized, .signedOut),
            (.unreachable, .unreachable),
            (.ambiguous("maybe saved"), .serverError),
            (.rejected("no"), .serverError),
            (.message("boom"), .serverError),
            (.cancelled, nil),
        ], pose: \DiarySettings.Failure.ringoPose)
    }

    // MARK: - Nutrition

    @Test func nutritionDetailsServiceErrorMapping() {
        assertMapping([
            (NutritionDetailsServiceError.networkUnavailable, .unreachable),
            (.unauthorized, .signedOut),
            (.server("boom"), .serverError),
            (.invalidResponse, .serverError),
            (.unknown, .serverError),
            (.cancelled, nil),
        ], pose: \NutritionDetailsServiceError.ringoPose)
    }

    @Test func nutritionDetailsFailureMapping() {
        let cases: [(NutritionDetails.Failure, RingoPose?)] = [
            (.unauthorized, .signedOut),
            (.message("boom"), .serverError),
            (.cancelled, nil),
        ]
        for (failure, expected) in cases {
            #expect(failure.ringoPose == expected, "\(failure)")
            if let expected {
                #expect(failure.ringoTitle == expected.ringoErrorTitle, "\(failure)")
            } else {
                #expect(failure.ringoTitle == nil, "\(failure)")
            }
        }
    }

    // MARK: - Meals

    @Test func mealServiceErrorMapping() {
        assertMapping([
            (MealServiceError.network, .unreachable),
            (.unauthorized, .signedOut),
            (.forbidden("no"), .forbidden),
            (.notFound("gone"), .notFound),
            (.rateLimited(retryAfterSeconds: nil), .rateLimited),
            (.rateLimited(retryAfterSeconds: 5), .rateLimited),
            (.missingComponents("missing"), .serverError),
            (.validation("bad"), .serverError),
            (.server("boom"), .serverError),
            (.cancelled, nil),
        ], pose: \MealServiceError.ringoPose)
    }

    // MARK: - Food detail and library

    @Test func foodDetailServiceErrorMapping() {
        assertMapping([
            (FoodDetailServiceError.unauthorized, .signedOut),
            (.unreachable, .unreachable),
            (.rateLimited(retryAfterSeconds: nil), .rateLimited),
            (.failed("boom"), .serverError),
            (.uncertain("maybe"), .serverError),
            (.conflict("changed"), .serverError),
        ], pose: \FoodDetailServiceError.ringoPose)
    }

    @Test func customFoodServiceErrorMapping() {
        assertMapping([
            (CustomFoodServiceError.unauthorized, .signedOut),
            (.unreachable, .unreachable),
            (.notFound("gone"), .notFound),
            (.rateLimited(retryAfterSeconds: nil), .rateLimited),
            (.failed("boom"), .serverError),
            (.uncertain("maybe"), .serverError),
            (.conflict("changed"), .serverError),
        ], pose: \CustomFoodServiceError.ringoPose)
    }

    @Test func libraryFailureMapping() {
        assertMapping([
            (LibraryFailure.unauthorized, .signedOut),
            (.unreachable, .unreachable),
            (.notFound("gone"), .notFound),
            (.rateLimited(nil), .rateLimited),
            (.failed("boom"), .serverError),
            (.uncertain("maybe"), .serverError),
            (.conflict("changed"), .serverError),
        ], pose: \LibraryFailure.ringoPose)
    }

    @Test func foodDetailLoadFailureMapping() {
        assertMapping([
            (FoodDetailLoadFailure.unauthorized, .signedOut),
            (.message("boom"), .serverError),
            (.message("offline", pose: .unreachable), .unreachable),
            (.stale, nil),
        ], pose: \FoodDetailLoadFailure.ringoPose)
    }

    @Test func foodSearchServiceErrorMapping() {
        assertMapping([
            (FoodSearchServiceError.unauthorized, .signedOut),
            (FoodSearchServiceError("offline", cause: .unreachable), .unreachable),
            (FoodSearchServiceError("slow down", cause: .rateLimited), .rateLimited),
            (FoodSearchServiceError("", cause: .cancelled), nil),
            (FoodSearchServiceError("offline"), .serverError),
            // Message text is opaque: it never changes the pose.
            (FoodSearchServiceError("403 forbidden"), .serverError),
            (FoodSearchServiceError("Your session expired"), .serverError),
        ], pose: \FoodSearchServiceError.ringoPose)
    }

    // MARK: - Settings and API keys

    @Test func apiKeyServiceErrorMapping() {
        assertMapping([
            (APIKeyServiceError.networkUnavailable, .unreachable),
            (.timedOut, .unreachable),
            (.unauthorized, .signedOut),
            (.notFound, .notFound),
            (.rateLimited, .rateLimited),
            (.limitReached, .serverError),
            (.rejected("no"), .serverError),
            (.server("boom"), .serverError),
            (.invalidResponse, .serverError),
            (.unknown, .serverError),
            (.cancelled, nil),
        ], pose: \APIKeyServiceError.ringoPose)
    }

    // MARK: - Transport

    @Test func urlErrorMapping() {
        assertMapping([
            (URLError(.timedOut), .unreachable),
            (URLError(.notConnectedToInternet), .unreachable),
            (URLError(.networkConnectionLost), .unreachable),
            (URLError(.cannotFindHost), .unreachable),
            (URLError(.cannotConnectToHost), .unreachable),
            (URLError(.dnsLookupFailed), .unreachable),
            (URLError(.resourceUnavailable), .unreachable),
            (URLError(.badURL), .serverError),
            (URLError(.cancelled), .serverError),
        ], pose: \URLError.ringoPose)
    }

    @Test func unknownErrorHasNoPose() {
        struct Unknown: Error {}
        #expect(Unknown().ringoPose == nil)
        #expect(Unknown().ringoTitle == nil)
    }

    // MARK: - Titles

    @Test func failureTitlesMatchTheSpecifiedEnglish() {
        let expected: [(RingoPose, String)] = [
            (.unreachable, "Can't reach your server"),
            (.signedOut, "Signed out"),
            (.forbidden, "Admins only"),
            (.notFound, "Page not found"),
            (.rateLimited, "Too many requests"),
            (.maintenance, "Upgrading"),
            (.serverError, "Something went wrong"),
        ]
        for (pose, title) in expected {
            #expect(pose.ringoErrorTitle == title)
        }
    }

    @Test func onlyFailurePosesHaveTitles() {
        let failurePoses: Set<RingoPose> = [
            .unreachable, .signedOut, .forbidden, .notFound, .rateLimited, .maintenance, .serverError,
        ]
        for pose in RingoPose.allCases {
            if failurePoses.contains(pose) {
                #expect(pose.ringoErrorTitle != nil, "\(pose)")
            } else {
                #expect(pose.ringoErrorTitle == nil, "\(pose)")
            }
        }
    }

    @Test func mapperNeverReturnsDecorativePoses() {
        let mapped: [RingoPose?] = [
            CalCoAPIError.network("x").ringoPose,
            CalCoAPIError.badStatus(statusCode: 503, payload: .init(code: "x", message: "y")).ringoPose,
            DiaryServiceError.unauthorized.ringoPose,
            MealServiceError.forbidden("x").ringoPose,
            APIKeyServiceError.rateLimited.ringoPose,
            FoodSearchServiceError("x").ringoPose,
        ]
        let decorative: Set<RingoPose> = [
            .offline, .celebrate, .stuffed, .empty, .loading, .idle, .hungry, .eating, .strong,
        ]
        for pose in mapped.compactMap(\.self) {
            #expect(!decorative.contains(pose), "\(pose)")
        }
    }

    // MARK: - Helpers

    /// Checks the concrete mapping, the same mapping after wrapping in `Error`,
    /// and the title pairing for a table of cases.
    private func assertMapping<E: Error>(
        _ cases: [(E, RingoPose?)],
        pose: KeyPath<E, RingoPose?>,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        for (error, expected) in cases {
            #expect(error[keyPath: pose] == expected, "\(error)", sourceLocation: sourceLocation)
            #expect((error as Error).ringoPose == expected, "\(error)", sourceLocation: sourceLocation)
            assertTitle(
                error[keyPath: pose].flatMap(\.ringoErrorTitle),
                expected,
                "\(error)",
                sourceLocation: sourceLocation,
            )
            assertTitle((error as Error).ringoTitle, expected, "\(error)", sourceLocation: sourceLocation)
        }
    }

    private func assertTitle(
        _ title: String?,
        _ pose: RingoPose?,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        guard let pose else {
            #expect(title == nil, Comment(rawValue: label), sourceLocation: sourceLocation)
            return
        }
        #expect(title != nil, Comment(rawValue: label), sourceLocation: sourceLocation)
        #expect(title == pose.ringoErrorTitle, Comment(rawValue: label), sourceLocation: sourceLocation)
    }
}
