import Foundation

extension WidgetDaySummary {
    init(snapshot: DiaryDaySnapshot, pastDays: [Day] = [], generatedAt: Date) {
        func sanitizedAmount(_ value: Double) -> Double {
            value.isFinite && value > 0 ? value : 0
        }

        let eaten = WidgetDaySummary.Macros(
            kcal: snapshot.logs.reduce(0) { $0 + sanitizedAmount($1.calories) },
            proteinG: snapshot.logs.reduce(0) { $0 + sanitizedAmount($1.proteinG) },
            carbsG: snapshot.logs.reduce(0) { $0 + sanitizedAmount($1.carbsG) },
            fatG: snapshot.logs.reduce(0) { $0 + sanitizedAmount($1.fatG) },
        )
        let target = WidgetDaySummary.Macros(
            kcal: sanitizedAmount(snapshot.goal.calorieTarget),
            proteinG: sanitizedAmount(snapshot.goal.proteinTargetG),
            carbsG: sanitizedAmount(snapshot.goal.carbsTargetG),
            fatG: sanitizedAmount(snapshot.goal.fatTargetG),
        )
        self.init(
            version: WidgetDaySummary.schemaVersion,
            date: snapshot.date.formatted,
            generatedAt: generatedAt,
            eaten: eaten,
            target: target,
            pastDays: pastDays.filter { $0.date < snapshot.date.formatted },
        )
    }
}

extension WidgetDaySummary.Day {
    init(_ summary: DiaryDaySummary) {
        self.init(date: summary.date.formatted, kcal: NSDecimalNumber(decimal: summary.energyKcal).doubleValue)
    }
}
