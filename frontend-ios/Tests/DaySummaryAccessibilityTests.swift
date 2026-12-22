@testable import CalCo
import Foundation
import Testing

final class DaySummaryAccessibilityTests {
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
        sourceLocation: SourceLocation = #_sourceLocation,
    ) throws -> WidgetDayLayout {
        let summary = WidgetDaySummary(
            version: WidgetDaySummary.schemaVersion,
            date: today,
            generatedAt: Date(timeIntervalSince1970: 0),
            eaten: eaten,
            target: target ?? self.target,
        )
        return try #require(WidgetDayLayout.make(summary: summary, today: today), sourceLocation: sourceLocation)
    }

    // MARK: - Label

    @Test func labelStartsWithTodayAndNamesEachMacroOnce() throws {
        for eaten in allCases {
            let label = try DaySummaryAccessibility.label(for: layout(eaten))
            #expect(label.hasPrefix("Today"), Comment(rawValue: label))
            for macro in WidgetMacro.allCases {
                let name = DaySummaryAccessibility.macroName(macro)
                let occurrences = label.components(separatedBy: name).count - 1
                #expect(occurrences == 1, "\(name) in \(label)")
            }
        }
    }

    @Test func labelIncludesEachMacroValueAndTarget() throws {
        let under = try DaySummaryAccessibility.label(for: layout(case30))
        #expect(under.contains("84 grams left / 120 g"), Comment(rawValue: under))
        #expect(under.contains("175 grams left / 250 g"), Comment(rawValue: under))
        #expect(under.contains("49 grams left / 70 g"), Comment(rawValue: under))

        let over = try DaySummaryAccessibility.label(for: layout(over350))
        #expect(over.contains("12 grams over / 120 g"), Comment(rawValue: over))
        #expect(over.contains("20 grams over / 250 g"), Comment(rawValue: over))
        #expect(over.contains("10 grams over / 70 g"), Comment(rawValue: over))
    }

    @Test func labelMacroWithNoTargetReadsEaten() throws {
        let noTargets = WidgetDaySummary.Macros(kcal: 800, proteinG: 40, carbsG: 60, fatG: 20)
        let layout = try layout(noTargets, target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0))
        let label = DaySummaryAccessibility.label(for: layout)
        #expect(label.contains("Protein 40 grams eaten"), Comment(rawValue: label))
        #expect(label.contains("Carbs 60 grams eaten"), Comment(rawValue: label))
        #expect(label.contains("Fat 20 grams eaten"), Comment(rawValue: label))
        #expect(!label.contains("0 left"), Comment(rawValue: label))
    }

    // MARK: - Calorie text

    @Test func underReadsOfTargetAndLeft() throws {
        let thirty = try DaySummaryAccessibility.calorieText(for: layout(case30))
        #expect(thirty.contains("600 of 2,000"), Comment(rawValue: thirty))
        #expect(thirty.contains("1,400 left"), Comment(rawValue: thirty))
        #expect(!thirty.contains("over"), Comment(rawValue: thirty))

        let sixtySeven = try DaySummaryAccessibility.calorieText(for: layout(case67))
        #expect(sixtySeven.contains("660 left"), Comment(rawValue: sixtySeven))
    }

    @Test func onTargetNeverReadsLeftOrOver() throws {
        for kcal in [2000.0, 2050.0] {
            let eaten = WidgetDaySummary.Macros(kcal: kcal, proteinG: 108, carbsG: 210, fatG: 65)
            let text = try DaySummaryAccessibility.calorieText(for: layout(eaten))
            #expect(text.localizedCaseInsensitiveContains("on target"), Comment(rawValue: text))
            #expect(!text.contains("left"), Comment(rawValue: text))
            #expect(!text.contains("over"), Comment(rawValue: text))
        }
    }

    @Test func overReadsOverNeverLeft() throws {
        let threeFifty = try DaySummaryAccessibility.calorieText(for: layout(over350))
        #expect(threeFifty.contains("350 over"), Comment(rawValue: threeFifty))
        #expect(!threeFifty.contains("left"), Comment(rawValue: threeFifty))

        let elevenHundred = try DaySummaryAccessibility.calorieText(for: layout(over1100))
        #expect(elevenHundred.contains("1,100 over"), Comment(rawValue: elevenHundred))
        #expect(!elevenHundred.contains("left"), Comment(rawValue: elevenHundred))
    }

    @Test func overCountsFromTheToleranceBandNotTheTarget() throws {
        // Target 2,000 has a 50 kcal tolerance, so 2,400 is 350 over, not 400.
        #expect(CalorieStatus.calorieTolerance(2000) == 50)
        #expect(try DaySummaryAccessibility.calorieText(for: layout(over350)).contains("350 over"))
    }

    // MARK: - Ringo over mapping

    @Test func ringoOverMappingPinsToleranceEdges() {
        #expect(overState(2049) == nil)
        #expect(overState(2050) == nil)

        #expect(overState(2051)?.kcal == 1)
        #expect(overState(2051)?.band == 1)

        let justUnderStuffed = overState(3049)
        #expect(justUnderStuffed?.kcal == 999)
        #expect(abs(CalorieStatus.ringoFat(overKcal: justUnderStuffed?.kcal ?? 0) - 0.999) <= 1e-12)
        #expect(!CalorieStatus.isStuffed(overKcal: justUnderStuffed?.kcal ?? 0))

        let stuffed = overState(3050)
        #expect(stuffed?.kcal == 1000)
        #expect(CalorieStatus.ringoFat(overKcal: stuffed?.kcal ?? 0) == 1)
        #expect(CalorieStatus.isStuffed(overKcal: stuffed?.kcal ?? 0))
    }

    private func overState(_ kcal: Double) -> (band: Int, kcal: Double)? {
        guard case let .over(band, overKcal) = CalorieStatus.calorieStatus(eaten: kcal, target: 2000) else {
            return nil
        }
        return (band, overKcal)
    }

    // MARK: - Numbers

    @Test func numbersAreGroupedAndNeverNonFiniteOrNegativeZero() {
        #expect(DaySummaryAccessibility.number(2000) == "2,000")
        #expect(DaySummaryAccessibility.number(1100) == "1,100")
        #expect(DaySummaryAccessibility.number(0.4) == "0")
        #expect(DaySummaryAccessibility.number(-0.0) == "0")
        #expect(DaySummaryAccessibility.number(.nan) == "0")
        #expect(DaySummaryAccessibility.number(.infinity) == "0")
        #expect(DaySummaryAccessibility.number(-.infinity) == "0")
    }

    @Test func labelsNeverContainNaNInfinityOrNegativeZero() throws {
        for eaten in allCases {
            let label = try DaySummaryAccessibility.label(for: layout(eaten))
            for banned in ["NaN", "nan", "inf", "-0"] {
                #expect(!label.contains(banned), "\(banned) in \(label)")
            }
        }
    }

    // MARK: - Value, status and legend

    @Test func valueDescribesLeftOverAndEaten() {
        #expect(
            DaySummaryAccessibility.value(.left(48)) ==
                String(format: String(localized: "widget.daySummary.a11y.gramsLeft"), "48"),
        )
        #expect(
            DaySummaryAccessibility.value(.over(12)) ==
                String(format: String(localized: "widget.daySummary.a11y.gramsOver"), "12"),
        )
        #expect(
            DaySummaryAccessibility.value(.eaten(92)) ==
                String(format: String(localized: "widget.daySummary.a11y.gramsEaten"), "92"),
        )
    }

    @Test func testStatusText() throws {
        #expect(try (DaySummaryAccessibility.statusText(for: layout(case30))) == "1,400 kcal left")
        #expect(try (DaySummaryAccessibility.statusText(for: layout(onTarget))) == "On target")
        #expect(try (DaySummaryAccessibility.statusText(for: layout(over350))) == "350 kcal over")
        #expect(try (DaySummaryAccessibility.statusText(for: layout(over1100))) == "1,100 kcal over")

        let noTarget = WidgetDaySummary.Macros(kcal: 800, proteinG: 40, carbsG: 60, fatG: 20)
        let noTargetLayout = try layout(
            noTarget,
            target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
        )
        #expect(DaySummaryAccessibility.statusText(for: noTargetLayout) == "800 kcal")
    }

    @Test func macroInitials() {
        #expect([WidgetMacro.protein, .carbs, .fat].map(DaySummaryAccessibility.macroInitial) == ["P", "C", "F"])
    }

    @Test func macroAmountUsesSpacedTargetAndPlainGrams() {
        #expect(DaySummaryAccessibility.macroAmount(eatenG: 108, targetG: 120) == "108 / 120 g")
        #expect(DaySummaryAccessibility.macroAmount(eatenG: 48, targetG: 0) == "48 g")
    }
}
