@testable import CalCo
import Foundation
import Testing

final class DiaryDaySummaryDecodingTests {
    private let decoder = JSONDecoder()
    private let posix = Locale(identifier: "en_US_POSIX")

    private func decode(_ json: String) throws -> DiaryDaySummariesResponse {
        try decoder.decode(DiaryDaySummariesResponse.self, from: Data(json.utf8))
    }

    @Test func decodesValidPayloadIntoExactDecimalValues() throws {
        let json = """
        {"days":[\
        {"date":"2026-12-05","energy_kcal":"1850.5","protein_g":"90","carbs_g":"200","fat_g":"60.25"},\
        {"date":"2026-12-06","energy_kcal":"0.1","protein_g":"0.000001","carbs_g":"12","fat_g":"0"}\
        ]}
        """
        let response = try decode(json)
        #expect(response.days.count == 2)

        let first = response.days[0]
        #expect(first.date == LocalDiaryDate(year: 2026, month: 12, day: 5))
        #expect(first.energyKcal == Decimal(string: "1850.5", locale: posix))
        #expect(first.proteinG == Decimal(90))
        #expect(first.carbsG == Decimal(200))
        #expect(first.fatG == Decimal(string: "60.25", locale: posix))
        #expect(try first == DiaryDaySummary(
            date: LocalDiaryDate(year: 2026, month: 12, day: 5),
            energyKcal: #require(Decimal(string: "1850.5", locale: posix)),
            proteinG: Decimal(90),
            carbsG: Decimal(200),
            fatG: #require(Decimal(string: "60.25", locale: posix)),
        ))

        let second = response.days[1]
        #expect(second.date == LocalDiaryDate(year: 2026, month: 12, day: 6))
        #expect(second.energyKcal == Decimal(string: "0.1", locale: posix))
        #expect(second.proteinG == Decimal(string: "0.000001", locale: posix))
        #expect(second.carbsG == Decimal(12))
        #expect(second.fatG == Decimal(0))
    }

    @Test func decodesEmptyDaysArray() throws {
        let response = try decode(#"{"days":[]}"#)
        #expect(response.days.isEmpty)
    }

    @Test func nonNumericDecimalStringFailsDecoding() {
        let base = """
        {"days":[{"date":"2026-12-05","energy_kcal":"%VAL%","protein_g":"90",\
        "carbs_g":"200","fat_g":"60"}]}
        """
        for value in ["abc", "", "12x", "1.2.3"] {
            let json = base.replacingOccurrences(of: "%VAL%", with: value)
            #expect(throws: DecodingError.self, "Expected decoding to fail for \(value)") {
                try decode(json)
            }
        }

        let invalidProtein = """
        {"days":[{"date":"2026-12-05","energy_kcal":"800","protein_g":"not-a-number",\
        "carbs_g":"160","fat_g":"4"}]}
        """
        #expect(throws: DecodingError.self) {
            try decode(invalidProtein)
        }
    }

    @Test func missingSummaryFieldFailsDecoding() {
        let missingFat = #"{"days":[{"date":"2026-12-05","energy_kcal":"800","protein_g":"8","carbs_g":"160"}]}"#
        let error = #expect(throws: DecodingError.self) {
            try decode(missingFat)
        }
        guard case .keyNotFound = error else {
            Issue.record("Expected keyNotFound, got \(String(describing: error))")
            return
        }

        let missingDate = #"{"days":[{"energy_kcal":"800","protein_g":"8","carbs_g":"160","fat_g":"4"}]}"#
        #expect(throws: DecodingError.self) {
            try decode(missingDate)
        }

        let missingDays = #"{}"#
        #expect(throws: DecodingError.self) {
            try decode(missingDays)
        }
    }

    @Test func malformedDateFailsDecoding() {
        for date in ["2026-02-30", "2026-12-32"] {
            let json = """
            {"days":[{"date":"\(date)","energy_kcal":"800","protein_g":"8","carbs_g":"160","fat_g":"4"}]}
            """
            #expect(throws: DecodingError.self, "Expected decoding to fail for \(date)") {
                try decode(json)
            }
        }
    }
}
