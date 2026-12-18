@testable import CalCo
import XCTest

final class WidgetDayLayoutTests: XCTestCase {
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
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws -> WidgetDayLayout {
        try XCTUnwrap(
            makeLayout(eaten: eaten, target: target, date: date),
            "Expected layout",
            file: file,
            line: line,
        )
    }

    private func assertClose(
        _ actual: Double,
        _ expected: Double,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        XCTAssertEqual(actual, expected, accuracy: 1e-9, file: file, line: line)
    }

    private func stat(
        _ layout: WidgetDayLayout,
        _ macro: WidgetMacro,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) -> WidgetDayLayout.Stat {
        // Converting every call site to a throwing helper is not trivially
        // mechanical, so record a failure and return a dummy stat instead of
        // force-unwrapping; subsequent assertions will also fail.
        guard let stat = layout.stats.first(where: { $0.macro == macro }) else {
            XCTFail("Missing stat for \(macro.rawValue)", file: file, line: line)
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
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        XCTAssertTrue(value.isFinite, file: file, line: line)
        XCTAssertGreaterThanOrEqual(value, 0, file: file, line: line)
    }

    private func assertProgressInvariants(
        _ layout: WidgetDayLayout,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        assertFiniteNonNegative(layout.eatenKcal, file: file, line: line)
        assertFiniteNonNegative(layout.targetKcal, file: file, line: line)
        assertFiniteNonNegative(layout.kcalProgress, file: file, line: line)
        XCTAssertLessThanOrEqual(layout.kcalProgress, 1, file: file, line: line)
        for entry in layout.stats {
            assertFiniteNonNegative(entry.eatenG, file: file, line: line)
            assertFiniteNonNegative(entry.targetG, file: file, line: line)
            assertFiniteNonNegative(entry.progress, file: file, line: line)
            XCTAssertLessThanOrEqual(entry.progress, 1, file: file, line: line)
            assertFiniteNonNegative(amount(entry.value), file: file, line: line)
        }
    }

    func testTypicalUnderGoal() throws {
        let layout = try requireLayout(eaten: canonicalEaten, target: canonicalTarget)

        XCTAssertEqual(layout.status, .under(leftKcal: 640))
        assertClose(layout.eatenKcal, 1560)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 1560.0 / 2200.0)
        XCTAssertEqual(layout.stats.map(\.macro), [.protein, .carbs, .fat])
        XCTAssertEqual(stat(layout, .protein).value, .left(48))
        XCTAssertEqual(stat(layout, .carbs).value, .left(100))
        XCTAssertEqual(stat(layout, .fat).value, .left(22))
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

    func testOverGoal() throws {
        let layout = try requireLayout(eaten: macros(2380, 92, 262, 48), target: canonicalTarget)

        XCTAssertEqual(layout.status, .over(byKcal: 180))
        assertClose(layout.eatenKcal, 2380)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 1)
        XCTAssertEqual(stat(layout, .carbs).value, .over(12))
        XCTAssertEqual(stat(layout, .protein).value, .left(48))
        XCTAssertEqual(stat(layout, .fat).value, .left(22))
        assertClose(stat(layout, .carbs).eatenG, 262)
        assertClose(stat(layout, .carbs).targetG, 250)
        assertClose(stat(layout, .carbs).progress, 1)
    }

    func testJustOverTargetCapsProgressAtOne() throws {
        let layout = try requireLayout(eaten: macros(2200.5, 140.5, 150, 48), target: canonicalTarget)

        XCTAssertEqual(layout.status, .over(byKcal: 0.5))
        assertClose(layout.kcalProgress, 1)
        XCTAssertEqual(stat(layout, .protein).value, .over(0.5))
        assertClose(stat(layout, .protein).progress, 1)
    }

    func testEmptyDay() throws {
        let layout = try requireLayout(eaten: macros(0, 0, 0, 0), target: canonicalTarget)

        XCTAssertEqual(layout.status, .under(leftKcal: 2200))
        assertClose(layout.eatenKcal, 0)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 0)
        XCTAssertEqual(stat(layout, .protein).value, .left(140))
        XCTAssertEqual(stat(layout, .carbs).value, .left(250))
        XCTAssertEqual(stat(layout, .fat).value, .left(70))
        let targets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
        for (macro, targetG) in targets {
            assertClose(stat(layout, macro).eatenG, 0)
            assertClose(stat(layout, macro).targetG, targetG)
            assertClose(stat(layout, macro).progress, 0)
        }
    }

    func testNoCalorieTargetWithAllTargetsZero() throws {
        let layout = try requireLayout(eaten: canonicalEaten, target: macros(0, 0, 0, 0))

        XCTAssertEqual(layout.status, .noTarget)
        assertClose(layout.eatenKcal, 1560)
        assertClose(layout.targetKcal, 0)
        assertClose(layout.kcalProgress, 0)
        XCTAssertEqual(stat(layout, .protein).value, .eaten(92))
        XCTAssertEqual(stat(layout, .carbs).value, .eaten(150))
        XCTAssertEqual(stat(layout, .fat).value, .eaten(48))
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

    func testKcalOnlyHasZeroMacroProgress() throws {
        let layout = try requireLayout(eaten: macros(800, 0, 0, 0), target: canonicalTarget)

        XCTAssertEqual(layout.status, .under(leftKcal: 1400))
        assertClose(layout.eatenKcal, 800)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 800.0 / 2200.0)
        XCTAssertEqual(stat(layout, .protein).value, .left(140))
        XCTAssertEqual(stat(layout, .carbs).value, .left(250))
        XCTAssertEqual(stat(layout, .fat).value, .left(70))
        let targets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
        for (macro, targetG) in targets {
            assertClose(stat(layout, macro).eatenG, 0)
            assertClose(stat(layout, macro).targetG, targetG)
            assertClose(stat(layout, macro).progress, 0)
        }
    }

    func testNilSummaryReturnsNil() {
        XCTAssertNil(WidgetDayLayout.make(summary: nil, today: todayString))
    }

    func testStaleAndFutureDatesRenderZeroEatenWithSameTargets() throws {
        for date in [DiaryDeleteTestFixture.history.formatted, DiaryDeleteTestFixture.today.addingDays(1).formatted] {
            let layout = try XCTUnwrap(makeLayout(eaten: canonicalEaten, target: canonicalTarget, date: date))
            XCTAssertEqual(layout.status, .under(leftKcal: 2200), "date \(date)")
            assertClose(layout.eatenKcal, 0)
            assertClose(layout.targetKcal, 2200)
            assertClose(layout.kcalProgress, 0)
            XCTAssertEqual(stat(layout, .protein).value, .left(140))
            XCTAssertEqual(stat(layout, .carbs).value, .left(250))
            XCTAssertEqual(stat(layout, .fat).value, .left(70))
            let targets: [(WidgetMacro, Double)] = [(.protein, 140), (.carbs, 250), (.fat, 70)]
            for (macro, targetG) in targets {
                assertClose(stat(layout, macro).eatenG, 0)
                assertClose(stat(layout, macro).targetG, targetG)
                assertClose(stat(layout, macro).progress, 0)
            }
        }
    }

    func testVersionMismatchReturnsNil() {
        for version in [0, 2] {
            XCTAssertNil(
                makeLayout(eaten: canonicalEaten, target: canonicalTarget, version: version),
                "version \(version)",
            )
        }
    }

    func testCalorieProgressAtGoalIsOneAndBothZero() throws {
        let atGoal = try XCTUnwrap(makeLayout(eaten: macros(2200, 92, 150, 48), target: canonicalTarget))
        XCTAssertEqual(atGoal.status, .under(leftKcal: 0))
        assertClose(atGoal.eatenKcal, 2200)
        assertClose(atGoal.targetKcal, 2200)
        assertClose(atGoal.kcalProgress, 1)

        let bothZero = try XCTUnwrap(makeLayout(eaten: macros(0, 0, 0, 0), target: macros(0, 0, 0, 0)))
        XCTAssertEqual(bothZero.status, .noTarget)
        assertClose(bothZero.kcalProgress, 0)
        XCTAssertEqual(stat(bothZero, .protein).value, .eaten(0))
        XCTAssertEqual(stat(bothZero, .carbs).value, .eaten(0))
        XCTAssertEqual(stat(bothZero, .fat).value, .eaten(0))
        for macro in WidgetMacro.allCases {
            assertClose(stat(bothZero, macro).eatenG, 0)
            assertClose(stat(bothZero, macro).targetG, 0)
            assertClose(stat(bothZero, macro).progress, 0)
        }
    }

    func testNonFiniteAndNegativeInputsClampToZero() throws {
        let layout = try XCTUnwrap(makeLayout(
            eaten: macros(600, .nan, 150, -10),
            target: canonicalTarget,
        ))

        XCTAssertEqual(layout.status, .under(leftKcal: 1600))
        assertClose(layout.eatenKcal, 600)
        assertClose(layout.targetKcal, 2200)
        assertClose(layout.kcalProgress, 600.0 / 2200.0)

        let protein = stat(layout, .protein)
        XCTAssertEqual(protein.value, .left(140))
        assertClose(protein.eatenG, 0)
        assertClose(protein.targetG, 140)
        assertClose(protein.progress, 0)

        let carbs = stat(layout, .carbs)
        XCTAssertEqual(carbs.value, .left(100))
        assertClose(carbs.eatenG, 150)
        assertClose(carbs.targetG, 250)
        assertClose(carbs.progress, 0.6)

        let fat = stat(layout, .fat)
        XCTAssertEqual(fat.value, .left(70))
        assertClose(fat.eatenG, 0)
        assertClose(fat.targetG, 70)
        assertClose(fat.progress, 0)
        assertProgressInvariants(layout)

        let negativeAndNonFinite = try XCTUnwrap(makeLayout(
            eaten: macros(-100, -5, .infinity, -1),
            target: macros(-2200, .nan, .infinity, -70),
        ))
        XCTAssertEqual(negativeAndNonFinite.status, .noTarget)
        assertClose(negativeAndNonFinite.eatenKcal, 0)
        assertClose(negativeAndNonFinite.targetKcal, 0)
        assertClose(negativeAndNonFinite.kcalProgress, 0)
        for macro in WidgetMacro.allCases {
            let entry = stat(negativeAndNonFinite, macro)
            XCTAssertEqual(entry.value, .eaten(0))
            assertClose(entry.eatenG, 0)
            assertClose(entry.targetG, 0)
            assertClose(entry.progress, 0)
        }
        assertProgressInvariants(negativeAndNonFinite)

        let nanKcal = try XCTUnwrap(makeLayout(eaten: macros(.nan, 0, 0, 0), target: canonicalTarget))
        XCTAssertEqual(nanKcal.status, .under(leftKcal: 2200))
        assertClose(nanKcal.eatenKcal, 0)
        assertClose(nanKcal.targetKcal, 2200)
        assertClose(nanKcal.kcalProgress, 0)
        assertProgressInvariants(nanKcal)

        let nanKcalTarget = try XCTUnwrap(makeLayout(
            eaten: canonicalEaten,
            target: macros(.nan, 140, 250, 70),
        ))
        XCTAssertEqual(nanKcalTarget.status, .noTarget)
        assertClose(nanKcalTarget.eatenKcal, 1560)
        assertClose(nanKcalTarget.targetKcal, 0)
        assertClose(nanKcalTarget.kcalProgress, 0)
        assertClose(stat(nanKcalTarget, .protein).eatenG, 92)
        assertClose(stat(nanKcalTarget, .protein).targetG, 140)
        assertClose(stat(nanKcalTarget, .protein).progress, 92.0 / 140.0)
        assertProgressInvariants(nanKcalTarget)
    }

    func testPerMacroIndependence() throws {
        let carbOver = try XCTUnwrap(makeLayout(eaten: macros(1560, 92, 262, 48), target: canonicalTarget))
        XCTAssertEqual(carbOver.status, .under(leftKcal: 640))
        XCTAssertEqual(stat(carbOver, .carbs).value, .over(12))
        XCTAssertEqual(stat(carbOver, .protein).value, .left(48))
        XCTAssertEqual(stat(carbOver, .fat).value, .left(22))

        let noCalorieTarget = try XCTUnwrap(makeLayout(
            eaten: canonicalEaten,
            target: macros(0, 140, 250, 70),
        ))
        XCTAssertEqual(noCalorieTarget.status, .noTarget)
        XCTAssertEqual(stat(noCalorieTarget, .protein).value, .left(48))
        XCTAssertEqual(stat(noCalorieTarget, .carbs).value, .left(100))
        XCTAssertEqual(stat(noCalorieTarget, .fat).value, .left(22))
        assertClose(noCalorieTarget.kcalProgress, 0)
        assertClose(stat(noCalorieTarget, .protein).progress, 92.0 / 140.0)
        assertClose(stat(noCalorieTarget, .carbs).progress, 150.0 / 250.0)
        assertClose(stat(noCalorieTarget, .fat).progress, 48.0 / 70.0)
    }

    func testMacroStatAtTargetIsLeftZero() throws {
        let layout = try requireLayout(eaten: macros(1560, 140, 150, 48), target: canonicalTarget)

        XCTAssertEqual(stat(layout, .protein).value, .left(0))
        XCTAssertEqual(stat(layout, .carbs).value, .left(100))
        XCTAssertEqual(stat(layout, .fat).value, .left(22))
        assertClose(stat(layout, .protein).eatenG, 140)
        assertClose(stat(layout, .protein).targetG, 140)
        assertClose(stat(layout, .protein).progress, 1)
    }
}
