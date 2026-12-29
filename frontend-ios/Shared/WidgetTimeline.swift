import Foundation

public struct WidgetTimeline: Sendable {
    public struct Entry: Sendable {
        public let date: Date
        public let layout: WidgetDayLayout?

        public init(date: Date, layout: WidgetDayLayout?) {
            self.date = date
            self.layout = layout
        }
    }

    public let entries: [Entry]
    public let reloadAfter: Date

    public init(entries: [Entry], reloadAfter: Date) {
        self.entries = entries
        self.reloadAfter = reloadAfter
    }

    public static func make(summary: WidgetDaySummary?, now: Date, timeZone: TimeZone) -> WidgetTimeline {
        let calendar = Calendar.gregorian(in: timeZone)
        let nowEntry = Entry(
            date: now,
            layout: WidgetDayLayout.make(summary: summary, today: dayString(now, timeZone: timeZone)),
        )

        let nextMidnight = calendar.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime,
        ) ?? calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let newDayEntry = Entry(
            date: nextMidnight,
            layout: WidgetDayLayout.make(summary: summary, today: dayString(nextMidnight, timeZone: timeZone)),
        )

        return WidgetTimeline(entries: [nowEntry, newDayEntry], reloadAfter: nextMidnight)
    }

    public static func dayString(_ date: Date, timeZone: TimeZone) -> String {
        let components = Calendar.gregorian(in: timeZone).dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
        )
    }
}
