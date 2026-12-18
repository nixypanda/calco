@testable import CalCo
import Foundation
import XCTest

final class DiaryCalendarFormatTests: XCTestCase {
    private let posix = Locale(identifier: "en_US_POSIX")

    private func decimal(_ raw: String) -> Decimal {
        Decimal(string: raw, locale: posix)!
    }

    func testCompactCaloriesMatchesWebRule() {
        let cases: [(raw: String, expected: String)] = [
            ("0", "0"),
            ("0.4", "0"),
            ("849.4", "849"),
            ("849.5", "850"),
            ("999.4", "999"),
            ("999.6", "1000"),
            ("1000", "1k"),
            ("1000.4", "1k"),
            ("1250", "1.25k"),
            ("1850", "1.85k"),
            ("1855.55", "1.86k"),
            ("12345", "12.35k"),
        ]
        for entry in cases {
            XCTAssertEqual(
                DiaryCalendarFormat.compactCalories(decimal(entry.raw)),
                entry.expected,
                "compactCalories(\(entry.raw))",
            )
        }
    }
}
