@testable import CalCo
import XCTest

final class DaySummaryAccessibilityTests: XCTestCase {
    private let today = "2026-12-03"
    private let target = WidgetDaySummary.Macros(kcal: 2000, proteinG: 120, carbsG: 250, fatG: 70)

    private let case30 = WidgetDaySummary.Macros(kcal: 600, proteinG: 36, carbsG: 75, fatG: 21)
    private let case67 = WidgetDaySummary.Macros(kcal: 1340, proteinG: 80, carbsG: 168, fatG: 47)
    private let onTarget = WidgetDaySummary.Macros(kcal: 2000, proteinG: 108, carbsG: 210, fatG: 65)
    private let over350 = WidgetDaySummary.Macros(kcal: 2400, proteinG: 132, carbsG: 270, fatG: 80)
    private let over1100 = WidgetDaySummary.Macros(kcal: 3150, proteinG: 150, carbsG: 300, fatG: 95)

    private var allCases: [WidgetDaySummary.Macros] {
        [case30, case67, onTarget, over350, over1100]
    }

    private func layout(
        _ eaten: WidgetDaySummary.Macros,
        target: WidgetDaySummary.Macros? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws -> WidgetDayLayout {
        let summary = WidgetDaySummary(
            version: WidgetDaySummary.schemaVersion,
            date: today,
            generatedAt: Date(timeIntervalSince1970: 0),
            eaten: eaten,
            target: target ?? self.target,
        )
        return try XCTUnwrap(WidgetDayLayout.make(summary: summary, today: today), file: file, line: line)
    }

    // MARK: - Label

    func testLabelStartsWithTodayAndNamesEachMacroOnce() throws {
        for eaten in allCases {
            let label = try DaySummaryAccessibility.label(for: layout(eaten))
            XCTAssertTrue(label.hasPrefix("Today"), label)
            for macro in WidgetMacro.allCases {
                let name = DaySummaryAccessibility.macroName(macro)
                let occurrences = label.components(separatedBy: name).count - 1
                XCTAssertEqual(occurrences, 1, "\(name) in \(label)")
            }
        }
    }

    func testLabelIncludesEachMacroValueAndTarget() throws {
        let under = try DaySummaryAccessibility.label(for: layout(case30))
        XCTAssertTrue(under.contains("84 grams left / 120 g"), under)
        XCTAssertTrue(under.contains("175 grams left / 250 g"), under)
        XCTAssertTrue(under.contains("49 grams left / 70 g"), under)

        let over = try DaySummaryAccessibility.label(for: layout(over350))
        XCTAssertTrue(over.contains("12 grams over / 120 g"), over)
        XCTAssertTrue(over.contains("20 grams over / 250 g"), over)
        XCTAssertTrue(over.contains("10 grams over / 70 g"), over)
    }

    func testLabelMacroWithNoTargetReadsEaten() throws {
        let noTargets = WidgetDaySummary.Macros(kcal: 800, proteinG: 40, carbsG: 60, fatG: 20)
        let layout = try layout(noTargets, target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0))
        let label = DaySummaryAccessibility.label(for: layout)
        XCTAssertTrue(label.contains("Protein 40 grams eaten"), label)
        XCTAssertTrue(label.contains("Carbs 60 grams eaten"), label)
        XCTAssertTrue(label.contains("Fat 20 grams eaten"), label)
        XCTAssertFalse(label.contains("0 left"), label)
    }

    // MARK: - Calorie text

    func testUnderReadsOfTargetAndLeft() throws {
        let thirty = try DaySummaryAccessibility.calorieText(for: layout(case30))
        XCTAssertTrue(thirty.contains("600 of 2,000"), thirty)
        XCTAssertTrue(thirty.contains("1,400 left"), thirty)
        XCTAssertFalse(thirty.contains("over"), thirty)

        let sixtySeven = try DaySummaryAccessibility.calorieText(for: layout(case67))
        XCTAssertTrue(sixtySeven.contains("660 left"), sixtySeven)
    }

    func testOnTargetNeverReadsLeftOrOver() throws {
        for kcal in [2000.0, 2050.0] {
            let eaten = WidgetDaySummary.Macros(kcal: kcal, proteinG: 108, carbsG: 210, fatG: 65)
            let text = try DaySummaryAccessibility.calorieText(for: layout(eaten))
            XCTAssertTrue(text.localizedCaseInsensitiveContains("on target"), text)
            XCTAssertFalse(text.contains("left"), text)
            XCTAssertFalse(text.contains("over"), text)
        }
    }

    func testOverReadsOverNeverLeft() throws {
        let threeFifty = try DaySummaryAccessibility.calorieText(for: layout(over350))
        XCTAssertTrue(threeFifty.contains("350 over"), threeFifty)
        XCTAssertFalse(threeFifty.contains("left"), threeFifty)

        let elevenHundred = try DaySummaryAccessibility.calorieText(for: layout(over1100))
        XCTAssertTrue(elevenHundred.contains("1,100 over"), elevenHundred)
        XCTAssertFalse(elevenHundred.contains("left"), elevenHundred)
    }

    func testOverCountsFromTheToleranceBandNotTheTarget() throws {
        // Target 2,000 has a 50 kcal tolerance, so 2,400 is 350 over, not 400.
        XCTAssertEqual(CalorieStatus.calorieTolerance(2000), 50)
        XCTAssertTrue(try DaySummaryAccessibility.calorieText(for: layout(over350)).contains("350 over"))
    }

    // MARK: - Ringo over mapping

    func testRingoOverMappingPinsToleranceEdges() {
        XCTAssertNil(overState(2049))
        XCTAssertNil(overState(2050))

        XCTAssertEqual(overState(2051)?.kcal, 1)
        XCTAssertEqual(overState(2051)?.band, 1)

        let justUnderStuffed = overState(3049)
        XCTAssertEqual(justUnderStuffed?.kcal, 999)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: justUnderStuffed?.kcal ?? 0), 0.999, accuracy: 1e-12)
        XCTAssertFalse(CalorieStatus.isStuffed(overKcal: justUnderStuffed?.kcal ?? 0))

        let stuffed = overState(3050)
        XCTAssertEqual(stuffed?.kcal, 1000)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: stuffed?.kcal ?? 0), 1)
        XCTAssertTrue(CalorieStatus.isStuffed(overKcal: stuffed?.kcal ?? 0))
    }

    private func overState(_ kcal: Double) -> (band: Int, kcal: Double)? {
        guard case let .over(band, overKcal) = CalorieStatus.calorieStatus(eaten: kcal, target: 2000) else {
            return nil
        }
        return (band, overKcal)
    }

    // MARK: - Numbers

    func testNumbersAreGroupedAndNeverNonFiniteOrNegativeZero() {
        XCTAssertEqual(DaySummaryAccessibility.number(2000), "2,000")
        XCTAssertEqual(DaySummaryAccessibility.number(1100), "1,100")
        XCTAssertEqual(DaySummaryAccessibility.number(0.4), "0")
        XCTAssertEqual(DaySummaryAccessibility.number(-0.0), "0")
        XCTAssertEqual(DaySummaryAccessibility.number(.nan), "0")
        XCTAssertEqual(DaySummaryAccessibility.number(.infinity), "0")
        XCTAssertEqual(DaySummaryAccessibility.number(-.infinity), "0")
    }

    func testLabelsNeverContainNaNInfinityOrNegativeZero() throws {
        for eaten in allCases {
            let label = try DaySummaryAccessibility.label(for: layout(eaten))
            for banned in ["NaN", "nan", "inf", "-0"] {
                XCTAssertFalse(label.contains(banned), "\(banned) in \(label)")
            }
        }
    }

    // MARK: - Value, status and legend

    func testValueDescribesLeftOverAndEaten() {
        XCTAssertEqual(
            DaySummaryAccessibility.value(.left(48)),
            String(format: String(localized: "widget.daySummary.a11y.gramsLeft"), "48"),
        )
        XCTAssertEqual(
            DaySummaryAccessibility.value(.over(12)),
            String(format: String(localized: "widget.daySummary.a11y.gramsOver"), "12"),
        )
        XCTAssertEqual(
            DaySummaryAccessibility.value(.eaten(92)),
            String(format: String(localized: "widget.daySummary.a11y.gramsEaten"), "92"),
        )
    }

    func testStatusText() throws {
        XCTAssertEqual(try DaySummaryAccessibility.statusText(for: layout(case30)), "1,400 kcal left")
        XCTAssertEqual(try DaySummaryAccessibility.statusText(for: layout(onTarget)), "On target")
        XCTAssertEqual(try DaySummaryAccessibility.statusText(for: layout(over350)), "350 kcal over")
        XCTAssertEqual(try DaySummaryAccessibility.statusText(for: layout(over1100)), "1,100 kcal over")

        let noTarget = WidgetDaySummary.Macros(kcal: 800, proteinG: 40, carbsG: 60, fatG: 20)
        let noTargetLayout = try layout(
            noTarget,
            target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
        )
        XCTAssertEqual(DaySummaryAccessibility.statusText(for: noTargetLayout), "800 kcal")
    }

    func testMacroAmountUsesSpacedTargetAndPlainGrams() {
        XCTAssertEqual(DaySummaryAccessibility.macroAmount(eatenG: 108, targetG: 120), "108 / 120 g")
        XCTAssertEqual(DaySummaryAccessibility.macroAmount(eatenG: 48, targetG: 0), "48 g")
    }
}
