@testable import CalCo
import Foundation
import Testing

final class CalCoMealsServiceAdapterTests {
    private func payload(code: String, message: String) -> APIErrorPayload {
        APIErrorPayload(code: code, message: message)
    }

    @Test func structuredMissingComponentsMapsOnWriteAndReadPaths() {
        let message = "Recipe has invalid components."

        for statusCode in [404, 409] {
            let error = CalCoAPIError.badStatus(
                statusCode: statusCode,
                payload: payload(code: "missing_components", message: message),
            )
            let writePath = CalCoMealsServiceAdapter.map(error)
            #expect(writePath == .missingComponents(message))
            #expect(isMissingComponentsMealError(writePath))
            #expect(
                CalCoMealsServiceAdapter.map(error, allowLegacyMissingComponents: true) ==
                    .missingComponents(message),
            )
        }

        // A blank server message must still leave the user something actionable.
        let blank = MealServiceError.missingComponents("  ")
        #expect(!mealServiceMessage(blank).isEmpty)
        #expect(isMissingComponentsMealError(blank))
    }

    @Test func legacyCatalog404OnlyMapsToMissingComponentsOnReadPaths() {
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
                #expect(readPath == .missingComponents(message))
                #expect(isMissingComponentsMealError(readPath))
            } else {
                #expect(readPath == .notFound(message))
                #expect(!isMissingComponentsMealError(readPath))
            }
            #expect(writePath == .notFound(message))
        }
    }

    @Test func otherStatusCodesKeepTheirExistingMapping() {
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

        #expect(CalCoMealsServiceAdapter.map(badRequest) == .validation("bad amount"))
        #expect(CalCoMealsServiceAdapter.map(forbidden) == .forbidden("denied"))
        #expect(CalCoMealsServiceAdapter.map(general) == .server("boom"))
        #expect(
            CalCoMealsServiceAdapter.map(CalCoAPIError.unauthorized(nil)) ==
                .unauthorized,
        )
        #expect(CalCoMealsServiceAdapter.map(CalCoAPIError.cancelled) == .cancelled)
        #expect(
            mealServiceMessage(MealServiceError.network) ==
                String(localized: "meals.error.network"),
        )
        #expect(
            CalCoMealsServiceAdapter.map(CalCoAPIError.rateLimited(retryAfterSeconds: 7)) ==
                .rateLimited(retryAfterSeconds: 7),
        )
    }
}
