@testable import CalCo
import Foundation
import Testing

final class DiaryCalendarHelperTests {
    private let symbols = ["S", "M", "T", "W", "T", "F", "S"]

    @Test func weekdaySymbolsStartsAtFirstWeekday() {
        #expect(
            DiaryCalendar.weekdaySymbols(symbols, firstWeekday: 1) ==
                ["S", "M", "T", "W", "T", "F", "S"],
        )
        #expect(
            DiaryCalendar.weekdaySymbols(symbols, firstWeekday: 2) ==
                ["M", "T", "W", "T", "F", "S", "S"],
        )
        #expect(
            DiaryCalendar.weekdaySymbols(symbols, firstWeekday: 7) ==
                ["S", "S", "M", "T", "W", "T", "F"],
        )
        #expect(DiaryCalendar.weekdaySymbols([], firstWeekday: 1) == [])
    }

    @Test func leadingBlankCountForSundayAndMondayFirstWeekdays() {
        #expect(DiaryCalendar.leadingBlankCount(firstDayWeekday: 1, firstWeekday: 1) == 0)
        #expect(DiaryCalendar.leadingBlankCount(firstDayWeekday: 2, firstWeekday: 1) == 1)
        #expect(DiaryCalendar.leadingBlankCount(firstDayWeekday: 7, firstWeekday: 1) == 6)

        #expect(DiaryCalendar.leadingBlankCount(firstDayWeekday: 2, firstWeekday: 2) == 0)
        #expect(DiaryCalendar.leadingBlankCount(firstDayWeekday: 3, firstWeekday: 2) == 1)
        #expect(DiaryCalendar.leadingBlankCount(firstDayWeekday: 1, firstWeekday: 2) == 6)
    }

    @Test func ringArcsZeroTotalProducesNoSegments() {
        #expect(DiaryCalendar.ringArcs([], gapDegrees: 6).isEmpty)
        #expect(DiaryCalendar.ringArcs([0, 0, 0], gapDegrees: 6).isEmpty)
        #expect(DiaryCalendar.ringArcs([-5, .nan, 0], gapDegrees: 6).isEmpty)
    }

    @Test func ringArcsSingleSegmentIsFullCircleWithoutGap() {
        let arcs = DiaryCalendar.ringArcs([10], gapDegrees: 6)
        #expect(arcs.count == 1)
        #expect(abs(arcs[0].start - -90) <= 0.0001)
        #expect(abs(arcs[0].end - 270) <= 0.0001)
        #expect(abs(arcs[0].end - arcs[0].start - 360) <= 0.0001)
    }

    @Test func ringArcsThreeSegmentsShareGapsProportionally() {
        let arcs = DiaryCalendar.ringArcs([1, 1, 1], gapDegrees: 6)
        #expect(arcs.count == 3)
        let expected: [(start: Double, end: Double)] = [
            (-90, 24),
            (30, 144),
            (150, 264),
        ]
        for (arc, value) in zip(arcs, expected) {
            #expect(abs(arc.start - value.start) <= 0.0001)
            #expect(abs(arc.end - value.end) <= 0.0001)
        }
    }

    @Test func ringArcsIgnoredValuesKeepProportionsAndGaps() {
        let arcs = DiaryCalendar.ringArcs([-5, .nan, .infinity, 10, 20], gapDegrees: 6)
        #expect(arcs.count == 2)
        #expect(abs(arcs[0].start - -90) <= 0.0001)
        #expect(abs(arcs[0].end - 26) <= 0.0001)
        #expect(abs(arcs[1].start - 32) <= 0.0001)
        #expect(abs(arcs[1].end - 264) <= 0.0001)
    }

    @Test func macroSegmentsUseProteinCarbsFatOrderAndCalorieWeights() {
        let segments = DiaryCalendar.macroSegments(
            protein: Decimal(10),
            carbs: Decimal(20),
            fat: Decimal(5),
        )
        #expect(segments.map(\.macro) == [.protein, .carbs, .fat])
        #expect(segments.map(\.value) == [40, 80, 45])
    }

    @Test func dayCellStyleKeepsTodayOutlineWhenSelectedOrUnlogged() {
        #expect(
            DiaryCalendar.dayCellStyle(isToday: true, isSelected: true, hasSummary: true) ==
                DiaryCalendarDayCellStyle(fill: .accentSoft, outline: .accent, showsCalories: true),
        )
        #expect(
            DiaryCalendar.dayCellStyle(isToday: true, isSelected: false, hasSummary: false) ==
                DiaryCalendarDayCellStyle(fill: .none, outline: .accent, showsCalories: false),
        )
        #expect(
            DiaryCalendar.dayCellStyle(isToday: false, isSelected: true, hasSummary: false) ==
                DiaryCalendarDayCellStyle(fill: .accentSoft, outline: .none, showsCalories: false),
        )
        #expect(
            DiaryCalendar.dayCellStyle(isToday: false, isSelected: false, hasSummary: true) ==
                DiaryCalendarDayCellStyle(fill: .none, outline: .none, showsCalories: true),
        )
    }
}
