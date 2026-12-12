@testable import CalCo
import XCTest

final class CalCoMealsServiceAdapterTests: XCTestCase {
    private func payload(code: String, message: String) -> APIErrorPayload {
        APIErrorPayload(code: code, message: message)
    }

    func testStructuredMissingComponentsMapsOnWriteAndReadPaths() {
        let message = "Recipe has invalid components."

        for statusCode in [404, 409] {
            let error = CalCoAPIError.badStatus(
                statusCode: statusCode,
                payload: payload(code: "missing_components", message: message),
            )
            let writePath = CalCoMealsServiceAdapter.map(error)
            XCTAssertEqual(writePath, .missingComponents(message))
            XCTAssertTrue(isMissingComponentsMealError(writePath))
            XCTAssertEqual(
                CalCoMealsServiceAdapter.map(error, allowLegacyMissingComponents: true),
                .missingComponents(message),
            )
        }

        // A blank server message must still leave the user something actionable.
        let blank = MealServiceError.missingComponents("  ")
        XCTAssertFalse(mealServiceMessage(blank).isEmpty)
        XCTAssertTrue(isMissingComponentsMealError(blank))
    }

    func testLegacyCatalog404OnlyMapsToMissingComponentsOnReadPaths() {
        let legacy = "product 2c1f0e6a-7b3d-4f8e-9a12-5d6e7f8a0b1c not found"
        let unrelated = [
            "product not found",
            "meal not found",
            "no product with that id was found",
            "product not found for this account",
            "product not-a-uuid not found",
            "product 123 not found",
            "product 2c1f0e6a-7b3d-4f8e-9a12-5d6e7f8a0b1c extra not found",
        ]

        let cases: [(message: String, isLegacy: Bool)] = [(legacy, true)]
            + unrelated.map { (message: $0, isLegacy: false) }
        for (message, isLegacy) in cases {
            let error = CalCoAPIError.badStatus(
                statusCode: 404,
                payload: payload(code: "not_found", message: message),
            )
            let readPath = CalCoMealsServiceAdapter.map(
                error, allowLegacyMissingComponents: true,
            )
            let writePath = CalCoMealsServiceAdapter.map(error)

            if isLegacy {
                XCTAssertEqual(readPath, .missingComponents(message))
                XCTAssertTrue(isMissingComponentsMealError(readPath))
            } else {
                XCTAssertEqual(readPath, .notFound(message))
                XCTAssertFalse(isMissingComponentsMealError(readPath))
            }
            XCTAssertEqual(writePath, .notFound(message))
        }
    }

    func testOtherStatusCodesKeepTheirExistingMapping() {
        let badRequest = CalCoAPIError.badStatus(
            statusCode: 422,
            payload: payload(code: "validation", message: "bad amount"),
        )
        let forbidden = CalCoAPIError.badStatus(
            statusCode: 403,
            payload: payload(code: "forbidden", message: "denied"),
        )
        let general = CalCoAPIError.badStatus(
            statusCode: 500,
            payload: payload(code: "server", message: "boom"),
        )

        XCTAssertEqual(CalCoMealsServiceAdapter.map(badRequest), .validation("bad amount"))
        XCTAssertEqual(CalCoMealsServiceAdapter.map(forbidden), .forbidden("denied"))
        XCTAssertEqual(CalCoMealsServiceAdapter.map(general), .server("boom"))
        XCTAssertEqual(
            CalCoMealsServiceAdapter.map(CalCoAPIError.unauthorized(nil)),
            .unauthorized,
        )
        XCTAssertEqual(CalCoMealsServiceAdapter.map(CalCoAPIError.cancelled), .cancelled)
        XCTAssertEqual(
            mealServiceMessage(MealServiceError.network),
            String(localized: "meals.error.network"),
        )
        XCTAssertEqual(
            CalCoMealsServiceAdapter.map(CalCoAPIError.rateLimited(retryAfterSeconds: 7)),
            .rateLimited(retryAfterSeconds: 7),
        )
    }
}
