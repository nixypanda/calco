@testable import CalCo
import Foundation
import Testing

final class ProgressLevelTests {
    // MARK: - level(value:target:)

    @Test func levelBoundariesAtSmallTarget() {
        let target = 200.0
        #expect(ProgressLevel.level(value: 99.98, target: target) == .far)
        #expect(ProgressLevel.level(value: 100, target: target) == .mid)
        #expect(ProgressLevel.level(value: 179.98, target: target) == .mid)
        #expect(ProgressLevel.level(value: 180, target: target) == .almost)
        #expect(ProgressLevel.level(value: 199.98, target: target) == .almost)
        #expect(ProgressLevel.level(value: 200, target: target) == .met)
    }

    @Test func levelBoundariesAtLargeTargetProveRatio() {
        let target = 10000.0
        #expect(ProgressLevel.level(value: 4999, target: target) == .far)
        #expect(ProgressLevel.level(value: 5000, target: target) == .mid)
        #expect(ProgressLevel.level(value: 8999, target: target) == .mid)
        #expect(ProgressLevel.level(value: 9000, target: target) == .almost)
        #expect(ProgressLevel.level(value: 9999, target: target) == .almost)
        #expect(ProgressLevel.level(value: 10000, target: target) == .met)
    }

    @Test func levelJustBelowOneIsAlmost() {
        #expect(ProgressLevel.level(value: 199.999, target: 200) == .almost)
    }

    @Test func levelForgivesFloatingPointSums() {
        let sum = 1.1 + 72.6 + 46.3
        #expect(sum < 120)
        #expect(ProgressLevel.level(value: sum, target: 120) == .met)
        #expect(ProgressLevel.level(value: sum, target: 240) == .mid)
    }

    @Test func levelZeroAndBeyond() {
        #expect(ProgressLevel.level(value: 0, target: 200) == .far)
        #expect(ProgressLevel.level(value: 250, target: 200) == .met)
    }

    @Test func levelMissingTargetIsFar() {
        #expect(ProgressLevel.level(value: 100, target: 0) == .far)
        #expect(ProgressLevel.level(value: 100, target: -1) == .far)
        #expect(ProgressLevel.level(value: 100, target: .nan) == .far)
        #expect(ProgressLevel.level(value: 100, target: .infinity) == .far)
        #expect(ProgressLevel.level(value: 100, target: -.infinity) == .far)
    }

    @Test func levelNonFiniteValue() {
        #expect(ProgressLevel.level(value: .nan, target: 200) == .far)
        #expect(ProgressLevel.level(value: -.infinity, target: 200) == .far)
        // Matches the web Ui.Level: an infinite value against a real target is met.
        #expect(ProgressLevel.level(value: .infinity, target: 200) == .met)
    }

    // MARK: - calorieTolerance

    @Test func calorieToleranceClampsToThirtyThroughSeventyFive() {
        #expect(CalorieStatus.calorieTolerance(1000) == 30)
        #expect(CalorieStatus.calorieTolerance(1199) == 30)
        #expect(CalorieStatus.calorieTolerance(1200) == 30)
        #expect(CalorieStatus.calorieTolerance(2000) == 50)
        #expect(CalorieStatus.calorieTolerance(3000) == 75)
        #expect(CalorieStatus.calorieTolerance(4000) == 75)
    }

    @Test func calorieToleranceNonFiniteTargetFallsBackToMinimum() {
        #expect(CalorieStatus.calorieTolerance(.nan) == 30)
        #expect(CalorieStatus.calorieTolerance(.infinity) == 30)
        #expect(CalorieStatus.calorieTolerance(-.infinity) == 30)
    }

    // MARK: - calorieStatus

    @Test func calorieStatusToleranceEdgesAreInclusive() {
        assertUnder(CalorieStatus.calorieStatus(eaten: 1949.999, target: 2000), .almost, 50.001)
        assertOnTarget(CalorieStatus.calorieStatus(eaten: 1950, target: 2000))
        assertOnTarget(CalorieStatus.calorieStatus(eaten: 2050, target: 2000))
        assertOver(CalorieStatus.calorieStatus(eaten: 2050.001, target: 2000), band: 1, kcal: 0.001)
    }

    @Test func calorieStatusUnderLevelsAndRemaining() {
        assertUnder(CalorieStatus.calorieStatus(eaten: 1000, target: 2000), .mid, 1000)
        assertUnder(CalorieStatus.calorieStatus(eaten: 600, target: 2000), .far, 1400)
        assertUnder(CalorieStatus.calorieStatus(eaten: 0, target: 2000), .far, 2000)
        assertUnder(CalorieStatus.calorieStatus(eaten: -100, target: 2000), .far, 2100)
    }

    @Test func calorieStatusMissingTargetIsUnderFarZero() {
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: 0), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: -1), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: .nan), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: .infinity), .far, 0)
    }

    @Test func calorieStatusNonFiniteEatenNeverReadsAsSuccess() {
        assertUnder(CalorieStatus.calorieStatus(eaten: .nan, target: 2000), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: .infinity, target: 2000), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: -.infinity, target: 2000), .far, 0)
    }

    @Test func calorieStatusOverBands() {
        // Target 2000 has a 50 kcal tolerance, so over kcal counts from 2050.
        assertOver(CalorieStatus.calorieStatus(eaten: 2449, target: 2000), band: 1, kcal: 399)
        assertOver(CalorieStatus.calorieStatus(eaten: 2449.999, target: 2000), band: 1, kcal: 399.999)
        assertOver(CalorieStatus.calorieStatus(eaten: 2450, target: 2000), band: 2, kcal: 400)
        assertOver(CalorieStatus.calorieStatus(eaten: 2849, target: 2000), band: 2, kcal: 799)
        assertOver(CalorieStatus.calorieStatus(eaten: 2850, target: 2000), band: 3, kcal: 800)
        assertOver(CalorieStatus.calorieStatus(eaten: 3049, target: 2000), band: 3, kcal: 999)
        assertOver(CalorieStatus.calorieStatus(eaten: 3050, target: 2000), band: 3, kcal: 1000)
    }

    // MARK: - ringoFat / isStuffed

    @Test func ringoFatClampsToUnitRange() {
        #expect(CalorieStatus.ringoFat(overKcal: -1) == 0)
        #expect(CalorieStatus.ringoFat(overKcal: 0) == 0)
        #expect(abs(CalorieStatus.ringoFat(overKcal: 250) - 0.25) <= 1e-12)
        #expect(abs(CalorieStatus.ringoFat(overKcal: 999) - 0.999) <= 1e-12)
        #expect(CalorieStatus.ringoFat(overKcal: 1000) == 1)
        #expect(CalorieStatus.ringoFat(overKcal: 1500) == 1)
    }

    @Test func ringoFatNonFiniteInput() {
        #expect(CalorieStatus.ringoFat(overKcal: .nan) == 0)
        #expect(CalorieStatus.ringoFat(overKcal: .infinity) == 1)
        #expect(CalorieStatus.ringoFat(overKcal: -.infinity) == 0)
    }

    @Test func isStuffedAtOneThousand() {
        #expect(!CalorieStatus.isStuffed(overKcal: 999.999))
        #expect(CalorieStatus.isStuffed(overKcal: 1000))
        #expect(CalorieStatus.isStuffed(overKcal: 1001))
        #expect(!CalorieStatus.isStuffed(overKcal: .nan))
        #expect(CalorieStatus.isStuffed(overKcal: .infinity))
    }

    // MARK: - Helpers

    private func assertUnder(
        _ status: CalorieStatus,
        _ expectedLevel: ProgressLevel,
        _ expectedRemaining: Double,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        guard case let .under(level, remaining) = status else {
            Issue.record("expected under, got \(status)", sourceLocation: sourceLocation)
            return
        }
        #expect(level == expectedLevel, sourceLocation: sourceLocation)
        #expect(abs(remaining - expectedRemaining) <= 1e-9, sourceLocation: sourceLocation)
    }

    private func assertOnTarget(
        _ status: CalorieStatus,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        guard case .onTarget = status else {
            Issue.record("expected onTarget, got \(status)", sourceLocation: sourceLocation)
            return
        }
    }

    private func assertOver(
        _ status: CalorieStatus,
        band: Int,
        kcal: Double,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        guard case let .over(actualBand, actualKcal) = status else {
            Issue.record("expected over, got \(status)", sourceLocation: sourceLocation)
            return
        }
        #expect(actualBand == band, sourceLocation: sourceLocation)
        #expect(abs(actualKcal - kcal) <= 1e-9, sourceLocation: sourceLocation)
    }

    // MARK: - ringoPose

    private func pose(
        _ eaten: Double,
        protein: Double = 0,
        target: Double = 2000,
        proteinTarget: Double = 120,
        isToday: Bool = true,
    ) -> RingoPose {
        CalorieStatus.ringoPose(
            calories: (eaten, target),
            protein: (protein, proteinTarget),
            isToday: isToday,
        )
    }

    @Test func ringoPoseFollowsCaloriesFirst() {
        #expect(pose(0) == .hungry)
        #expect(pose(999, protein: 120) == .hungry)
        #expect(pose(1000, protein: 119) == .eating)
        #expect(pose(1000, protein: 120) == .strong)
        #expect(pose(2050, protein: 120) == .strong)
        #expect(pose(2051, protein: 120) == .idle)
        #expect(pose(3049, protein: 120) == .idle)
        #expect(pose(3050, protein: 120) == .stuffed)
    }

    @Test func ringoPoseShowsTheNewMoodsOnlyToday() {
        #expect(pose(600, isToday: false) == .idle)
        #expect(pose(1500, protein: 120, isToday: false) == .idle)
        #expect(pose(3050, isToday: false) == .stuffed)
    }

    @Test func ringoPoseStaysCalmWithoutGoalsOrData() {
        for missing in [0.0, -1, .infinity, .nan] {
            #expect(pose(500, protein: 120, target: missing) == .idle, "target \(missing)")
            #expect(pose(1500, protein: 120, proteinTarget: missing) == .eating, "protein target \(missing)")
        }
        #expect(pose(.nan, protein: 120) == .idle)
        #expect(pose(.infinity, protein: 120) == .idle)
    }
}
