import SwiftUI
import WidgetKit

struct DaySummaryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: CalCoWidgetKind.daySummary, provider: DaySummaryProvider()) { entry in
            DaySummaryContent(entry: entry)
                .containerBackground(FamilyPalette.plate, for: .widget)
        }
        .configurationDisplayName(String(localized: "widget.daySummary.name"))
        .description(String(localized: "widget.daySummary.description"))
        .supportedFamilies([.systemSmall, .systemMedium])
        // The small layout draws to the edges; `DaySummaryContent` restores the margins elsewhere.
        .contentMarginsDisabled()
    }
}
