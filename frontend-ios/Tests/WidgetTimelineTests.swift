@testable import CalCo
import XCTest

final class WidgetTimelineTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    private func localDate(
        year: Int = 2026,
        month: Int = 12,
        day: Int = 3,
        hour: Int = 0,
        minute: Int = 0,
        second: Int = 0,
    ) -> Date {
        calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second,
        ))!
    }

    private func expectedNextMidnight(after now: Date) -> Date {
        calendar.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime,
        )!
    }

    private func assertMidnightComponents(
        _ date: Date,
        year: Int,
        month: Int,
        day: Int,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        XCTAssertEqual(components.year, year, file: file, line: line)
        XCTAssertEqual(components.month, month, file: file, line: line)
        XCTAssertEqual(components.day, day, file: file, line: line)
        XCTAssertEqual(components.hour, 0, file: file, line: line)
        XCTAssertEqual(components.minute, 0, file: file, line: line)
        XCTAssertEqual(components.second, 0, file: file, line: line)
    }

    private func requireLayout(
        _ entry: WidgetTimeline.Entry,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws -> WidgetDayLayout {
        try XCTUnwrap(entry.layout, "Expected entry layout", file: file, line: line)
    }

    private func stat(_ layout: WidgetDayLayout, _ macro: WidgetMacro) -> WidgetDayLayout.Stat {
        layout.stats.first { $0.macro == macro }!
    }

    private func assertZeroEaten(
        _ layout: WidgetDayLayout,
        targetKcal: Double = 2200,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        XCTAssertEqual(layout.eatenKcal, 0, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(layout.targetKcal, targetKcal, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(layout.status, .under(leftKcal: targetKcal), file: file, line: line)
        XCTAssertEqual(layout.kcalProgress, 0, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(stat(layout, .protein).value, .left(140), file: file, line: line)
        XCTAssertEqual(stat(layout, .carbs).value, .left(250), file: file, line: line)
        XCTAssertEqual(stat(layout, .fat).value, .left(70), file: file, line: line)
        let macroTargets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
        for (macro, targetG) in macroTargets {
            let entry = stat(layout, macro)
            XCTAssertEqual(entry.eatenG, 0, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(entry.targetG, targetG, accuracy: 1e-9, file: file, line: line)
            XCTAssertEqual(entry.progress, 0, accuracy: 1e-9, file: file, line: line)
        }
    }

    func testSampleSummaryHasNowAndNextMidnightEntries() throws {
        let now = localDate(hour: 15, minute: 30)
        let nextMidnight = expectedNextMidnight(after: now)
        let timeline = WidgetTimeline.make(
            summary: WidgetTestSupport.canonicalSummary(date: "2026-12-03"),
            now: now,
            calendar: calendar,
        )

        XCTAssertEqual(timeline.entries.count, 2)
        XCTAssertEqual(timeline.entries[0].date, now)
        XCTAssertEqual(timeline.entries[1].date, nextMidnight)
        XCTAssertEqual(timeline.reloadAfter, timeline.entries[1].date)
        XCTAssertEqual(timeline.reloadAfter, nextMidnight)
        // Literal pin, independent of the nextDate formula used above.
        XCTAssertEqual(timeline.entries[1].date, localDate(day: 4))
        assertMidnightComponents(timeline.entries[1].date, year: 2026, month: 12, day: 4)

        let current = try requireLayout(timeline.entries[0])
        XCTAssertEqual(current.eatenKcal, 1560, accuracy: 1e-9)
        XCTAssertEqual(current.targetKcal, 2200, accuracy: 1e-9)
        XCTAssertEqual(current.status, .under(leftKcal: 640))
        XCTAssertEqual(current.kcalProgress, 1560.0 / 2200.0, accuracy: 1e-9)

        let newDay = try requireLayout(timeline.entries[1])
        assertZeroEaten(newDay)
    }

    func testNilSummaryHasNilLayoutsWithCorrectDates() {
        let now = localDate(hour: 15, minute: 30)
        let nextMidnight = expectedNextMidnight(after: now)
        let timeline = WidgetTimeline.make(summary: nil, now: now, calendar: calendar)

        XCTAssertEqual(timeline.entries.count, 2)
        XCTAssertEqual(timeline.entries[0].date, now)
        XCTAssertEqual(timeline.entries[1].date, nextMidnight)
        XCTAssertEqual(timeline.entries[1].date, localDate(day: 4))
        XCTAssertEqual(timeline.reloadAfter, timeline.entries[1].date)
        XCTAssertNil(timeline.entries[0].layout)
        XCTAssertNil(timeline.entries[1].layout)
    }

    func testStaleSummaryRendersZeroEatenInBothEntriesWithTargetsPreserved() throws {
        let now = localDate(hour: 15, minute: 30)
        let timeline = WidgetTimeline.make(
            summary: WidgetTestSupport.canonicalSummary(date: "2026-12-02"),
            now: now,
            calendar: calendar,
        )

        XCTAssertEqual(timeline.entries.count, 2)
        try assertZeroEaten(requireLayout(timeline.entries[0]))
        try assertZeroEaten(requireLayout(timeline.entries[1]))
    }

    func testExactlyMidnightNowRollsToFollowingMidnight() throws {
        let now = localDate(hour: 0, minute: 0, second: 0)
        let timeline = WidgetTimeline.make(
            summary: WidgetTestSupport.canonicalSummary(date: "2026-12-03"),
            now: now,
            calendar: calendar,
        )

        XCTAssertEqual(timeline.entries.count, 2)
        XCTAssertEqual(timeline.entries[0].date, now)
        XCTAssertEqual(timeline.entries[1].date, localDate(day: 4))
        XCTAssertNotEqual(timeline.entries[1].date, timeline.entries[0].date)
        XCTAssertEqual(timeline.reloadAfter, timeline.entries[1].date)
        assertMidnightComponents(timeline.entries[1].date, year: 2026, month: 12, day: 4)

        let current = try requireLayout(timeline.entries[0])
        XCTAssertEqual(current.eatenKcal, 1560, accuracy: 1e-9)
        try assertZeroEaten(requireLayout(timeline.entries[1]))
    }
}
