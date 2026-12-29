@testable import CalCo
import Foundation
import Testing

final class WidgetTimelineTests {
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
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        #expect(components.year == year, sourceLocation: sourceLocation)
        #expect(components.month == month, sourceLocation: sourceLocation)
        #expect(components.day == day, sourceLocation: sourceLocation)
        #expect(components.hour == 0, sourceLocation: sourceLocation)
        #expect(components.minute == 0, sourceLocation: sourceLocation)
        #expect(components.second == 0, sourceLocation: sourceLocation)
    }

    private func requireLayout(
        _ entry: WidgetTimeline.Entry,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) throws -> WidgetDayLayout {
        try #require(entry.layout, "Expected entry layout", sourceLocation: sourceLocation)
    }

    private func stat(_ layout: WidgetDayLayout, _ macro: WidgetMacro) -> WidgetDayLayout.Stat {
        layout.stats.first { $0.macro == macro }!
    }

    private func assertZeroEaten(
        _ layout: WidgetDayLayout,
        targetKcal: Double = 2200,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        #expect(abs(layout.eatenKcal - 0) <= 1e-9, sourceLocation: sourceLocation)
        #expect(abs(layout.targetKcal - targetKcal) <= 1e-9, sourceLocation: sourceLocation)
        #expect(layout.status == .under(leftKcal: targetKcal), sourceLocation: sourceLocation)
        #expect(abs(layout.kcalProgress - 0) <= 1e-9, sourceLocation: sourceLocation)
        #expect(stat(layout, .protein).value == .left(140), sourceLocation: sourceLocation)
        #expect(stat(layout, .carbs).value == .left(250), sourceLocation: sourceLocation)
        #expect(stat(layout, .fat).value == .left(70), sourceLocation: sourceLocation)
        let macroTargets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
        for (macro, targetG) in macroTargets {
            let entry = stat(layout, macro)
            #expect(abs(entry.eatenG - 0) <= 1e-9, sourceLocation: sourceLocation)
            #expect(abs(entry.targetG - targetG) <= 1e-9, sourceLocation: sourceLocation)
            #expect(abs(entry.progress - 0) <= 1e-9, sourceLocation: sourceLocation)
        }
    }

    @Test func sampleSummaryHasNowAndNextMidnightEntries() throws {
        let now = localDate(hour: 15, minute: 30)
        let nextMidnight = expectedNextMidnight(after: now)
        let timeline = WidgetTimeline.make(
            summary: WidgetTestSupport.canonicalSummary(date: "2026-12-03"),
            now: now,
            timeZone: calendar.timeZone,
        )

        #expect(timeline.entries.count == 2)
        #expect(timeline.entries[0].date == now)
        #expect(timeline.entries[1].date == nextMidnight)
        #expect(timeline.reloadAfter == timeline.entries[1].date)
        #expect(timeline.reloadAfter == nextMidnight)
        // Literal pin, independent of the nextDate formula used above.
        #expect(timeline.entries[1].date == localDate(day: 4))
        assertMidnightComponents(timeline.entries[1].date, year: 2026, month: 12, day: 4)

        let current = try requireLayout(timeline.entries[0])
        #expect(abs(current.eatenKcal - 1560) <= 1e-9)
        #expect(abs(current.targetKcal - 2200) <= 1e-9)
        #expect(current.status == .under(leftKcal: 640))
        #expect(abs(current.kcalProgress - 1560.0 / 2200.0) <= 1e-9)

        let newDay = try requireLayout(timeline.entries[1])
        assertZeroEaten(newDay)
    }

    @Test func nilSummaryHasNilLayoutsWithCorrectDates() {
        let now = localDate(hour: 15, minute: 30)
        let nextMidnight = expectedNextMidnight(after: now)
        let timeline = WidgetTimeline.make(summary: nil, now: now, timeZone: calendar.timeZone)

        #expect(timeline.entries.count == 2)
        #expect(timeline.entries[0].date == now)
        #expect(timeline.entries[1].date == nextMidnight)
        #expect(timeline.entries[1].date == localDate(day: 4))
        #expect(timeline.reloadAfter == timeline.entries[1].date)
        #expect(timeline.entries[0].layout == nil)
        #expect(timeline.entries[1].layout == nil)
    }

    @Test func staleSummaryRendersZeroEatenInBothEntriesWithTargetsPreserved() throws {
        let now = localDate(hour: 15, minute: 30)
        let timeline = WidgetTimeline.make(
            summary: WidgetTestSupport.canonicalSummary(date: "2026-12-02"),
            now: now,
            timeZone: calendar.timeZone,
        )

        #expect(timeline.entries.count == 2)
        try assertZeroEaten(requireLayout(timeline.entries[0]))
        try assertZeroEaten(requireLayout(timeline.entries[1]))
    }

    @Test func exactlyMidnightNowRollsToFollowingMidnight() throws {
        let now = localDate(hour: 0, minute: 0, second: 0)
        let timeline = WidgetTimeline.make(
            summary: WidgetTestSupport.canonicalSummary(date: "2026-12-03"),
            now: now,
            timeZone: calendar.timeZone,
        )

        #expect(timeline.entries.count == 2)
        #expect(timeline.entries[0].date == now)
        #expect(timeline.entries[1].date == localDate(day: 4))
        #expect(timeline.entries[1].date != timeline.entries[0].date)
        #expect(timeline.reloadAfter == timeline.entries[1].date)
        assertMidnightComponents(timeline.entries[1].date, year: 2026, month: 12, day: 4)

        let current = try requireLayout(timeline.entries[0])
        #expect(abs(current.eatenKcal - 1560) <= 1e-9)
        try assertZeroEaten(requireLayout(timeline.entries[1]))
    }
}
