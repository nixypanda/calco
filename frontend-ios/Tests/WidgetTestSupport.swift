@testable import CalCo
import Foundation

enum WidgetTestSupport {
    static let fixedGeneratedAt = Date(timeIntervalSince1970: 1_700_000_000)

    static func makeSuite() -> (name: String, defaults: UserDefaults) {
        let name = "WidgetTests.\(UUID().uuidString)"
        return (name, UserDefaults(suiteName: name)!)
    }

    static func removeSuite(_ name: String) {
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    }

    static func canonicalSummary(
        version: Int = WidgetDaySummary.schemaVersion,
        date: String = "2026-12-03",
        generatedAt: Date = fixedGeneratedAt,
    ) -> WidgetDaySummary {
        WidgetDaySummary(
            version: version,
            date: date,
            generatedAt: generatedAt,
            eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
            target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
        )
    }
}
