import Foundation
import WidgetKit

struct DaySummaryEntry: TimelineEntry {
    let date: Date
    let layout: WidgetDayLayout?
    let isPlaceholder: Bool
}

struct DaySummaryProvider: TimelineProvider {
    private let store: WidgetSummaryStore?
    private let calendar: Calendar
    private let now: @Sendable () -> Date

    init(
        store: WidgetSummaryStore?,
        calendar: Calendar = .gregorianInCurrentTimeZone,
        now: @escaping @Sendable () -> Date = { Date() },
    ) {
        self.store = store
        self.calendar = calendar
        self.now = now
    }

    init() {
        self.init(store: WidgetSummaryStore(appGroup: WidgetSummaryStore.appGroupFromInfoPlist()))
    }

    func placeholder(in _: Context) -> DaySummaryEntry {
        sampleEntry(isPlaceholder: true)
    }

    func getSnapshot(in _: Context, completion: @escaping (DaySummaryEntry) -> Void) {
        completion(sampleEntry(isPlaceholder: true))
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<DaySummaryEntry>) -> Void) {
        let widgetTimeline = WidgetTimeline.make(summary: store?.load(), now: now(), calendar: calendar)
        completion(
            Timeline(
                entries: widgetTimeline.entries.map {
                    DaySummaryEntry(date: $0.date, layout: $0.layout, isPlaceholder: false)
                },
                policy: .after(widgetTimeline.reloadAfter),
            ),
        )
    }

    private func sampleEntry(isPlaceholder: Bool) -> DaySummaryEntry {
        let nowDate = now()
        let todayString = WidgetTimeline.dayString(nowDate, calendar: calendar)
        let summary = WidgetDaySummary(
            version: WidgetDaySummary.schemaVersion,
            date: todayString,
            generatedAt: nowDate,
            eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
            target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
        )
        return DaySummaryEntry(
            date: nowDate,
            layout: WidgetDayLayout.make(summary: summary, today: todayString),
            isPlaceholder: isPlaceholder,
        )
    }
}
