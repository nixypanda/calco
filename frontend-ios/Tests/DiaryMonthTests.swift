@testable import CalCo
import XCTest

final class DiaryMonthTests: XCTestCase {
    func testShiftedCrossesYearBoundariesAndMultipleMonths() {
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 1).shifted(by: -1),
            DiaryMonth(year: 2025, month: 12),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 12).shifted(by: 1),
            DiaryMonth(year: 2027, month: 1),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 8).shifted(by: -6),
            DiaryMonth(year: 2026, month: 2),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 2).shifted(by: -6),
            DiaryMonth(year: 2025, month: 8),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 12).shifted(by: -12),
            DiaryMonth(year: 2025, month: 12),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2025, month: 12).shifted(by: 12),
            DiaryMonth(year: 2026, month: 12),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 12).shifted(by: -12).shifted(by: 12),
            DiaryMonth(year: 2026, month: 12),
        )
        XCTAssertEqual(
            DiaryMonth(year: 2026, month: 12).shifted(by: 0),
            DiaryMonth(year: 2026, month: 12),
        )
    }

    func testInitContainingDerivesYearAndMonthFromLocalDiaryDate() {
        XCTAssertEqual(
            DiaryMonth(containing: LocalDiaryDate(year: 2028, month: 2, day: 29)),
            DiaryMonth(year: 2028, month: 2),
        )
        XCTAssertEqual(
            DiaryMonth(containing: LocalDiaryDate(year: 2026, month: 12, day: 31)),
            DiaryMonth(year: 2026, month: 12),
        )
        XCTAssertEqual(
            DiaryMonth(containing: LocalDiaryDate(year: 2027, month: 1, day: 1)),
            DiaryMonth(year: 2027, month: 1),
        )
    }

    func testFirstDayLastDayAndDayCountForLeapAndNonLeapMonths() {
        let cases: [(year: Int, month: Int, dayCount: Int)] = [
            (2028, 2, 29),
            (2000, 2, 29),
            (1900, 2, 28),
            (2100, 2, 28),
            (2027, 2, 28),
            (2026, 2, 28),
            (2024, 2, 29),
            (2026, 4, 30),
            (2026, 12, 31),
            (2027, 1, 31),
        ]
        for entry in cases {
            let month = DiaryMonth(year: entry.year, month: entry.month)
            XCTAssertEqual(month.dayCount, entry.dayCount)
            XCTAssertEqual(
                month.firstDay,
                LocalDiaryDate(year: entry.year, month: entry.month, day: 1),
            )
            XCTAssertEqual(
                month.lastDay,
                LocalDiaryDate(year: entry.year, month: entry.month, day: entry.dayCount),
            )
        }

        let leapFebruary = DiaryMonth(year: 2028, month: 2)
        XCTAssertEqual(leapFebruary.firstDay, LocalDiaryDate(year: 2028, month: 2, day: 1))
        XCTAssertEqual(leapFebruary.lastDay, LocalDiaryDate(year: 2028, month: 2, day: 29))
        XCTAssertEqual(leapFebruary.dayCount, 29)
        XCTAssertEqual(
            DiaryMonth(year: 2027, month: 2).lastDay,
            LocalDiaryDate(year: 2027, month: 2, day: 28),
        )
    }

    func testComparableOrdersChronologically() {
        let months = [
            DiaryMonth(year: 2027, month: 1),
            DiaryMonth(year: 2026, month: 12),
            DiaryMonth(year: 2026, month: 1),
            DiaryMonth(year: 2026, month: 11),
        ]
        XCTAssertEqual(months.sorted(), [
            DiaryMonth(year: 2026, month: 1),
            DiaryMonth(year: 2026, month: 11),
            DiaryMonth(year: 2026, month: 12),
            DiaryMonth(year: 2027, month: 1),
        ])
        XCTAssertTrue(DiaryMonth(year: 2026, month: 12) < DiaryMonth(year: 2027, month: 1))
        XCTAssertTrue(DiaryMonth(year: 2026, month: 1) < DiaryMonth(year: 2026, month: 12))
        XCTAssertFalse(DiaryMonth(year: 2026, month: 12) < DiaryMonth(year: 2026, month: 12))
        XCTAssertEqual(months.max(), DiaryMonth(year: 2027, month: 1))
    }

    func testIDFormatsYearMonthWithZeroPadding() {
        let january = DiaryMonth(year: 2026, month: 1)
        let september = DiaryMonth(year: 2026, month: 9)
        let december = DiaryMonth(year: 2026, month: 12)
        let february = DiaryMonth(year: 2028, month: 2)

        XCTAssertEqual(january.id, "2026-01")
        XCTAssertEqual(september.id, "2026-09")
        XCTAssertEqual(december.id, "2026-12")
        XCTAssertEqual(february.id, "2028-02")
        for month in [january, september, december, february] {
            XCTAssertEqual(
                month.id,
                String(month.firstDay.formatted.prefix(7)),
            )
        }
    }
}
