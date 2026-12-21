@testable import CalCo
import XCTest

final class DiaryHeaderPresentationTests: XCTestCase {
    private let enUS = Locale(identifier: "en_US")
    private let date = LocalDiaryDate(year: 2026, month: 12, day: 21)

    func testEyebrowDateIsShortAtCompactAndAccessibilityWidths() {
        XCTAssertEqual(
            DiaryHeaderPresentation.eyebrowDate(date, compact: true, locale: enUS),
            "Mon, Dec 21",
        )
        XCTAssertEqual(
            DiaryHeaderPresentation.eyebrowDate(date, compact: false, locale: enUS),
            "Monday, December 21",
        )
    }

    func testTitleIsTodayOrTheShortDate() {
        XCTAssertEqual(
            DiaryHeaderPresentation.title(date, today: date, locale: enUS),
            "Today",
        )
        XCTAssertEqual(
            DiaryHeaderPresentation.title(
                LocalDiaryDate(year: 2026, month: 12, day: 18),
                today: date,
                locale: enUS,
            ),
            "Fri, Dec 18",
        )
    }

    func testInvalidDateFallsBackToStoredText() {
        let invalid = LocalDiaryDate(year: 2026, month: 13, day: 40)
        XCTAssertEqual(
            DiaryHeaderPresentation.eyebrowDate(invalid, compact: true, locale: enUS),
            invalid.formatted,
        )
        XCTAssertEqual(
            DiaryHeaderPresentation.title(invalid, today: date, locale: enUS),
            invalid.formatted,
        )
    }
}
