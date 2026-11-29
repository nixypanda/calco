@testable import CalCo
import XCTest

final class CalCoMealsServiceAdapterTests: XCTestCase {
    private func payload(code: String, message: String) -> APIErrorPayload {
        APIErrorPayload(code: code, message: message)
    }

    func test404WithStructuredMissingComponentsCodeMapsToMissingComponents() {
        let message = "Recipe has invalid components."
        let error = CalCoAPIError.badStatus(
            statusCode: 404,
            payload: payload(code: "missing_components", message: message),
        )

        XCTAssertEqual(
            CalCoMealsServiceAdapter.map(error),
            .missingComponents(message),
            "Structured code must work on write paths (default flag false)",
        )
        XCTAssertEqual(
            CalCoMealsServiceAdapter.map(error, allowLegacyMissingComponents: true),
            .missingComponents(message),
            "Structured code must also work on read paths",
        )
        XCTAssertTrue(isMissingComponentsMealError(CalCoMealsServiceAdapter.map(error)))
    }

    func testLegacyCatalogMessageMapsToMissingComponentsOnReadPathsOnly() {
        let message = "product 2c1f0e6a-7b3d-4f8e-9a12-5d6e7f8a0b1c not found"
        let error = CalCoAPIError.badStatus(
            statusCode: 404,
            payload: payload(code: "not_found", message: message),
        )

        let readPath = CalCoMealsServiceAdapter.map(error, allowLegacyMissingComponents: true)
        XCTAssertEqual(readPath, .missingComponents(message))
        XCTAssertTrue(isMissingComponentsMealError(readPath))

        let writePath = CalCoMealsServiceAdapter.map(error)
        XCTAssertEqual(writePath, .notFound(message))
        XCTAssertFalse(isMissingComponentsMealError(writePath))
    }

    func test404UnrelatedPlaintextStaysNotFoundInBothModes() {
        let messages = [
            "product not found",
            "meal not found",
            "no product with that id was found",
            "product not found for this account",
            "product not-a-uuid not found",
            "product 123 not found",
            "product 2c1f0e6a-7b3d-4f8e-9a12-5d6e7f8a0b1c extra not found",
        ]
        for message in messages {
            let error = CalCoAPIError.badStatus(
                statusCode: 404,
                payload: payload(code: "not_found", message: message),
            )

            XCTAssertEqual(
                CalCoMealsServiceAdapter.map(error),
                .notFound(message),
                "Unrelated 404 text must not be treated as missing components: \(message)",
            )
            XCTAssertEqual(
                CalCoMealsServiceAdapter.map(error, allowLegacyMissingComponents: true),
                .notFound(message),
                "The narrow legacy fallback must not broaden to unrelated text: \(message)",
            )
            XCTAssertFalse(
                isMissingComponentsMealError(
                    CalCoMealsServiceAdapter.map(error, allowLegacyMissingComponents: true),
                ),
            )
        }
    }

    func test409MissingComponentsStillMapsToMissingComponents() {
        let error = CalCoAPIError.badStatus(
            statusCode: 409,
            payload: payload(code: "missing_components", message: "broken recipe"),
        )

        XCTAssertEqual(
            CalCoMealsServiceAdapter.map(error),
            .missingComponents("broken recipe"),
        )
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
            CalCoMealsServiceAdapter.map(CalCoAPIError.rateLimited(retryAfterSeconds: 7)),
            .rateLimited(retryAfterSeconds: 7),
        )
    }

    func testMissingComponentsKeepsAnActionableMessageForRepair() {
        let error = MealServiceError.missingComponents("  ")
        XCTAssertFalse(mealServiceMessage(error).isEmpty)
        XCTAssertTrue(isMissingComponentsMealError(error))
    }
}
