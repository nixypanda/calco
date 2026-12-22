@testable import CalCo
import Foundation
import Testing

final class LogCreateRequestBuilderTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let key = "b6b1f5a4-3c2e-4a7e-9f6d-1a2b3c4d5e6f"

    private func prepare(notes: String?) throws -> (
        draft: LogSubmissionDraft,
        request: FoodLogCreateRequest,
        body: Data,
    ) {
        try LogCreateRequestBuilder.prepare(
            foodID: "food-1",
            foodName: "Oats",
            date: date,
            mealSlot: .lunch,
            amount: "150",
            unit: "g",
            notes: notes,
            timeZoneIdentifier: "America/New_York",
            baseURL: URL(string: "https://calco.example.com")!,
            idempotencyKey: key,
        )
    }

    @Test func prepareEncodesCanonicalBodyWithMatchingKey() throws {
        let nfd = try prepare(notes: "Cafe\u{301}")
        let nfc = try prepare(notes: "Café")
        #expect(nfd.draft == nfc.draft)
        #expect(nfd.body == nfc.body, "Retries must send identical UTF-8 bytes")

        let object = try #require(
            JSONSerialization.jsonObject(with: nfc.body) as? [String: Any],
        )
        #expect(object["idempotency_key"] as? String == key)
        #expect(nfc.request.idempotencyKey == key)
        #expect(nfc.request.encodedBody == nfc.body)
        #expect(nfc.request.baseURLString == "https://calco.example.com")
    }

    @Test func emptyNotesBecomeNil() throws {
        let prepared = try prepare(notes: "   ")
        #expect(prepared.draft.notes == nil)
    }

    @Test func invalidKeysAreRejected() throws {
        for key in ["", "   ", "line\nbreak", String(repeating: "a", count: 129)] {
            #expect(throws: (any Error).self) {
                try LogCreateRequestBuilder.prepare(
                    foodID: "food-1",
                    foodName: "Oats",
                    date: date,
                    mealSlot: nil,
                    amount: "1",
                    unit: "g",
                    notes: nil,
                    timeZoneIdentifier: "UTC",
                    baseURL: nil,
                    idempotencyKey: key,
                )
            }
        }
    }
}
