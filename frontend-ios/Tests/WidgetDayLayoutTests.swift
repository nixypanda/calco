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

    private func assertSegments(
        _ layout: WidgetDayLayout,
        macros expectedMacros: [WidgetMacro?],
        fractions expectedFractions: [Double],
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        XCTAssertEqual(layout.segments.map(\.macro), expectedMacros, file: file, line: line)
        XCTAssertEqual(layout.segments.count, expectedFractions.count, file: file, line: line)
        for (segment, expected) in zip(layout.segments, expectedFractions) {
            assertClose(segment.fraction, expected, file: file, line: line)
        }
        let sum = layout.segments.reduce(0) { $0 + $1.fraction }
        let expectedSum = expectedFractions.reduce(0, +)
        assertClose(sum, expectedSum, file: file, line: line)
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
            return WidgetDayLayout.Stat(macro: macro, value: .left(0), kcal: 0)
        }
        return stat
    }

    private func amount(_ value: WidgetDayLayout.Stat.Value) -> Double {
        switch value {
        case let .left(amount), let .over(amount), let .eaten(amount):
            amount
        }
    }

    func testTypicalUnderGoal() throws {
        let layout = try requireLayout(eaten: canonicalEaten, target: canonicalTarget)

        XCTAssertEqual(layout.status, .under(leftKcal: 640))
        XCTAssertNil(layout.goalTickFraction)
        assertClose(layout.eatenKcal, 1560)
        assertClose(layout.targetKcal, 2200)

        let filled = 1560.0 / 2200.0
        assertSegments(
            layout,
            macros: [.protein, .carbs, .fat],
            fractions: [
                filled * (368.0 / 1400.0),
                filled * (600.0 / 1400.0),
                filled * (432.0 / 1400.0),
            ],
        )

        XCTAssertEqual(layout.stats.map(\.macro), [.protein, .carbs, .fat])
        XCTAssertEqual(stat(layout, .protein).value, .left(48))
        XCTAssertEqual(stat(layout, .carbs).value, .left(100))
        XCTAssertEqual(stat(layout, .fat).value, .left(22))
        assertClose(stat(layout, .protein).kcal, 368)
        assertClose(stat(layout, .carbs).kcal, 600)
        assertClose(stat(layout, .fat).kcal, 432)
    }

    func testOverGoal() throws {
        let layout = try requireLayout(eaten: macros(2380, 92, 262, 48), target: canonicalTarget)

        XCTAssertEqual(layout.status, .over(byKcal: 180))
        XCTAssertNotNil(layout.goalTickFraction)
        assertClose(layout.goalTickFraction ?? -1, 2200.0 / 2380.0)
        assertClose(layout.eatenKcal, 2380)
        assertClose(layout.targetKcal, 2200)
        XCTAssertEqual(stat(layout, .carbs).value, .over(12))
        XCTAssertEqual(stat(layout, .protein).value, .left(48))
        XCTAssertEqual(stat(layout, .fat).value, .left(22))
        // Over goal the bar is full (filled == 1), split by Atwater energy:
        // protein 4*92=368, carbs 4*262=1048, fat 9*48=432, total 1848.
        assertSegments(
            layout,
            macros: [.protein, .carbs, .fat],
            fractions: [368.0 / 1848.0, 1048.0 / 1848.0, 432.0 / 1848.0],
        )
        assertClose(layout.segments.reduce(0) { $0 + $1.fraction }, 1)
    }

    func testEmptyDay() throws {
        let layout = try requireLayout(eaten: macros(0, 0, 0, 0), target: canonicalTarget)

        XCTAssertEqual(layout.status, .under(leftKcal: 2200))
        XCTAssertNil(layout.goalTickFraction)
        XCTAssertTrue(layout.segments.isEmpty)
        assertClose(layout.eatenKcal, 0)
        assertClose(layout.targetKcal, 2200)
        XCTAssertEqual(stat(layout, .protein).value, .left(140))
        XCTAssertEqual(stat(layout, .carbs).value, .left(250))
        XCTAssertEqual(stat(layout, .fat).value, .left(70))
        for entry in layout.stats {
            assertClose(entry.kcal, 0)
        }
    }

    func testNoCalorieTargetWithAllTargetsZero() throws {
        let layout = try requireLayout(eaten: canonicalEaten, target: macros(0, 0, 0, 0))

        XCTAssertEqual(layout.status, .noTarget)
        XCTAssertNil(layout.goalTickFraction)
        assertClose(layout.segments.reduce(0) { $0 + $1.fraction }, 1)
        XCTAssertEqual(stat(layout, .protein).value, .eaten(92))
        XCTAssertEqual(stat(layout, .carbs).value, .eaten(150))
        XCTAssertEqual(stat(layout, .fat).value, .eaten(48))
    }

    func testKcalOnlyNeutralSegment() throws {
        let layout = try requireLayout(eaten: macros(800, 0, 0, 0), target: canonicalTarget)

        XCTAssertEqual(layout.status, .under(leftKcal: 1400))
        assertSegments(layout, macros: [nil], fractions: [800.0 / 2200.0])
        XCTAssertEqual(stat(layout, .protein).value, .left(140))
        XCTAssertEqual(stat(layout, .carbs).value, .left(250))
        XCTAssertEqual(stat(layout, .fat).value, .left(70))
        for entry in layout.stats {
            assertClose(entry.kcal, 0)
        }
    }

    func testNilSummaryReturnsNil() {
        XCTAssertNil(WidgetDayLayout.make(summary: nil, today: todayString))
    }

    func testStaleAndFutureDatesRenderZeroEatenWithSameTargets() throws {
        for date in [DiaryDeleteTestFixture.history.formatted, DiaryDeleteTestFixture.today.addingDays(1).formatted] {
            let layout = try XCTUnwrap(makeLayout(eaten: canonicalEaten, target: canonicalTarget, date: date))
            XCTAssertEqual(layout.status, .under(leftKcal: 2200), "date \(date)")
            XCTAssertNil(layout.goalTickFraction)
            XCTAssertTrue(layout.segments.isEmpty)
            assertClose(layout.eatenKcal, 0)
            assertClose(layout.targetKcal, 2200)
            XCTAssertEqual(stat(layout, .protein).value, .left(140))
            XCTAssertEqual(stat(layout, .carbs).value, .left(250))
            XCTAssertEqual(stat(layout, .fat).value, .left(70))
            for entry in layout.stats {
                assertClose(entry.kcal, 0)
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

    func testFractionSumsAtGoalAndBothZero() throws {
        struct Case {
            let name: String
            let eaten: WidgetDaySummary.Macros
            let target: WidgetDaySummary.Macros
            let expectedSum: Double
        }
        let cases: [Case] = [
            Case(name: "under", eaten: canonicalEaten, target: canonicalTarget, expectedSum: 1560.0 / 2200.0),
            Case(name: "over", eaten: macros(2380, 92, 262, 48), target: canonicalTarget, expectedSum: 1),
            Case(name: "empty with target", eaten: macros(0, 0, 0, 0), target: canonicalTarget, expectedSum: 0),
            Case(name: "no target", eaten: canonicalEaten, target: macros(0, 0, 0, 0), expectedSum: 1),
            Case(name: "at goal", eaten: macros(2200, 92, 150, 48), target: canonicalTarget, expectedSum: 1),
            Case(name: "both zero", eaten: macros(0, 0, 0, 0), target: macros(0, 0, 0, 0), expectedSum: 0),
        ]
        for entry in cases {
            let layout = try XCTUnwrap(
                makeLayout(eaten: entry.eaten, target: entry.target),
                entry.name,
            )
            let sum = layout.segments.reduce(0) { $0 + $1.fraction }
            assertClose(sum, entry.expectedSum)
            XCTAssertLessThanOrEqual(sum, 1 + 1e-9, entry.name)
        }

        let atGoal = try XCTUnwrap(makeLayout(eaten: macros(2200, 92, 150, 48), target: canonicalTarget))
        XCTAssertEqual(atGoal.status, .under(leftKcal: 0))
        XCTAssertNil(atGoal.goalTickFraction)

        let bothZero = try XCTUnwrap(makeLayout(eaten: macros(0, 0, 0, 0), target: macros(0, 0, 0, 0)))
        XCTAssertEqual(bothZero.status, .noTarget)
        XCTAssertTrue(bothZero.segments.isEmpty)
        XCTAssertNil(bothZero.goalTickFraction)
        XCTAssertEqual(stat(bothZero, .protein).value, .eaten(0))
        XCTAssertEqual(stat(bothZero, .carbs).value, .eaten(0))
        XCTAssertEqual(stat(bothZero, .fat).value, .eaten(0))
    }

    func testNegativeAndNaNInputsClamp() throws {
        let layout = try XCTUnwrap(makeLayout(
            eaten: macros(600, .nan, 150, -10),
            target: canonicalTarget,
        ))

        assertSegments(layout, macros: [.carbs], fractions: [600.0 / 2200.0])
        assertClose(layout.eatenKcal, 600)
        XCTAssertEqual(stat(layout, .protein).value, .left(140))
        XCTAssertEqual(stat(layout, .carbs).value, .left(100))
        XCTAssertEqual(stat(layout, .fat).value, .left(70))
        assertClose(stat(layout, .protein).kcal, 0)
        assertClose(stat(layout, .carbs).kcal, 600)
        assertClose(stat(layout, .fat).kcal, 0)

        func assertFiniteNonNegative(_ value: Double) {
            XCTAssertTrue(value.isFinite)
            XCTAssertGreaterThanOrEqual(value, 0)
        }
        assertFiniteNonNegative(layout.eatenKcal)
        assertFiniteNonNegative(layout.targetKcal)
        for segment in layout.segments {
            assertFiniteNonNegative(segment.fraction)
        }
        if let tick = layout.goalTickFraction {
            assertFiniteNonNegative(tick)
        }
        for entry in layout.stats {
            assertFiniteNonNegative(entry.kcal)
            assertFiniteNonNegative(amount(entry.value))
        }

        let negative = try XCTUnwrap(makeLayout(
            eaten: macros(-100, -5, .infinity, -1),
            target: macros(-2200, -140, -250, -70),
        ))
        XCTAssertEqual(negative.status, .noTarget)
        assertClose(negative.eatenKcal, 0)
        assertClose(negative.targetKcal, 0)
        XCTAssertTrue(negative.segments.isEmpty)
        XCTAssertNil(negative.goalTickFraction)
        for entry in negative.stats {
            XCTAssertEqual(entry.value, .eaten(0))
            assertClose(entry.kcal, 0)
        }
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
        assertClose(noCalorieTarget.segments.reduce(0) { $0 + $1.fraction }, 1)
    }

    func testAtwaterProportionsIndependentOfLoggedKcal() throws {
        let full = try XCTUnwrap(makeLayout(eaten: canonicalEaten, target: canonicalTarget))
        let half = try XCTUnwrap(makeLayout(eaten: macros(780, 92, 150, 48), target: canonicalTarget))

        XCTAssertEqual(full.segments.map(\.macro), half.segments.map(\.macro))
        let fullSum = full.segments.reduce(0) { $0 + $1.fraction }
        let halfSum = half.segments.reduce(0) { $0 + $1.fraction }
        assertClose(fullSum, 1560.0 / 2200.0)
        assertClose(halfSum, 780.0 / 2200.0)
        for (fullSegment, halfSegment) in zip(full.segments, half.segments) {
            assertClose(fullSegment.fraction / fullSum, halfSegment.fraction / halfSum)
            assertClose(halfSegment.fraction, fullSegment.fraction / 2)
        }
    }

    func testZeroProteinSegmentOmittedOrderPreserved() throws {
        let layout = try requireLayout(eaten: macros(1560, 0, 150, 48), target: canonicalTarget)

        let filled = 1560.0 / 2200.0
        assertSegments(
            layout,
            macros: [.carbs, .fat],
            fractions: [
                filled * (600.0 / 1032.0),
                filled * (432.0 / 1032.0),
            ],
        )
        XCTAssertEqual(stat(layout, .protein).value, .left(140))
        assertClose(stat(layout, .protein).kcal, 0)
    }

    func testMacroStatAtTargetIsLeftZero() throws {
        let layout = try requireLayout(eaten: macros(1560, 140, 150, 48), target: canonicalTarget)

        XCTAssertEqual(stat(layout, .protein).value, .left(0))
        XCTAssertEqual(stat(layout, .carbs).value, .left(100))
        XCTAssertEqual(stat(layout, .fat).value, .left(22))
        assertClose(stat(layout, .protein).kcal, 560)
    }

    func testZeroCarbsAndZeroFatSegmentsAreOmitted() throws {
        let filled = 1560.0 / 2200.0

        let noCarbs = try requireLayout(eaten: macros(1560, 92, 0, 48), target: canonicalTarget)
        assertSegments(
            noCarbs,
            macros: [.protein, .fat],
            fractions: [filled * (368.0 / 800.0), filled * (432.0 / 800.0)],
        )

        let noFat = try requireLayout(eaten: macros(1560, 92, 150, 0), target: canonicalTarget)
        assertSegments(
            noFat,
            macros: [.protein, .carbs],
            fractions: [filled * (368.0 / 968.0), filled * (600.0 / 968.0)],
        )
    }

    func testNoTargetWithKcalOnlyHasSingleFullNeutralSegment() throws {
        let layout = try requireLayout(eaten: macros(800, 0, 0, 0), target: macros(0, 0, 0, 0))

        XCTAssertEqual(layout.status, .noTarget)
        XCTAssertNil(layout.goalTickFraction)
        assertSegments(layout, macros: [nil], fractions: [1.0])
        XCTAssertEqual(stat(layout, .protein).value, .eaten(0))
        XCTAssertEqual(stat(layout, .carbs).value, .eaten(0))
        XCTAssertEqual(stat(layout, .fat).value, .eaten(0))
    }
}
