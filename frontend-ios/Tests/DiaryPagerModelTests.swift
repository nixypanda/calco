@testable import CalCo
import Foundation
import Testing

final class DiaryPagerModelTests {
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

    @Test func lockBoundaries() {
        let cases: [(CGFloat, CGFloat, DiaryPagerModel.AxisLock)] = [
            (11.9, 0, .undecided), // below the 12 pt gate
            (12, 0, .horizontal), // exactly at the gate
            (9, 6, .undecided), // ratio holds but the gate wins first
            (12, 8, .horizontal), // exact ratio boundary: 12 >= 12
            (14.9, 10, .vertical), // just below the ratio
            (0, 12, .vertical),
        ]
        for (deltaX, deltaY, expected) in cases {
            #expect(DiaryPagerModel.lock(deltaX: deltaX, deltaY: deltaY) == expected, "\(deltaX),\(deltaY)")
        }
    }

    @Test func lockSticksToFirstDecisiveSample() {
        let scenarios: [((CGFloat, CGFloat), (CGFloat, CGFloat), DiaryPagerModel.AxisLock)] = [
            ((20, 0), (0, 100), .horizontal),
            ((0, 100), (300, 0), .vertical),
            ((2, 13), (-300, 13), .vertical),
        ]
        for (first, second, expected) in scenarios {
            var model = DiaryPagerModel()
            model.begin()
            _ = model.track(input(deltaX: first.0, deltaY: first.1))
            #expect(model.track(input(deltaX: second.0, deltaY: second.1)).axisLock == expected)
        }
    }

    @Test func offsetClampsAndRubberBandsAtToday() {
        let cases: [(CGFloat, CGFloat, Bool, CGFloat)] = [
            (100, 375, false, 100),
            (500, 375, false, 375),
            (-500, 375, false, -375),
            (-100, 375, true, -30), // damped: 0.3 * 100
            (-187.4, 375, true, -56.22), // just below the 15% cap
            (-187.5, 375, true, -56.25), // exactly at the cap
            (-400, 375, true, -56.25), // capped
            (100, 375, true, 100), // backward (toward previous) is not damped
            (-410, 820, true, -123), // cap scales with width
            (-900, 820, false, -820),
            (1000, 0, false, 0), // zero-width guard
        ]
        for (deltaX, width, isToday, expected) in cases {
            #expect(
                abs(DiaryPagerModel.offset(deltaX: deltaX, width: width, isToday: isToday) - expected) <= 1e-9,
                "\(deltaX)@\(width) today=\(isToday)",
            )
        }
        #expect(DiaryPagerModel.displayOffset(120, isRightToLeft: false) == 120)
        #expect(DiaryPagerModel.displayOffset(120, isRightToLeft: true) == -120)
        #expect(DiaryPagerModel.displayOffset(-56.25, isRightToLeft: true) == 56.25)
    }

    @Test func trackReportsLockOffsetAndProgress() {
        let cases: [(CGFloat, CGFloat, DiaryPagerModel.AxisLock, CGFloat, CGFloat)] = [
            (8, 0, .undecided, 0, 0),
            (12, 0, .horizontal, 12, 12.0 / 131.25),
            (5, 20, .vertical, 0, 0),
            (100, 0, .horizontal, 100, 100.0 / 131.25),
        ]
        for (deltaX, deltaY, lock, offset, progress) in cases {
            var model = DiaryPagerModel()
            model.begin()
            let tracking = model.track(input(deltaX: deltaX, deltaY: deltaY, width: 375))
            #expect(tracking.axisLock == lock, "\(deltaX),\(deltaY)")
            #expect(abs(tracking.offset - offset) <= 1e-9)
            #expect(abs(tracking.pagingProgress - progress) <= 1e-9)
        }
    }

    @Test func pagingProgressScalesAndClamps() {
        let cases: [(CGFloat, CGFloat, CGFloat)] = [
            (65.625, 375, 0.5),
            (131.25, 375, 1),
            (1000, 375, 1),
            (110, 820, 0.5),
            (100, 0, 0),
        ]
        for (deltaX, width, expected) in cases {
            #expect(
                abs(DiaryPagerModel.pagingProgress(deltaX: deltaX, width: width) - expected) <= 1e-9,
                "\(deltaX)@\(width)",
            )
        }
    }

    @Test func commitByDistanceThresholds() {
        // predictedDx: 0 so only the distance branch can commit.
        let cases: [(CGFloat, CGFloat, DiaryPagerModel.Direction?)] = [
            (131.24, 375, nil),
            (131.25, 375, .previous),
            (-131.24, 375, nil),
            (-131.25, 375, .next),
            (0, 375, nil),
            (219.99, 820, nil),
            (220, 820, .previous),
            (-220, 820, .next),
        ]
        for (deltaX, width, expected) in cases {
            #expect(commit(input(deltaX: deltaX, predictedDx: 0, width: width)) == expected, "\(deltaX)@\(width)")
        }
    }

    @Test func commitByPredictionRequiresSameSign() {
        let cases: [(CGFloat, CGFloat, CGFloat, DiaryPagerModel.Direction?)] = [
            (50, 131.24, 375, nil),
            (50, 131.25, 375, .previous),
            (50, -131.25, 375, nil), // opposite sign to deltaX
            (-50, -131.25, 375, .next),
            (0, 131.25, 375, nil), // no sign at release
            (100, 220, 820, .previous),
        ]
        for (deltaX, predictedDx, width, expected) in cases {
            #expect(
                commit(input(deltaX: deltaX, predictedDx: predictedDx, width: width)) ==
                    expected, "\(predictedDx)@\(width)",
            )
        }
    }

    @Test func commitByVelocityRequiresDistanceAndSameSign() {
        let min375 = DiaryPagerModel.velocityMinDistance(width: 375)
        let min820 = DiaryPagerModel.velocityMinDistance(width: 820)
        let cases: [(CGFloat, CGFloat, CGFloat, DiaryPagerModel.Direction?)] = [
            (min375, 800, 375, .previous),
            (29.9, 800, 375, nil), // just below the min distance
            (30, 799.9, 375, nil), // just below the velocity
            (30, -800, 375, nil), // opposite-sign velocity
            (-min375, -800, 375, .next),
            (0, 2000, 375, nil),
            (min820, 800, 820, .previous),
            (65.5, 800, 820, nil),
        ]
        for (deltaX, velocityX, width, expected) in cases {
            #expect(
                commit(input(deltaX: deltaX, velocityX: velocityX, width: width)) ==
                    expected, "\(deltaX)@\(width) v=\(velocityX)",
            )
        }
    }

    @Test func releaseAtTodayForwardNeverCommitsBackwardDoes() {
        // Forward off Today is forbidden however strong the gesture is ...
        let forward = input(deltaX: -300, velocityX: -3000, predictedDx: -300, width: 375, isToday: true)
        #expect(commit(forward) == nil)
        // ... the same drag commits away from Today ...
        #expect(commit(input(deltaX: -131.25, predictedDx: -131.25, width: 375)) == .next)
        // ... backward from Today still commits ...
        #expect(commit(input(deltaX: 131.25, predictedDx: 131.25, width: 375, isToday: true)) == .previous)
        // ... and the Today check applies at release, not only while tracking.
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: -200, width: 375, isToday: false))
        #expect(model.release(input(deltaX: -200, predictedDx: -200, width: 375, isToday: true)) == nil)
    }

    @Test func oneDayCapIsPerGesture() {
        var model = DiaryPagerModel()
        model.begin()
        let forward = input(deltaX: 131.25, width: 375)
        _ = model.track(forward)
        #expect(model.release(forward) == .previous)
        // A second release in the same gesture cannot commit another day.
        let backward = input(deltaX: -131.25, width: 375)
        _ = model.track(backward)
        #expect(model.release(backward) == nil)
        // A new gesture may commit again.
        model.begin()
        _ = model.track(backward)
        #expect(model.release(backward) == .next)
    }

    @Test func signReversalCommitsInNewDirection() {
        let cases: [(CGFloat, CGFloat, DiaryPagerModel.Direction)] = [
            (200, -131.25, .next),
            (-200, 131.25, .previous),
        ]
        for (tracked, released, expected) in cases {
            var model = DiaryPagerModel()
            model.begin()
            _ = model.track(input(deltaX: tracked, width: 375))
            #expect(
                model.release(input(deltaX: released, predictedDx: released, width: 375)) ==
                    expected, "tracked \(tracked)",
            )
        }
    }

    @Test func releaseNeverCommitsUnlessHorizontallyLocked() {
        var vertical = DiaryPagerModel()
        vertical.begin()
        _ = vertical.track(input(deltaX: 5, deltaY: 20, width: 375))
        #expect(vertical.release(input(deltaX: -300, velocityX: -2000, predictedDx: -300, width: 375)) == nil)

        var undecided = DiaryPagerModel()
        undecided.begin()
        _ = undecided.track(input(deltaX: 8, width: 375))
        #expect(undecided.release(input(deltaX: 300, predictedDx: 300, width: 375)) == nil)
    }

    @Test func cancelSuppressesGestureUntilNextBegin() {
        var model = DiaryPagerModel()
        model.begin()
        _ = model.track(input(deltaX: 200, width: 375))
        model.cancel()
        let tracking = model.track(input(deltaX: 200, width: 375))
        #expect(tracking.offset == 0)
        #expect(tracking.axisLock == .undecided)
        #expect(model.release(input(deltaX: 300, width: 375)) == nil)
        // begin() restores a normal committing gesture.
        model.begin()
        let forward = input(deltaX: 131.25, width: 375)
        _ = model.track(forward)
        #expect(model.release(forward) == .previous)
    }

    @Test func todayLimitClampFiresOnceAtCap() {
        var model = DiaryPagerModel()
        model.begin()
        #expect(!model.track(input(deltaX: -187.4, width: 375, isToday: true)).todayLimitClamped)
        #expect(model.track(input(deltaX: -187.5, width: 375, isToday: true)).todayLimitClamped)
        #expect(!model.track(input(deltaX: -200, width: 375, isToday: true)).todayLimitClamped)
        // A new gesture can clamp again.
        model.begin()
        #expect(model.track(input(deltaX: -187.5, width: 375, isToday: true)).todayLimitClamped)

        // The cap scales with width and only applies to a Today-forward drag.
        let cases: [(CGFloat, CGFloat, Bool, Bool)] = [
            (-409.9, 820, true, false),
            (-410, 820, true, true),
            (-400, 375, false, false),
            (400, 375, true, false),
        ]
        for (deltaX, width, isToday, expected) in cases {
            model.begin()
            #expect(
                model.track(input(deltaX: deltaX, width: width, isToday: isToday)).todayLimitClamped ==
                    expected, "\(deltaX)@\(width) today=\(isToday)",
            )
        }

        // A vertical-locked Today-forward drag never reports the clamp.
        model.begin()
        _ = model.track(input(deltaX: 5, deltaY: 20, width: 375, isToday: true))
        #expect(!model.track(input(deltaX: -400, deltaY: 20, width: 375, isToday: true)).todayLimitClamped)
    }

    @Test func zeroWidthNeverOffsetsProgressesOrCommits() {
        var model = DiaryPagerModel()
        model.begin()
        let tracking = model.track(input(deltaX: 1000, width: 0))
        #expect(tracking.offset == 0)
        #expect(tracking.pagingProgress == 0)
        #expect(!tracking.todayLimitClamped)
        #expect(model.release(input(deltaX: 1000, velocityX: 2000, predictedDx: 1000, width: 0)) == nil)
    }
}
