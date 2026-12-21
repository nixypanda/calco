@testable import CalCo
import XCTest

final class DiaryCalendarHelperTests: XCTestCase {
    private let symbols = ["S", "M", "T", "W", "T", "F", "S"]

    func testWeekdaySymbolsStartsAtFirstWeekday() {
        XCTAssertEqual(
            DiaryCalendar.weekdaySymbols(symbols, firstWeekday: 1),
            ["S", "M", "T", "W", "T", "F", "S"],
        )
        XCTAssertEqual(
            DiaryCalendar.weekdaySymbols(symbols, firstWeekday: 2),
            ["M", "T", "W", "T", "F", "S", "S"],
        )
        XCTAssertEqual(
            DiaryCalendar.weekdaySymbols(symbols, firstWeekday: 7),
            ["S", "S", "M", "T", "W", "T", "F"],
        )
        XCTAssertEqual(DiaryCalendar.weekdaySymbols([], firstWeekday: 1), [])
    }

    func testLeadingBlankCountForSundayAndMondayFirstWeekdays() {
        XCTAssertEqual(DiaryCalendar.leadingBlankCount(firstDayWeekday: 1, firstWeekday: 1), 0)
        XCTAssertEqual(DiaryCalendar.leadingBlankCount(firstDayWeekday: 2, firstWeekday: 1), 1)
        XCTAssertEqual(DiaryCalendar.leadingBlankCount(firstDayWeekday: 7, firstWeekday: 1), 6)

        XCTAssertEqual(DiaryCalendar.leadingBlankCount(firstDayWeekday: 2, firstWeekday: 2), 0)
        XCTAssertEqual(DiaryCalendar.leadingBlankCount(firstDayWeekday: 3, firstWeekday: 2), 1)
        XCTAssertEqual(DiaryCalendar.leadingBlankCount(firstDayWeekday: 1, firstWeekday: 2), 6)
    }

    func testRingArcsZeroTotalProducesNoSegments() {
        XCTAssertTrue(DiaryCalendar.ringArcs([], gapDegrees: 6).isEmpty)
        XCTAssertTrue(DiaryCalendar.ringArcs([0, 0, 0], gapDegrees: 6).isEmpty)
        XCTAssertTrue(DiaryCalendar.ringArcs([-5, .nan, 0], gapDegrees: 6).isEmpty)
    }

    func testRingArcsSingleSegmentIsFullCircleWithoutGap() {
        let arcs = DiaryCalendar.ringArcs([10], gapDegrees: 6)
        XCTAssertEqual(arcs.count, 1)
        XCTAssertEqual(arcs[0].start, -90, accuracy: 0.0001)
        XCTAssertEqual(arcs[0].end, 270, accuracy: 0.0001)
        XCTAssertEqual(arcs[0].end - arcs[0].start, 360, accuracy: 0.0001)
    }

    func testRingArcsThreeSegmentsShareGapsProportionally() {
        let arcs = DiaryCalendar.ringArcs([1, 1, 1], gapDegrees: 6)
        XCTAssertEqual(arcs.count, 3)
        let expected: [(start: Double, end: Double)] = [
            (-90, 24),
            (30, 144),
            (150, 264),
        ]
        for (arc, value) in zip(arcs, expected) {
            XCTAssertEqual(arc.start, value.start, accuracy: 0.0001)
            XCTAssertEqual(arc.end, value.end, accuracy: 0.0001)
        }
    }

    func testRingArcsIgnoredValuesKeepProportionsAndGaps() {
        let arcs = DiaryCalendar.ringArcs([-5, .nan, .infinity, 10, 20], gapDegrees: 6)
        XCTAssertEqual(arcs.count, 2)
        XCTAssertEqual(arcs[0].start, -90, accuracy: 0.0001)
        XCTAssertEqual(arcs[0].end, 26, accuracy: 0.0001)
        XCTAssertEqual(arcs[1].start, 32, accuracy: 0.0001)
        XCTAssertEqual(arcs[1].end, 264, accuracy: 0.0001)
    }

    func testMacroSegmentsUseProteinCarbsFatOrderAndCalorieWeights() {
        let segments = DiaryCalendar.macroSegments(
            protein: Decimal(10),
            carbs: Decimal(20),
            fat: Decimal(5),
        )
        XCTAssertEqual(segments.map(\.macro), [.protein, .carbs, .fat])
        XCTAssertEqual(segments.map(\.value), [40, 80, 45])
    }

    func testDayCellStyleKeepsTodayOutlineWhenSelectedOrUnlogged() {
        XCTAssertEqual(
            DiaryCalendar.dayCellStyle(isToday: true, isSelected: true, hasSummary: true),
            DiaryCalendarDayCellStyle(fill: .accentSoft, outline: .accent, showsCalories: true),
        )
        XCTAssertEqual(
            DiaryCalendar.dayCellStyle(isToday: true, isSelected: false, hasSummary: false),
            DiaryCalendarDayCellStyle(fill: .none, outline: .accent, showsCalories: false),
        )
        XCTAssertEqual(
            DiaryCalendar.dayCellStyle(isToday: false, isSelected: true, hasSummary: false),
            DiaryCalendarDayCellStyle(fill: .accentSoft, outline: .none, showsCalories: false),
        )
        XCTAssertEqual(
            DiaryCalendar.dayCellStyle(isToday: false, isSelected: false, hasSummary: true),
            DiaryCalendarDayCellStyle(fill: .none, outline: .none, showsCalories: true),
        )
    }
}
