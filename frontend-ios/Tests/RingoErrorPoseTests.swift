@testable import CalCo
import Foundation
import XCTest

final class RingoErrorPoseTests: XCTestCase {
    // MARK: - API

    func testCalCoAPIErrorMapping() {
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

    func testDiaryServiceErrorMapping() {
        assertMapping([
            (DiaryServiceError.networkUnavailable, .unreachable),
            (.unauthorized, .signedOut),
            (.server("boom"), .serverError),
            (.unknown, .serverError),
            (.cancelled, nil),
        ], pose: \DiaryServiceError.ringoPose)
    }

    func testDiarySettingsFailureMapping() {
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

    func testNutritionDetailsServiceErrorMapping() {
        assertMapping([
            (NutritionDetailsServiceError.networkUnavailable, .unreachable),
            (.unauthorized, .signedOut),
            (.server("boom"), .serverError),
            (.invalidResponse, .serverError),
            (.unknown, .serverError),
            (.cancelled, nil),
        ], pose: \NutritionDetailsServiceError.ringoPose)
    }

    func testNutritionDetailsFailureMapping() {
        let cases: [(NutritionDetails.Failure, RingoPose?)] = [
            (.unauthorized, .signedOut),
            (.message("boom"), .serverError),
            (.cancelled, nil),
        ]
        for (failure, expected) in cases {
            XCTAssertEqual(failure.ringoPose, expected, "\(failure)")
            if let expected {
                XCTAssertEqual(failure.ringoTitle, expected.ringoErrorTitle, "\(failure)")
            } else {
                XCTAssertNil(failure.ringoTitle, "\(failure)")
            }
        }
    }

    // MARK: - Meals

    func testMealServiceErrorMapping() {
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

    func testFoodDetailServiceErrorMapping() {
        assertMapping([
            (FoodDetailServiceError.unauthorized, .signedOut),
            (.unreachable, .unreachable),
            (.rateLimited(retryAfterSeconds: nil), .rateLimited),
            (.failed("boom"), .serverError),
            (.uncertain("maybe"), .serverError),
            (.conflict("changed"), .serverError),
        ], pose: \FoodDetailServiceError.ringoPose)
    }

    func testCustomFoodServiceErrorMapping() {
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

    func testLibraryFailureMapping() {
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

    func testFoodDetailLoadFailureMapping() {
        assertMapping([
            (FoodDetailLoadFailure.unauthorized, .signedOut),
            (.message("boom"), .serverError),
            (.message("offline", pose: .unreachable), .unreachable),
            (.stale, nil),
        ], pose: \FoodDetailLoadFailure.ringoPose)
    }

    func testFoodSearchServiceErrorMapping() {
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

    func testAPIKeyServiceErrorMapping() {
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

    func testURLErrorMapping() {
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

    func testUnknownErrorHasNoPose() {
        struct Unknown: Error {}
        XCTAssertNil(Unknown().ringoPose)
        XCTAssertNil(Unknown().ringoTitle)
    }

    // MARK: - Titles

    func testFailureTitlesMatchTheSpecifiedEnglish() {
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
            XCTAssertEqual(pose.ringoErrorTitle, title)
        }
    }

    func testOnlyFailurePosesHaveTitles() {
        let failurePoses: Set<RingoPose> = [
            .unreachable, .signedOut, .forbidden, .notFound, .rateLimited, .maintenance, .serverError,
        ]
        for pose in RingoPose.allCases {
            if failurePoses.contains(pose) {
                XCTAssertNotNil(pose.ringoErrorTitle, "\(pose)")
            } else {
                XCTAssertNil(pose.ringoErrorTitle, "\(pose)")
            }
        }
    }

    func testMapperNeverReturnsDecorativePoses() {
        let mapped: [RingoPose?] = [
            CalCoAPIError.network("x").ringoPose,
            CalCoAPIError.badStatus(statusCode: 503, payload: .init(code: "x", message: "y")).ringoPose,
            DiaryServiceError.unauthorized.ringoPose,
            MealServiceError.forbidden("x").ringoPose,
            APIKeyServiceError.rateLimited.ringoPose,
            FoodSearchServiceError("x").ringoPose,
        ]
        let decorative: Set<RingoPose> = [.offline, .celebrate, .stuffed, .empty, .loading, .idle]
        for pose in mapped.compactMap(\.self) {
            XCTAssertFalse(decorative.contains(pose), "\(pose)")
        }
    }

    // MARK: - Helpers

    /// Checks the concrete mapping, the same mapping after wrapping in `Error`,
    /// and the title pairing for a table of cases.
    private func assertMapping<E: Error>(
        _ cases: [(E, RingoPose?)],
        pose: KeyPath<E, RingoPose?>,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        for (error, expected) in cases {
            XCTAssertEqual(error[keyPath: pose], expected, "\(error)", file: file, line: line)
            XCTAssertEqual((error as Error).ringoPose, expected, "\(error)", file: file, line: line)
            assertTitle(error[keyPath: pose].flatMap(\.ringoErrorTitle), expected, "\(error)", file: file, line: line)
            assertTitle((error as Error).ringoTitle, expected, "\(error)", file: file, line: line)
        }
    }

    private func assertTitle(
        _ title: String?,
        _ pose: RingoPose?,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        guard let pose else {
            XCTAssertNil(title, label, file: file, line: line)
            return
        }
        XCTAssertNotNil(title, label, file: file, line: line)
        XCTAssertEqual(title, pose.ringoErrorTitle, label, file: file, line: line)
    }
}
