@testable import CalCo
import Foundation
import XCTest

final class DiaryDaySummaryDecodingTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let posix = Locale(identifier: "en_US_POSIX")

    private func decode(_ json: String) throws -> DiaryDaySummariesResponse {
        try decoder.decode(DiaryDaySummariesResponse.self, from: Data(json.utf8))
    }

    func testDecodesValidPayloadIntoExactDecimalValues() throws {
        let json = """
        {"days":[\
        {"date":"2026-12-05","energy_kcal":"1850.5","protein_g":"90","carbs_g":"200","fat_g":"60.25"},\
        {"date":"2026-12-06","energy_kcal":"0.1","protein_g":"0.000001","carbs_g":"12","fat_g":"0"}\
        ]}
        """
        let response = try decode(json)
        XCTAssertEqual(response.days.count, 2)

        let first = response.days[0]
        XCTAssertEqual(first.date, LocalDiaryDate(year: 2026, month: 12, day: 5))
        XCTAssertEqual(first.energyKcal, Decimal(string: "1850.5", locale: posix))
        XCTAssertEqual(first.proteinG, Decimal(90))
        XCTAssertEqual(first.carbsG, Decimal(200))
        XCTAssertEqual(first.fatG, Decimal(string: "60.25", locale: posix))
        XCTAssertEqual(
            first,
            try DiaryDaySummary(
                date: LocalDiaryDate(year: 2026, month: 12, day: 5),
                energyKcal: XCTUnwrap(Decimal(string: "1850.5", locale: posix)),
                proteinG: Decimal(90),
                carbsG: Decimal(200),
                fatG: XCTUnwrap(Decimal(string: "60.25", locale: posix)),
            ),
        )

        let second = response.days[1]
        XCTAssertEqual(second.date, LocalDiaryDate(year: 2026, month: 12, day: 6))
        XCTAssertEqual(second.energyKcal, Decimal(string: "0.1", locale: posix))
        XCTAssertEqual(second.proteinG, Decimal(string: "0.000001", locale: posix))
        XCTAssertEqual(second.carbsG, Decimal(12))
        XCTAssertEqual(second.fatG, Decimal(0))
    }

    func testDecodesEmptyDaysArray() throws {
        let response = try decode(#"{"days":[]}"#)
        XCTAssertTrue(response.days.isEmpty)
    }

    func testNonNumericDecimalStringFailsDecoding() {
        let base = """
        {"days":[{"date":"2026-12-05","energy_kcal":"%VAL%","protein_g":"90",\
        "carbs_g":"200","fat_g":"60"}]}
        """
        for value in ["abc", "", "12x", "1.2.3"] {
            let json = base.replacingOccurrences(of: "%VAL%", with: value)
            XCTAssertThrowsError(try decode(json), "Expected decoding to fail for \(value)") { error in
                XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
            }
        }

        let invalidProtein = """
        {"days":[{"date":"2026-12-05","energy_kcal":"800","protein_g":"not-a-number",\
        "carbs_g":"160","fat_g":"4"}]}
        """
        XCTAssertThrowsError(try decode(invalidProtein)) { error in
            XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
        }
    }

    func testMissingSummaryFieldFailsDecoding() {
        let missingFat = #"{"days":[{"date":"2026-12-05","energy_kcal":"800","protein_g":"8","carbs_g":"160"}]}"#
        XCTAssertThrowsError(try decode(missingFat)) { error in
            guard case DecodingError.keyNotFound = error else {
                return XCTFail("Expected keyNotFound, got \(error)")
            }
        }

        let missingDate = #"{"days":[{"energy_kcal":"800","protein_g":"8","carbs_g":"160","fat_g":"4"}]}"#
        XCTAssertThrowsError(try decode(missingDate)) { error in
            XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
        }

        let missingDays = #"{}"#
        XCTAssertThrowsError(try decode(missingDays)) { error in
            XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
        }
    }

    func testMalformedDateFailsDecoding() {
        for date in ["2026-02-30", "2026-12-32"] {
            let json = """
            {"days":[{"date":"\(date)","energy_kcal":"800","protein_g":"8","carbs_g":"160","fat_g":"4"}]}
            """
            XCTAssertThrowsError(try decode(json), "Expected decoding to fail for \(date)") { error in
                XCTAssertTrue(error is DecodingError, "Expected DecodingError, got \(error)")
            }
        }
    }
}
