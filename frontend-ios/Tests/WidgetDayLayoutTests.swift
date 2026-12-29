@testable import CalCo
import Foundation
import Testing

final class WidgetDayLayoutTests {
    private var todayString: String {
        DiaryDeleteTestFixture.today.formatted
    }

    private func macros(_ kcal: Double, _ protein: Double, _ carbs: Double, _ fat: Double) -> WidgetDaySummary.Macros {
        WidgetDaySummary.Macros(kcal: kcal, proteinG: protein, carbsG: carbs, fatG: fat)
    }

    private var canonicalEaten: WidgetDaySummary.Macros {
        macros(1560, 92, 150, 48)
    }

    private var canonicalTarget: WidgetDaySummary.Macros {
        macros(2200, 140, 250, 70)
    }

    private func makeLayout(
        eaten: WidgetDaySummary.Macros,
        target: WidgetDaySummary.Macros,
        date: String? = nil,
        version: Int = WidgetDaySummary.schemaVersion,
        today: String? = nil,
    ) -> WidgetDayLayout? {
        let summary = WidgetDaySummary(
            version: version,
            date: date ?? todayString,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
            eaten: eaten,
            target: target,
        )
        return WidgetDayLayout.make(summary: summary, today: today ?? todayString)
    }

    private func requireLayout(
        eaten: WidgetDaySummary.Macros,
        target: WidgetDaySummary.Macros,
        date: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) throws -> WidgetDayLayout {
        try #require(
            makeLayout(eaten: eaten, target: target, date: date),
            "Expected layout",
            sourceLocation: sourceLocation,
        )
    }

    private func assertClose(
        _ actual: Double,
        _ expected: Double,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        #expect(abs(actual - expected) <= 1e-9, sourceLocation: sourceLocation)
    }

    private func stat(
        _ layout: WidgetDayLayout,
        _ macro: WidgetMacro,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) -> WidgetDayLayout.Stat {
        // Converting every call site to a throwing helper is not trivially
        // mechanical, so record a failure and return a dummy stat instead of
        // force-unwrapping; subsequent assertions will also fail.
        guard let stat = layout.stats.first(where: { $0.macro == macro }) else {
            Issue.record("Missing stat for \(macro.rawValue)", sourceLocation: sourceLocation)
            return WidgetDayLayout.Stat(macro: macro, value: .left(0), eatenG: 0, targetG: 0, progress: 0)
        }
        return stat
    }

    private func amount(_ value: WidgetDayLayout.Stat.Value) -> Double {
        switch value {
        case let .left(amount), let .over(amount), let .eaten(amount):
            amount
        }
    }

    private func assertFiniteNonNegative(
        _ value: Double,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        #expect(value.isFinite, sourceLocation: sourceLocation)
        #expect(value >= 0, sourceLocation: sourceLocation)
    }

    private func assertProgressInvariants(
        _ layout: WidgetDayLayout,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        assertFiniteNonNegative(layout.eatenKcal, sourceLocation: sourceLocation)
        assertFiniteNonNegative(layout.targetKcal, sourceLocation: sourceLocation)
        assertFiniteNonNegative(layout.kcalProgress, sourceLocation: sourceLocation)
        #expect(layout.kcalProgress <= 1, sourceLocation: sourceLocation)
        for entry in layout.stats {
            assertFiniteNonNegative(entry.eatenG, sourceLocation: sourceLocation)
            assertFiniteNonNegative(entry.targetG, sourceLocation: sourceLocation)
            assertFiniteNonNegative(entry.progress, sourceLocation: sourceLocation)
            #expect(entry.progress <= 1, sourceLocation: sourceLocation)
            assertFiniteNonNegative(amount(entry.value), sourceLocation: sourceLocation)
        }
    }

    @Test func daysCoverTheLastSevenEndingToday() throws {
        let summary = WidgetDaySummary(
            version: WidgetDaySummary.schemaVersion,
            date: "2026-03-03",
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
            eaten: canonicalEaten,
            target: canonicalTarget,
            pastDays: [
                WidgetDaySummary.Day(date: "2026-02-24", kcal: 900),
                WidgetDaySummary.Day(date: "2026-02-25", kcal: 1800),
                WidgetDaySummary.Day(date: "2026-03-02", kcal: 2100),
            ],
        )
        let locale = Locale(identifier: "en_US")
        let layout = try #require(WidgetDayLayout.make(summary: summary, today: "2026-03-03", locale: locale))
        #expect(layout.days.map(\.date) == [
            "2026-02-25", "2026-02-26", "2026-02-27", "2026-02-28", "2026-03-01", "2026-03-02", "2026-03-03",
        ])
        #expect(layout.days.map(\.kcal) == [1800, 0, 0, 0, 0, 2100, 1560])
        #expect(layout.days.map(\.initial) == ["W", "T", "F", "S", "S", "M", "T"])
        #expect(layout.days.map(\.isToday) == [false, false, false, false, false, false, true])

        let nextDay = try #require(WidgetDayLayout.make(summary: summary, today: "2026-03-04", locale: locale))
        #expect(nextDay.eatenKcal == 0)
        #expect(nextDay.days.map(\.kcal) == [0, 0, 0, 0, 2100, 1560, 0], "yesterday keeps its own total")

        let dayBefore = try #require(WidgetDayLayout.make(summary: summary, today: "2026-03-02", locale: locale))
        #expect(dayBefore.days.last?.kcal == dayBefore.eatenKcal, "Ringo stands on today's bar")
    }

    @Test func skyFollowsCalories() throws {
        let cases: [(kcal: Double, sky: WidgetSky)] = [
            (0, .lagoon), (2200, .lagoon), (2600, .apricot), (3600, .dusk),
        ]
        for entry in cases {
            let layout = try requireLayout(eaten: macros(entry.kcal, 0, 0, 0), target: canonicalTarget)
            #expect(WidgetSky(layout: layout) == entry.sky, "\(entry.kcal)")
        }
        let noTarget = try requireLayout(eaten: macros(5000, 0, 0, 0), target: macros(0, 0, 0, 0))
        #expect(WidgetSky(layout: noTarget) == .lagoon)
    }

    @Test func typicalUnderGoal() throws {
        let layout = try requireLayout(eaten: canonicalEaten, target: canonicalTarget)

        #expect(layout.status == .under(leftKcal: 640))
        assertClose(layout.eatenKcal, 1560)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 1560.0 / 2200.0)
        #expect(layout.stats.map(\.macro) == [.protein, .carbs, .fat])
        #expect(stat(layout, .protein).value == .left(48))
        #expect(stat(layout, .carbs).value == .left(100))
        #expect(stat(layout, .fat).value == .left(22))
        assertClose(stat(layout, .protein).eatenG, 92)
        assertClose(stat(layout, .protein).targetG, 140)
        assertClose(stat(layout, .protein).progress, 92.0 / 140.0)
        assertClose(stat(layout, .carbs).eatenG, 150)
        assertClose(stat(layout, .carbs).targetG, 250)
        assertClose(stat(layout, .carbs).progress, 150.0 / 250.0)
        assertClose(stat(layout, .fat).eatenG, 48)
        assertClose(stat(layout, .fat).targetG, 70)
        assertClose(stat(layout, .fat).progress, 48.0 / 70.0)
    }

    @Test func overGoal() throws {
        let layout = try requireLayout(eaten: macros(2380, 92, 262, 48), target: canonicalTarget)

        #expect(layout.status == .over(byKcal: 180))
        assertClose(layout.eatenKcal, 2380)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 1)
        #expect(stat(layout, .carbs).value == .over(12))
        #expect(stat(layout, .protein).value == .left(48))
        #expect(stat(layout, .fat).value == .left(22))
        assertClose(stat(layout, .carbs).eatenG, 262)
        assertClose(stat(layout, .carbs).targetG, 250)
        assertClose(stat(layout, .carbs).progress, 1)
    }

    @Test func justOverTargetCapsProgressAtOne() throws {
        let layout = try requireLayout(eaten: macros(2200.5, 140.5, 150, 48), target: canonicalTarget)

        #expect(layout.status == .over(byKcal: 0.5))
        assertClose(layout.kcalProgress, 1)
        #expect(stat(layout, .protein).value == .over(0.5))
        assertClose(stat(layout, .protein).progress, 1)
    }

    @Test func emptyDay() throws {
        let layout = try requireLayout(eaten: macros(0, 0, 0, 0), target: canonicalTarget)

        #expect(layout.status == .under(leftKcal: 2200))
        assertClose(layout.eatenKcal, 0)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 0)
        #expect(stat(layout, .protein).value == .left(140))
        #expect(stat(layout, .carbs).value == .left(250))
        #expect(stat(layout, .fat).value == .left(70))
        let targets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
        for (macro, targetG) in targets {
            assertClose(stat(layout, macro).eatenG, 0)
            assertClose(stat(layout, macro).targetG, targetG)
            assertClose(stat(layout, macro).progress, 0)
        }
    }

    @Test func noCalorieTargetWithAllTargetsZero() throws {
        let layout = try requireLayout(eaten: canonicalEaten, target: macros(0, 0, 0, 0))

        #expect(layout.status == .noTarget)
        assertClose(layout.eatenKcal, 1560)
        assertClose(layout.targetKcal, 0)
        assertClose(layout.kcalProgress, 0)
        #expect(stat(layout, .protein).value == .eaten(92))
        #expect(stat(layout, .carbs).value == .eaten(150))
        #expect(stat(layout, .fat).value == .eaten(48))
        assertClose(stat(layout, .protein).eatenG, 92)
        assertClose(stat(layout, .protein).targetG, 0)
        assertClose(stat(layout, .protein).progress, 0)
        assertClose(stat(layout, .carbs).eatenG, 150)
        assertClose(stat(layout, .carbs).targetG, 0)
        assertClose(stat(layout, .carbs).progress, 0)
        assertClose(stat(layout, .fat).eatenG, 48)
        assertClose(stat(layout, .fat).targetG, 0)
        assertClose(stat(layout, .fat).progress, 0)
    }

    @Test func kcalOnlyHasZeroMacroProgress() throws {
        let layout = try requireLayout(eaten: macros(800, 0, 0, 0), target: canonicalTarget)

        #expect(layout.status == .under(leftKcal: 1400))
        assertClose(layout.eatenKcal, 800)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 800.0 / 2200.0)
        #expect(stat(layout, .protein).value == .left(140))
        #expect(stat(layout, .carbs).value == .left(250))
        #expect(stat(layout, .fat).value == .left(70))
        let targets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
        for (macro, targetG) in targets {
            assertClose(stat(layout, macro).eatenG, 0)
            assertClose(stat(layout, macro).targetG, targetG)
            assertClose(stat(layout, macro).progress, 0)
        }
    }

    @Test func nilSummaryReturnsNil() {
        #expect(WidgetDayLayout.make(summary: nil, today: todayString) == nil)
    }

    @Test func staleAndFutureDatesRenderZeroEatenWithSameTargets() throws {
        for date in [DiaryDeleteTestFixture.history.formatted, DiaryDeleteTestFixture.today.addingDays(1).formatted] {
            let layout = try #require(makeLayout(eaten: canonicalEaten, target: canonicalTarget, date: date))
            #expect(layout.status == .under(leftKcal: 2200), "date \(date)")
            assertClose(layout.eatenKcal, 0)
            assertClose(layout.targetKcal, 2200)
            assertClose(layout.kcalProgress, 0)
            #expect(stat(layout, .protein).value == .left(140))
            #expect(stat(layout, .carbs).value == .left(250))
            #expect(stat(layout, .fat).value == .left(70))
            let targets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
            for (macro, targetG) in targets {
                assertClose(stat(layout, macro).eatenG, 0)
                assertClose(stat(layout, macro).targetG, targetG)
                assertClose(stat(layout, macro).progress, 0)
            }
        }
    }

    @Test func versionMismatchReturnsNil() {
        for version in [0, 2] {
            #expect(
                makeLayout(eaten: canonicalEaten, target: canonicalTarget, version: version) == nil,
                "version \(version)",
            )
        }
    }

    @Test func calorieProgressAtGoalIsOneAndBothZero() throws {
        let atGoal = try #require(makeLayout(eaten: macros(2200, 92, 150, 48), target: canonicalTarget))
        #expect(atGoal.status == .under(leftKcal: 0))
        assertClose(atGoal.eatenKcal, 2200)
        assertClose(atGoal.targetKcal, 2200)
        assertClose(atGoal.kcalProgress, 1)

        let bothZero = try #require(makeLayout(eaten: macros(0, 0, 0, 0), target: macros(0, 0, 0, 0)))
        #expect(bothZero.status == .noTarget)
        assertClose(bothZero.kcalProgress, 0)
        #expect(stat(bothZero, .protein).value == .eaten(0))
        #expect(stat(bothZero, .carbs).value == .eaten(0))
        #expect(stat(bothZero, .fat).value == .eaten(0))
        for macro in WidgetMacro.allCases {
            assertClose(stat(bothZero, macro).eatenG, 0)
            assertClose(stat(bothZero, macro).targetG, 0)
            assertClose(stat(bothZero, macro).progress, 0)
        }
    }

    @Test func nonFiniteAndNegativeInputsClampToZero() throws {
        let layout = try #require(makeLayout(
            eaten: macros(600, .nan, 150, -10),
            target: canonicalTarget,
        ))

        #expect(layout.status == .under(leftKcal: 1600))
        assertClose(layout.eatenKcal, 600)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 600.0 / 2200.0)

        let protein = stat(layout, .protein)
        #expect(protein.value == .left(140))
        assertClose(protein.eatenG, 0)
        assertClose(protein.targetG, 140)
        assertClose(protein.progress, 0)

        let carbs = stat(layout, .carbs)
        #expect(carbs.value == .left(100))
        assertClose(carbs.eatenG, 150)
        assertClose(carbs.targetG, 250)
        assertClose(carbs.progress, 0.6)

        let fat = stat(layout, .fat)
        #expect(fat.value == .left(70))
        assertClose(fat.eatenG, 0)
        assertClose(fat.targetG, 70)
        assertClose(fat.progress, 0)
        assertProgressInvariants(layout)

        let negativeAndNonFinite = try #require(makeLayout(
            eaten: macros(-100, -5, .infinity, -1),
            target: macros(-2200, .nan, .infinity, -70),
        ))
        #expect(negativeAndNonFinite.status == .noTarget)
        assertClose(negativeAndNonFinite.eatenKcal, 0)
        assertClose(negativeAndNonFinite.targetKcal, 0)
        assertClose(negativeAndNonFinite.kcalProgress, 0)
        for macro in WidgetMacro.allCases {
            let entry = stat(negativeAndNonFinite, macro)
            #expect(entry.value == .eaten(0))
            assertClose(entry.eatenG, 0)
            assertClose(entry.targetG, 0)
            assertClose(entry.progress, 0)
        }
        assertProgressInvariants(negativeAndNonFinite)

        let nanKcal = try #require(makeLayout(eaten: macros(.nan, 0, 0, 0), target: canonicalTarget))
        #expect(nanKcal.status == .under(leftKcal: 2200))
        assertClose(nanKcal.eatenKcal, 0)
        assertClose(nanKcal.targetKcal, 2200)
        assertClose(nanKcal.kcalProgress, 0)
        assertProgressInvariants(nanKcal)

        let nanKcalTarget = try #require(makeLayout(
            eaten: canonicalEaten,
            target: macros(.nan, 140, 250, 70),
        ))
        #expect(nanKcalTarget.status == .noTarget)
        assertClose(nanKcalTarget.eatenKcal, 1560)
        assertClose(nanKcalTarget.targetKcal, 0)
        assertClose(nanKcalTarget.kcalProgress, 0)
        assertClose(stat(nanKcalTarget, .protein).eatenG, 92)
        assertClose(stat(nanKcalTarget, .protein).targetG, 140)
        assertClose(stat(nanKcalTarget, .protein).progress, 92.0 / 140.0)
        assertProgressInvariants(nanKcalTarget)
    }

    @Test func perMacroIndependence() throws {
        let carbOver = try #require(makeLayout(eaten: macros(1560, 92, 262, 48), target: canonicalTarget))
        #expect(carbOver.status == .under(leftKcal: 640))
        #expect(stat(carbOver, .carbs).value == .over(12))
        #expect(stat(carbOver, .protein).value == .left(48))
        #expect(stat(carbOver, .fat).value == .left(22))

        let noCalorieTarget = try #require(makeLayout(
            eaten: canonicalEaten,
            target: macros(0, 140, 250, 70),
        ))
        #expect(noCalorieTarget.status == .noTarget)
        #expect(stat(noCalorieTarget, .protein).value == .left(48))
        #expect(stat(noCalorieTarget, .carbs).value == .left(100))
        #expect(stat(noCalorieTarget, .fat).value == .left(22))
        assertClose(noCalorieTarget.kcalProgress, 0)
        assertClose(stat(noCalorieTarget, .protein).progress, 92.0 / 140.0)
        assertClose(stat(noCalorieTarget, .carbs).progress, 150.0 / 250.0)
        assertClose(stat(noCalorieTarget, .fat).progress, 48.0 / 70.0)
    }

    @Test func macroStatAtTargetIsLeftZero() throws {
        let layout = try requireLayout(eaten: macros(1560, 140, 150, 48), target: canonicalTarget)

        #expect(stat(layout, .protein).value == .left(0))
        #expect(stat(layout, .carbs).value == .left(100))
        #expect(stat(layout, .fat).value == .left(22))
        assertClose(stat(layout, .protein).eatenG, 140)
        assertClose(stat(layout, .protein).targetG, 140)
        assertClose(stat(layout, .protein).progress, 1)
    }

    @Test func ringoPoseReadsCaloriesAndProtein() throws {
        let target = canonicalTarget
        #expect(try requireLayout(eaten: macros(600, 0, 0, 0), target: target).ringoPose == .hungry)
        #expect(try requireLayout(eaten: macros(1560, 140, 0, 0), target: target).ringoPose == .strong)
        #expect(try requireLayout(eaten: macros(1560, 92, 250, 70), target: target).ringoPose == .eating)
        #expect(try requireLayout(eaten: macros(1560, 140, 0, 0), target: macros(0, 140, 250, 70)).ringoPose == .idle)
    }
}
