@testable import CalCo
import XCTest

final class DiaryPagerModelTests: XCTestCase {
    private func input(
        deltaX: CGFloat,
        deltaY: CGFloat = 0,
        velocityX: CGFloat = 0,
        predictedDx: CGFloat? = nil,
        width: CGFloat = 375,
        isToday: Bool = false,
    ) -> DiaryPagerModel.Input {
        DiaryPagerModel.Input(
            deltaX: deltaX,
            deltaY: deltaY,
            velocityX: velocityX,
            predictedDx: predictedDx ?? deltaX,
            width: width,
            isToday: isToday,
        )
    }

    /// One gesture: track then release.
    private func commit(_ input: DiaryPagerModel.Input) -> DiaryPagerModel.Direction? {
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input)
        return model.release(input)
    }

    // MARK: - A4.1 Direction lock

    func testLockRowsL1ToL9() {
        // L1: just below the 12 pt gate.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 11.9, deltaY: 0), .undecided)
        // L2: exactly at the gate.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 12, deltaY: 0), .horizontal)
        // L3: just above.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 12.1, deltaY: 0), .horizontal)
        // L4: ratio holds (9 >= 9) but the distance gate wins first.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 9, deltaY: 6), .undecided)
        // L5: exact ratio boundary, 12 >= 12.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 12, deltaY: 8), .horizontal)
        // L6: distance below the gate.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 11.9, deltaY: 8), .undecided)
        // L7: exact ratio boundary above the gate.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 15, deltaY: 10), .horizontal)
        // L8: just below the ratio.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 14.9, deltaY: 10), .vertical)
        // L9: vertical.
        XCTAssertEqual(DiaryPagerModel.lock(deltaX: 0, deltaY: 12), .vertical)
    }

    func testLockHysteresisL10StaysHorizontal() {
        // L10: 20,0 then 0,100 locks horizontal and never changes.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertEqual(model.track(input(deltaX: 20, deltaY: 0)).axisLock, .horizontal)
        XCTAssertEqual(model.track(input(deltaX: 0, deltaY: 100)).axisLock, .horizontal)
    }

    func testLockHysteresisL11StaysVertical() {
        // L11: 0,100 then 300,0 locks vertical and never changes.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertEqual(model.track(input(deltaX: 0, deltaY: 100)).axisLock, .vertical)
        XCTAssertEqual(model.track(input(deltaX: 300, deltaY: 0)).axisLock, .vertical)
    }

    // MARK: - A4.2 Offset and rubber band

    func testOffsetRowsO1ToO15() {
        // O1: min(max(100,-375),375).
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: 100, width: 375, isToday: false), 100)
        // O2: clamp upper.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: 500, width: 375, isToday: false), 375)
        // O3: clamp lower.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -500, width: 375, isToday: false), -375)
        // O4: -min(0.3*100, 56.25) = -min(30, 56.25).
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -100, width: 375, isToday: true), -30, accuracy: 1e-9)
        // O5: -min(56.22, 56.25), just below the cap.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -187.4, width: 375, isToday: true), -56.22, accuracy: 1e-9)
        // O6: -min(56.25, 56.25), exact cap.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -187.5, width: 375, isToday: true), -56.25, accuracy: 1e-9)
        // O7: -min(56.28, 56.25), just above the cap.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -187.6, width: 375, isToday: true), -56.25, accuracy: 1e-9)
        // O8: -min(120, 56.25).
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -400, width: 375, isToday: true), -56.25, accuracy: 1e-9)
        // O9: backward is not damped.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: 100, width: 375, isToday: true), 100)
        // O10: clamp lower.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -400, width: 375, isToday: false), -375)
        // O11: -min(122.7, 123).
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -409, width: 820, isToday: true), -122.7, accuracy: 1e-9)
        // O12: -min(123, 123).
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -410, width: 820, isToday: true), -123, accuracy: 1e-9)
        // O13: -min(123.3, 123).
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -411, width: 820, isToday: true), -123, accuracy: 1e-9)
        // O14: no clamp yet.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -500, width: 820, isToday: false), -500)
        // O15: clamp lower.
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: -900, width: 820, isToday: false), -820)
    }

    func testTrackRowsT1ToT5() {
        var model = DiaryPagerModel()

        // T1: fresh, track(8,0,W=375): undecided, offset 0, progress 0.
        model.begin()
        var tracking = model.track(input(deltaX: 8, deltaY: 0, width: 375))
        XCTAssertEqual(tracking.axisLock, .undecided)
        XCTAssertEqual(tracking.offset, 0)
        XCTAssertEqual(tracking.pagingProgress, 0)

        // T2: fresh, track(12,0,W=375): horizontal, offset 12, progress 12/131.25.
        model.begin()
        tracking = model.track(input(deltaX: 12, deltaY: 0, width: 375))
        XCTAssertEqual(tracking.axisLock, .horizontal)
        XCTAssertEqual(tracking.offset, 12)
        XCTAssertEqual(tracking.pagingProgress, 12.0 / 131.25, accuracy: 1e-9)

        // T3: fresh, track(5,20,W=375): vertical, offset 0, progress 0.
        model.begin()
        tracking = model.track(input(deltaX: 5, deltaY: 20, width: 375))
        XCTAssertEqual(tracking.axisLock, .vertical)
        XCTAssertEqual(tracking.offset, 0)
        XCTAssertEqual(tracking.pagingProgress, 0)

        // T4: after T3, track(-300,20,W=375): still vertical, offset 0, progress 0.
        tracking = model.track(input(deltaX: -300, deltaY: 20, width: 375))
        XCTAssertEqual(tracking.axisLock, .vertical)
        XCTAssertEqual(tracking.offset, 0)
        XCTAssertEqual(tracking.pagingProgress, 0)

        // T5: fresh, track(100,0,W=375): horizontal, offset 100, progress 100/131.25.
        model.begin()
        tracking = model.track(input(deltaX: 100, deltaY: 0, width: 375))
        XCTAssertEqual(tracking.axisLock, .horizontal)
        XCTAssertEqual(tracking.offset, 100)
        XCTAssertEqual(tracking.pagingProgress, 100.0 / 131.25, accuracy: 1e-9)
    }

    // MARK: - A4.3 pagingProgress

    func testPagingProgressRowsP1ToP7() {
        // P1: 65.625 / 131.25.
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 65.625, width: 375), 0.5, accuracy: 1e-9)
        // P2: 131.25 / 131.25.
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 131.25, width: 375), 1, accuracy: 1e-9)
        // P3: min(1, 7.6190...).
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 1000, width: 375), 1, accuracy: 1e-9)
        // P4: 110 / 220.
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 110, width: 820), 0.5, accuracy: 1e-9)
        // P5: 0 / 220.
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 0, width: 820), 0, accuracy: 1e-9)
        // P6: Today forward uses the raw deltaX, not the rubber offset: min(1, 400/131.25).
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: -400, width: 375), 1, accuracy: 1e-9)
        // P7: width guard.
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 100, width: 0), 0)
    }

    // MARK: - A4.4 Commit by distance

    func testCommitByDistanceRowsC1ToC10() {
        // Every C row passes predictedDx: 0 so only the distance branch can commit.
        // C1: 131.24 < 131.25.
        XCTAssertNil(commit(input(deltaX: 131.24, predictedDx: 0, width: 375)))
        // C2: exactly at 131.25.
        XCTAssertEqual(commit(input(deltaX: 131.25, predictedDx: 0, width: 375)), .previous)
        // C3: just above.
        XCTAssertEqual(commit(input(deltaX: 131.26, predictedDx: 0, width: 375)), .previous)
        // C4: -131.24.
        XCTAssertNil(commit(input(deltaX: -131.24, predictedDx: 0, width: 375)))
        // C5: -131.25.
        XCTAssertEqual(commit(input(deltaX: -131.25, predictedDx: 0, width: 375)), .next)
        // C6: no sign at release.
        XCTAssertNil(commit(input(deltaX: 0, predictedDx: 0, width: 375)))
        // C7: 219.99 < 220.
        XCTAssertNil(commit(input(deltaX: 219.99, predictedDx: 0, width: 820)))
        // C8: exactly 220.
        XCTAssertEqual(commit(input(deltaX: 220, predictedDx: 0, width: 820)), .previous)
        // C9: just above 220.
        XCTAssertEqual(commit(input(deltaX: 220.01, predictedDx: 0, width: 820)), .previous)
        // C10: -220.
        XCTAssertEqual(commit(input(deltaX: -220, predictedDx: 0, width: 820)), .next)
    }

    // MARK: - A4.5 Commit by prediction

    func testCommitByPredictionRowsD1ToD9() {
        // D1: just below.
        XCTAssertNil(commit(input(deltaX: 50, predictedDx: 131.24, width: 375)))
        // D2: exactly at.
        XCTAssertEqual(commit(input(deltaX: 50, predictedDx: 131.25, width: 375)), .previous)
        // D3: opposite sign to deltaX.
        XCTAssertNil(commit(input(deltaX: 50, predictedDx: -131.25, width: 375)))
        // D4: same sign.
        XCTAssertEqual(commit(input(deltaX: -50, predictedDx: -131.25, width: 375)), .next)
        // D5: no sign at release.
        XCTAssertNil(commit(input(deltaX: 0, predictedDx: 131.25, width: 375)))
        // D6: just below.
        XCTAssertNil(commit(input(deltaX: 100, predictedDx: 219.99, width: 820)))
        // D7: exactly at.
        XCTAssertEqual(commit(input(deltaX: 100, predictedDx: 220, width: 820)), .previous)
        // D8: same sign.
        XCTAssertEqual(commit(input(deltaX: -100, predictedDx: -220, width: 820)), .next)
        // D9: opposite sign.
        XCTAssertNil(commit(input(deltaX: -100, predictedDx: 220, width: 820)))
    }

    // MARK: - A4.6 Commit by velocity

    func testCommitByVelocityRowsV1ToV14() {
        // V1: both bounds exactly met (0.08*375 = 30); M5 uses velocityMinDistance.
        XCTAssertEqual(
            commit(input(deltaX: DiaryPagerModel.velocityMinDistance(width: 375), velocityX: 800, width: 375)),
            .previous,
        )
        // V2: just below min distance.
        XCTAssertNil(commit(input(deltaX: 29.9, velocityX: 800, width: 375)))
        // V3: just below velocity.
        XCTAssertNil(commit(input(deltaX: 30, velocityX: 799.9, width: 375)))
        // V4: just above both.
        XCTAssertEqual(commit(input(deltaX: 30.1, velocityX: 801, width: 375)), .previous)
        // V5: opposite-sign velocity.
        XCTAssertNil(commit(input(deltaX: 30, velocityX: -800, width: 375)))
        // V6: same sign.
        XCTAssertEqual(commit(input(deltaX: -30, velocityX: -800, width: 375)), .next)
        // V7: opposite sign.
        XCTAssertNil(commit(input(deltaX: -30, velocityX: 800, width: 375)))
        // V8: no sign.
        XCTAssertNil(commit(input(deltaX: 0, velocityX: 2000, width: 375)))
        // V9: velocity alone is not enough.
        XCTAssertNil(commit(input(deltaX: 20, velocityX: 2000, width: 375)))
        // V10: 0.08*820 = 65.6, exactly at; M5 uses velocityMinDistance.
        XCTAssertEqual(
            commit(input(deltaX: DiaryPagerModel.velocityMinDistance(width: 820), velocityX: 800, width: 820)),
            .previous,
        )
        // V11: just below.
        XCTAssertNil(commit(input(deltaX: 65.5, velocityX: 800, width: 820)))
        // V12: just below velocity.
        XCTAssertNil(commit(input(deltaX: 65.6, velocityX: 799, width: 820)))
        // V13: same sign; M5 uses velocityMinDistance.
        XCTAssertEqual(
            commit(input(deltaX: -DiaryPagerModel.velocityMinDistance(width: 820), velocityX: -800, width: 820)),
            .next,
        )
        // V14: opposite sign.
        XCTAssertNil(commit(input(deltaX: 65.6, velocityX: -800, width: 820)))
    }

    // MARK: - A4.7 Release / state machine

    func testReleaseS1CommitsPreviousByDistance() {
        // S1: W=375, deltaX=131.25, pred=131.25, vel=0, not Today.
        XCTAssertEqual(commit(input(deltaX: 131.25, predictedDx: 131.25, width: 375)), .previous)
    }

    func testReleaseS2TodayForwardNeverCommits() {
        // S2: W=375, deltaX=-131.25, pred=-131.25, vel=0, Today.
        XCTAssertNil(commit(input(deltaX: -131.25, predictedDx: -131.25, width: 375, isToday: true)))
    }

    func testReleaseS3SameDragNotTodayCommitsNext() {
        // S3: same as S2 but not Today.
        XCTAssertEqual(commit(input(deltaX: -131.25, predictedDx: -131.25, width: 375)), .next)
    }

    func testReleaseS4TodayForwardWithVelocityNeverCommits() {
        // S4: Today, deltaX=-300, pred=-300, vel=-3000.
        XCTAssertNil(commit(input(deltaX: -300, velocityX: -3000, predictedDx: -300, width: 375, isToday: true)))
    }

    func testReleaseS5TodayBackwardIsAllowed() {
        // S5: Today, deltaX=+131.25, pred=+131.25.
        XCTAssertEqual(commit(input(deltaX: 131.25, predictedDx: 131.25, width: 375, isToday: true)), .previous)
    }

    func testReleaseS6OneDayCapWithinGesture() {
        // S6: release(+131.25) then release(-131.25) = .previous then nil.
        var model = DiaryPagerModel()
        model.begin()
        let forward = input(deltaX: 131.25, width: 375)
        _ = model.track(forward)
        XCTAssertEqual(model.release(forward), .previous)
        let backward = input(deltaX: -131.25, width: 375)
        _ = model.track(backward)
        XCTAssertNil(model.release(backward))
    }

    func testReleaseS7OneDayCapAfterMoreTracking() {
        // S7: release(+131.25), track(-300), release(-300) = .previous then nil.
        var model = DiaryPagerModel()
        model.begin()
        let forward = input(deltaX: 131.25, width: 375)
        _ = model.track(forward)
        XCTAssertEqual(model.release(forward), .previous)
        let backward = input(deltaX: -300, width: 375)
        _ = model.track(backward)
        XCTAssertNil(model.release(backward))
    }

    func testReleaseS8SignReversalCommitsNext() {
        // S8: track(+200), release(-131.25, pred=-131.25).
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: 200, width: 375))
        XCTAssertEqual(model.release(input(deltaX: -131.25, predictedDx: -131.25, width: 375)), .next)
    }

    func testReleaseS9SignReversalCommitsPrevious() {
        // S9: track(-200), release(+131.25, pred=+131.25).
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: -200, width: 375))
        XCTAssertEqual(model.release(input(deltaX: 131.25, predictedDx: 131.25, width: 375)), .previous)
    }

    func testReleaseS10VerticalLockNeverCommits() {
        // S10: track(5,20), release(-300, pred=-300, vel=-2000).
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: 5, deltaY: 20, width: 375))
        XCTAssertNil(model.release(input(deltaX: -300, velocityX: -2000, predictedDx: -300, width: 375)))
    }

    func testReleaseS11UndecidedNeverCommits() {
        // S11: track(8,0), release(300, pred=300).
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: 8, width: 375))
        XCTAssertNil(model.release(input(deltaX: 300, predictedDx: 300, width: 375)))
    }

    func testReleaseS12CancelResetsAndSuppressesRelease() {
        // S12: track(+200), cancel(), track(+200): offset 0, lock .undecided; release(+300) -> nil.
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: 200, width: 375))
        model.cancel()
        let tracking = model.track(input(deltaX: 200, width: 375))
        XCTAssertEqual(tracking.offset, 0)
        XCTAssertEqual(tracking.axisLock, .undecided)
        XCTAssertNil(model.release(input(deltaX: 300, width: 375)))
    }

    func testReleaseS13CapIsPerGesture() {
        // S13: track/release(+131.25) = .previous, begin(), track/release(-131.25) = .next.
        var model = DiaryPagerModel()
        model.begin()
        let forward = input(deltaX: 131.25, width: 375)
        _ = model.track(forward)
        XCTAssertEqual(model.release(forward), .previous)
        model.begin()
        let backward = input(deltaX: -131.25, width: 375)
        _ = model.track(backward)
        XCTAssertEqual(model.release(backward), .next)
    }

    func testTrackS14ClampOneShotAt375() {
        // S14: W=375 Today: -187.4 false, -187.5 true, -200 false, -250 false.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertFalse(model.track(input(deltaX: -187.4, width: 375, isToday: true)).todayLimitClamped)
        XCTAssertTrue(model.track(input(deltaX: -187.5, width: 375, isToday: true)).todayLimitClamped)
        XCTAssertFalse(model.track(input(deltaX: -200, width: 375, isToday: true)).todayLimitClamped)
        XCTAssertFalse(model.track(input(deltaX: -250, width: 375, isToday: true)).todayLimitClamped)
    }

    func testTrackS15ClampOneShotAt820() {
        // S15: W=820 Today: -409.9 false, -410 true, -410.1 false.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertFalse(model.track(input(deltaX: -409.9, width: 820, isToday: true)).todayLimitClamped)
        XCTAssertTrue(model.track(input(deltaX: -410, width: 820, isToday: true)).todayLimitClamped)
        XCTAssertFalse(model.track(input(deltaX: -410.1, width: 820, isToday: true)).todayLimitClamped)
    }

    func testTrackS16ClampNotToday() {
        // S16: track(-400, isToday=false): no clamp.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertFalse(model.track(input(deltaX: -400, width: 375, isToday: false)).todayLimitClamped)
    }

    func testTrackS17ClampBackward() {
        // S17: track(+400, isToday=true): no clamp.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertFalse(model.track(input(deltaX: 400, width: 375, isToday: true)).todayLimitClamped)
    }

    func testReleaseS18ZeroWidth() {
        // S18: width 0: track(deltaX=1000) yields offset 0, progress 0, no clamp; release -> nil.
        var model = DiaryPagerModel()
        model.begin()
        let tracking = model.track(input(deltaX: 1000, width: 0))
        XCTAssertEqual(tracking.offset, 0)
        XCTAssertEqual(tracking.pagingProgress, 0)
        XCTAssertFalse(tracking.todayLimitClamped)
        XCTAssertNil(model.release(input(deltaX: 1000, velocityX: 2000, predictedDx: 1000, width: 0)))
        XCTAssertEqual(DiaryPagerModel.offset(deltaX: 1000, width: 0, isToday: false), 0)
        XCTAssertEqual(DiaryPagerModel.pagingProgress(deltaX: 1000, width: 0), 0)
    }

    // MARK: - Additional regression cases

    func testBeginAfterCancelRestoresNormalCommit() {
        // (a) after cancel() then begin(), a normal gesture commits.
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: 200, width: 375))
        model.cancel()
        model.begin()
        let forward = input(deltaX: 131.25, width: 375)
        _ = model.track(forward)
        XCTAssertEqual(model.release(forward), .previous)
    }

    func testBeginAfterTodayClampAllowsClampAgain() {
        // (b) after a Today clamp then begin(), the clamp fires again.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertTrue(model.track(input(deltaX: -187.5, width: 375, isToday: true)).todayLimitClamped)
        model.begin()
        XCTAssertTrue(model.track(input(deltaX: -187.5, width: 375, isToday: true)).todayLimitClamped)
    }

    func testVerticalLockTodayForwardNeverClamps() {
        // (c) a vertical-locked Today-forward drag never reports todayLimitClamped.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertEqual(model.track(input(deltaX: 5, deltaY: 20, width: 375, isToday: true)).axisLock, .vertical)
        XCTAssertFalse(model.track(input(deltaX: -400, deltaY: 20, width: 375, isToday: true)).todayLimitClamped)
    }

    func testReleaseTodayAfterTrackingElsewhereNeverCommitsForward() {
        // (d) track with isToday false, then release with isToday true on a forward commit -> nil.
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: -200, width: 375, isToday: false))
        XCTAssertNil(model.release(input(deltaX: -200, predictedDx: -200, width: 375, isToday: true)))

        // The same release away from Today does commit, so only the Today check stops it.
        var other = DiaryPagerModel()
        other.begin()
        _ = other.track(input(deltaX: -200, width: 375, isToday: false))
        XCTAssertEqual(other.release(input(deltaX: -200, predictedDx: -200, width: 375, isToday: false)), .next)
    }

    func testFirstSampleDominatesAxisLock() {
        // (e) first sample (2,13) then (-300,13) stays vertical and never commits.
        // Intentional: like the List's own axis lock, the first lock is sticky.
        var model = DiaryPagerModel()
        model.begin()
        XCTAssertEqual(model.track(input(deltaX: 2, deltaY: 13, width: 375)).axisLock, .vertical)
        XCTAssertEqual(model.track(input(deltaX: -300, deltaY: 13, width: 375)).axisLock, .vertical)
        XCTAssertNil(model.release(input(deltaX: -300, predictedDx: -300, width: 375)))
    }

    func testDisplayOffsetMirrorsInRightToLeft() {
        XCTAssertEqual(DiaryPagerModel.displayOffset(120, isRightToLeft: false), 120)
        XCTAssertEqual(DiaryPagerModel.displayOffset(120, isRightToLeft: true), -120)
        XCTAssertEqual(DiaryPagerModel.displayOffset(-56.25, isRightToLeft: true), 56.25)
    }
}
