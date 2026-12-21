@testable import CalCo
import XCTest

final class ProgressLevelTests: XCTestCase {
    // MARK: - level(value:target:)

    func testLevelBoundariesAtSmallTarget() {
        let target = 200.0
        XCTAssertEqual(ProgressLevel.level(value: 99.98, target: target), .far)
        XCTAssertEqual(ProgressLevel.level(value: 100, target: target), .mid)
        XCTAssertEqual(ProgressLevel.level(value: 179.98, target: target), .mid)
        XCTAssertEqual(ProgressLevel.level(value: 180, target: target), .almost)
        XCTAssertEqual(ProgressLevel.level(value: 199.98, target: target), .almost)
        XCTAssertEqual(ProgressLevel.level(value: 200, target: target), .met)
    }

    func testLevelBoundariesAtLargeTargetProveRatio() {
        let target = 10000.0
        XCTAssertEqual(ProgressLevel.level(value: 4999, target: target), .far)
        XCTAssertEqual(ProgressLevel.level(value: 5000, target: target), .mid)
        XCTAssertEqual(ProgressLevel.level(value: 8999, target: target), .mid)
        XCTAssertEqual(ProgressLevel.level(value: 9000, target: target), .almost)
        XCTAssertEqual(ProgressLevel.level(value: 9999, target: target), .almost)
        XCTAssertEqual(ProgressLevel.level(value: 10000, target: target), .met)
    }

    func testLevelJustBelowOneIsAlmost() {
        XCTAssertEqual(ProgressLevel.level(value: 200.0.nextDown, target: 200), .almost)
    }

    func testLevelZeroAndBeyond() {
        XCTAssertEqual(ProgressLevel.level(value: 0, target: 200), .far)
        XCTAssertEqual(ProgressLevel.level(value: 250, target: 200), .met)
    }

    func testLevelMissingTargetIsFar() {
        XCTAssertEqual(ProgressLevel.level(value: 100, target: 0), .far)
        XCTAssertEqual(ProgressLevel.level(value: 100, target: -1), .far)
        XCTAssertEqual(ProgressLevel.level(value: 100, target: .nan), .far)
        XCTAssertEqual(ProgressLevel.level(value: 100, target: .infinity), .far)
        XCTAssertEqual(ProgressLevel.level(value: 100, target: -.infinity), .far)
    }

    func testLevelNonFiniteValue() {
        XCTAssertEqual(ProgressLevel.level(value: .nan, target: 200), .far)
        XCTAssertEqual(ProgressLevel.level(value: -.infinity, target: 200), .far)
        // Matches the web Ui.Level: an infinite value against a real target is met.
        XCTAssertEqual(ProgressLevel.level(value: .infinity, target: 200), .met)
    }

    // MARK: - calorieTolerance

    func testCalorieToleranceClampsToThirtyThroughSeventyFive() {
        XCTAssertEqual(CalorieStatus.calorieTolerance(1000), 30)
        XCTAssertEqual(CalorieStatus.calorieTolerance(1199), 30)
        XCTAssertEqual(CalorieStatus.calorieTolerance(1200), 30)
        XCTAssertEqual(CalorieStatus.calorieTolerance(2000), 50)
        XCTAssertEqual(CalorieStatus.calorieTolerance(3000), 75)
        XCTAssertEqual(CalorieStatus.calorieTolerance(4000), 75)
    }

    func testCalorieToleranceNonFiniteTargetFallsBackToMinimum() {
        XCTAssertEqual(CalorieStatus.calorieTolerance(.nan), 30)
        XCTAssertEqual(CalorieStatus.calorieTolerance(.infinity), 30)
        XCTAssertEqual(CalorieStatus.calorieTolerance(-.infinity), 30)
    }

    // MARK: - calorieStatus

    func testCalorieStatusToleranceEdgesAreInclusive() {
        assertUnder(CalorieStatus.calorieStatus(eaten: 1949.999, target: 2000), .almost, 50.001)
        assertOnTarget(CalorieStatus.calorieStatus(eaten: 1950, target: 2000))
        assertOnTarget(CalorieStatus.calorieStatus(eaten: 2050, target: 2000))
        assertOver(CalorieStatus.calorieStatus(eaten: 2050.001, target: 2000), band: 1, kcal: 0.001)
    }

    func testCalorieStatusUnderLevelsAndRemaining() {
        assertUnder(CalorieStatus.calorieStatus(eaten: 1000, target: 2000), .mid, 1000)
        assertUnder(CalorieStatus.calorieStatus(eaten: 600, target: 2000), .far, 1400)
        assertUnder(CalorieStatus.calorieStatus(eaten: 0, target: 2000), .far, 2000)
        assertUnder(CalorieStatus.calorieStatus(eaten: -100, target: 2000), .far, 2100)
    }

    func testCalorieStatusMissingTargetIsUnderFarZero() {
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: 0), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: -1), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: .nan), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: 100, target: .infinity), .far, 0)
    }

    func testCalorieStatusNonFiniteEatenNeverReadsAsSuccess() {
        assertUnder(CalorieStatus.calorieStatus(eaten: .nan, target: 2000), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: .infinity, target: 2000), .far, 0)
        assertUnder(CalorieStatus.calorieStatus(eaten: -.infinity, target: 2000), .far, 0)
    }

    func testCalorieStatusOverBands() {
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

    func testRingoFatClampsToUnitRange() {
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: -1), 0)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: 0), 0)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: 250), 0.25, accuracy: 1e-12)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: 999), 0.999, accuracy: 1e-12)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: 1000), 1)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: 1500), 1)
    }

    func testRingoFatNonFiniteInput() {
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: .nan), 0)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: .infinity), 1)
        XCTAssertEqual(CalorieStatus.ringoFat(overKcal: -.infinity), 0)
    }

    func testIsStuffedAtOneThousand() {
        XCTAssertFalse(CalorieStatus.isStuffed(overKcal: 999.999))
        XCTAssertTrue(CalorieStatus.isStuffed(overKcal: 1000))
        XCTAssertTrue(CalorieStatus.isStuffed(overKcal: 1001))
        XCTAssertFalse(CalorieStatus.isStuffed(overKcal: .nan))
        XCTAssertTrue(CalorieStatus.isStuffed(overKcal: .infinity))
    }

    // MARK: - Helpers

    private func assertUnder(
        _ status: CalorieStatus,
        _ expectedLevel: ProgressLevel,
        _ expectedRemaining: Double,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        guard case let .under(level, remaining) = status else {
            return XCTFail("expected under, got \(status)", file: file, line: line)
        }
        XCTAssertEqual(level, expectedLevel, file: file, line: line)
        XCTAssertEqual(remaining, expectedRemaining, accuracy: 1e-9, file: file, line: line)
    }

    private func assertOnTarget(
        _ status: CalorieStatus,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        guard case .onTarget = status else {
            return XCTFail("expected onTarget, got \(status)", file: file, line: line)
        }
    }

    private func assertOver(
        _ status: CalorieStatus,
        band: Int,
        kcal: Double,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        guard case let .over(actualBand, actualKcal) = status else {
            return XCTFail("expected over, got \(status)", file: file, line: line)
        }
        XCTAssertEqual(actualBand, band, file: file, line: line)
        XCTAssertEqual(actualKcal, kcal, accuracy: 1e-9, file: file, line: line)
    }
}
