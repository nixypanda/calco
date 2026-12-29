import Foundation

public struct WidgetSummaryStore: @unchecked Sendable {
    public static let key = "widget.daySummary.v1"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public init?(appGroup: String?) {
        guard let appGroup, let defaults = UserDefaults(suiteName: appGroup) else { return nil }
        self.init(defaults: defaults)
    }

    public func load() -> WidgetDaySummary? {
        guard let data = defaults.data(forKey: Self.key),
              let summary = try? JSONDecoder().decode(WidgetDaySummary.self, from: data),
              summary.version == WidgetDaySummary.schemaVersion
        else { return nil }
        return summary
    }

    /// Stores a sanitized copy of `summary` and returns true iff the stored
    /// value changed. Change detection compares every field except
    /// `generatedAt`, so refreshing with a fresh timestamp
    /// for the same totals does not rewrite the snapshot.
    public func save(_ summary: WidgetDaySummary) -> Bool {
        let sanitized = Self.sanitized(summary)
        if let existing = load(),
           existing.version == sanitized.version,
           existing.date == sanitized.date,
           existing.eaten == sanitized.eaten,
           existing.target == sanitized.target,
           existing.pastDays == sanitized.pastDays
        {
            return false
        }
        guard let data = try? JSONEncoder().encode(sanitized) else { return false }
        defaults.set(data, forKey: Self.key)
        return true
    }

    public func clear() -> Bool {
        guard defaults.object(forKey: Self.key) != nil else { return false }
        defaults.removeObject(forKey: Self.key)
        return true
    }

    /// The configured `CALCOAppGroup`, mapped to the name a sideloader
    /// re-registered it under when the bundle was re-signed.
    public static func appGroupFromInfoPlist(_ bundle: Bundle = .main) -> String? {
        AppGroupResolver.resolve(bundle: bundle)
    }

    private static func sanitized(_ summary: WidgetDaySummary) -> WidgetDaySummary {
        WidgetDaySummary(
            version: summary.version,
            date: summary.date,
            generatedAt: summary.generatedAt,
            eaten: sanitized(summary.eaten),
            target: sanitized(summary.target),
            pastDays: summary.pastDays.map { .init(date: $0.date, kcal: clamped($0.kcal)) },
        )
    }

    private static func sanitized(_ macros: WidgetDaySummary.Macros) -> WidgetDaySummary.Macros {
        WidgetDaySummary.Macros(
            kcal: clamped(macros.kcal),
            proteinG: clamped(macros.proteinG),
            carbsG: clamped(macros.carbsG),
            fatG: clamped(macros.fatG),
        )
    }

    private static func clamped(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }
}
