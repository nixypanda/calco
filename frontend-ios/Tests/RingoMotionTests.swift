@testable import CalCo
import XCTest

final class RingoMotionTests: XCTestCase {
    // MARK: - API contract

    func testPoseContract() {
        XCTAssertEqual(RingoPose.allCases.count, 13)
        XCTAssertEqual(
            RingoPose.allCases.map(\.rawValue),
            [
                "idle", "loading", "notFound", "unreachable", "offline", "serverError",
                "signedOut", "forbidden", "rateLimited", "maintenance", "empty", "celebrate", "stuffed",
            ],
        )
    }

    func testRingAndBodyCases() {
        let ring: RingoRing = .decorative
        XCTAssertEqual(ring, .decorative)
        XCTAssertNotEqual(ring, .macros(fat: 0.3, protein: 0.9, carbs: 0.6))
        XCTAssertEqual(RingoBody.normal, .normal)
        XCTAssertEqual(RingoBody.fat(0.5), .fat(0.5))
        XCTAssertNotEqual(RingoBody.fat(0.5), .normal)
        _ = requireEquatable(RingoRing.macros(fat: 0.3, protein: 0.9, carbs: 0.6))
        _ = requireEquatable(RingoBody.fat(0.5))
        _ = requireSendable(RingoPose.idle)
        _ = requireSendable(RingoRing.decorative)
        _ = requireSendable(RingoBody.normal)
    }

    func testViewInitializersCompile() {
        _ = RingoView(pose: .idle, size: 120)
        _ = RingoView(
            pose: .stuffed,
            size: 80,
            ring: .macros(fat: 1, protein: 1, carbs: 1),
            body: .fat(1),
            animated: false,
        )
    }

    func testIdleHandsGripTheHeldRing() {
        let hands = RingoPose.idle.hands
        for hand in [hands.left, hands.right] {
            XCTAssertEqual(
                hypot(hand.x - 100, hand.y - 104), RingoMetrics.heldRingRadius,
                accuracy: RingoMetrics.heldRingWidth / 4,
            )
        }
    }

    // MARK: - Motion

    func testFrameIsDeterministic() {
        for pose in RingoPose.allCases {
            for time in [0.0, 0.37, 1.9, 4.2] {
                XCTAssertEqual(
                    RingoMotion.frame(pose: pose, time: time, blinkSeed: 0.42),
                    RingoMotion.frame(pose: pose, time: time, blinkSeed: 0.42),
                    "\(pose) at \(time)",
                )
            }
        }
    }

    func testBreathePeriodAndAmplitude() {
        for time in [0.0, 0.7, 1.9] {
            let first = RingoMotion.frame(pose: .idle, time: time, blinkSeed: 0).bodyScale
            let later = RingoMotion.frame(pose: .idle, time: time + 3.2, blinkSeed: 0).bodyScale
            XCTAssertEqual(first.width, later.width, accuracy: 1e-6)
            XCTAssertEqual(first.height, later.height, accuracy: 1e-6)
        }
        // Quarter period is half the amplitude; half period is the full one.
        let quarter = RingoMotion.frame(pose: .idle, time: 0.8, blinkSeed: 0).bodyScale
        XCTAssertEqual(quarter.width, 1.0075, accuracy: 1e-9)
        XCTAssertEqual(quarter.height, 1.0175, accuracy: 1e-9)
        XCTAssertGreaterThan(quarter.height, 1)
        let halfway = RingoMotion.frame(pose: .idle, time: 1.6, blinkSeed: 0).bodyScale
        XCTAssertEqual(halfway.width, 1.015, accuracy: 1e-9)
        XCTAssertEqual(halfway.height, 1.035, accuracy: 1e-9)
        XCTAssertGreaterThan(halfway.height, 1)
    }

    func testHandBobPeriodPhaseAndAmplitude() {
        for time in [0.0, 0.4, 1.1] {
            let left = RingoMotion.frame(pose: .idle, time: time, blinkSeed: 0).leftHand.offset.height
            let leftLater = RingoMotion.frame(pose: .idle, time: time + 2.4, blinkSeed: 0).leftHand.offset.height
            XCTAssertEqual(left, leftLater, accuracy: 1e-6)

            let right = RingoMotion.frame(pose: .idle, time: time, blinkSeed: 0).rightHand.offset.height
            let shiftedLeft = RingoMotion.frame(pose: .idle, time: time + 1.2, blinkSeed: 0).leftHand.offset.height
            XCTAssertEqual(right, shiftedLeft, accuracy: 1e-6)
        }
        // Midpoint of the cycle: the mitt is fully raised.
        let leftMid = RingoMotion.frame(pose: .idle, time: 1.2, blinkSeed: 0).leftHand.offset.height
        XCTAssertEqual(leftMid, -6, accuracy: 1e-9)
        // The right mitt is half a cycle out of phase.
        let leftStart = RingoMotion.frame(pose: .idle, time: 0, blinkSeed: 0).leftHand.offset.height
        let rightStart = RingoMotion.frame(pose: .idle, time: 0, blinkSeed: 0).rightHand.offset.height
        XCTAssertEqual(leftStart, 0, accuracy: 1e-9)
        XCTAssertEqual(rightStart, -6, accuracy: 1e-9)
    }

    func testFeedPeriodIsOnePointTwoSeconds() {
        for time in [0.0, 0.3, 0.55, 0.9] {
            let first = RingoMotion.frame(pose: .loading, time: time, blinkSeed: 0).rightHand.offset
            let later = RingoMotion.frame(pose: .loading, time: time + 1.2, blinkSeed: 0).rightHand.offset
            XCTAssertEqual(first.width, later.width, accuracy: 1e-6)
            XCTAssertEqual(first.height, later.height, accuracy: 1e-6)
        }
        // Local space: the right hand's mirror turns this into the on-screen
        // (-46, -14) feed toward the face.
        let hold = RingoMotion.frame(pose: .loading, time: 0.6, blinkSeed: 0).rightHand.offset
        XCTAssertEqual(hold.width, 46, accuracy: 1e-9)
        XCTAssertEqual(hold.height, -14, accuracy: 1e-9)
    }

    func testSpinPeriodIsOnePointThreeSeconds() {
        for time in [0.0, 0.2, 0.9] {
            let first = RingoMotion.frame(pose: .loading, time: time, blinkSeed: 0).ringRotation
            let later = RingoMotion.frame(pose: .loading, time: time + 1.3, blinkSeed: 0).ringRotation
            var difference = abs(first - later).truncatingRemainder(dividingBy: 360)
            difference = min(difference, 360 - difference)
            XCTAssertEqual(difference, 0, accuracy: 1e-6)
        }
    }

    func testDurationConstants() {
        XCTAssertEqual(RingoMotion.feedDuration, 1.2)
        XCTAssertEqual(RingoMotion.chewDuration, 0.42)
        XCTAssertEqual(RingoMotion.spinDuration, 1.3)
        XCTAssertEqual(RingoMotion.celebrateDuration, 1.6)
        XCTAssertEqual(RingoMotion.handBobDuration, 2.4)
        XCTAssertEqual(RingoMotion.breatheDuration, 3.2)
    }

    func testKeyFrameExistsForEveryPoseAndHasNoRingRotation() {
        for pose in RingoPose.allCases {
            let frame = RingoMotion.keyFrame(pose: pose)
            XCTAssertEqual(frame.ringRotation, 0, "\(pose)")
            XCTAssertEqual(frame.bodyScale, CGSize(width: 1, height: 1), "\(pose)")
            XCTAssertEqual(frame.figureOffset, .zero, "\(pose)")
            XCTAssertEqual(frame.figureRotation, 0, "\(pose)")
            XCTAssertEqual(frame.ringScale, 1, "\(pose)")
            XCTAssertEqual(frame.eyeOffset, .zero, "\(pose)")
            XCTAssertEqual(frame.eyeScaleY, 1, "\(pose)")
            XCTAssertEqual(frame.mouthScale, CGSize(width: 1, height: 1), "\(pose)")
            XCTAssertEqual(frame.cheekScale, 1, "\(pose)")
            XCTAssertEqual(frame.overlays, pose.overlays, "\(pose)")
            if pose != .celebrate {
                XCTAssertEqual(frame.leftHand, RingoHandFrame(), "\(pose)")
                XCTAssertEqual(frame.rightHand, RingoHandFrame(), "\(pose)")
            }
        }
    }

    func testCelebrateHasSparklesAndNoConfetti() {
        for frame in [
            RingoMotion.keyFrame(pose: .celebrate),
            RingoMotion.frame(pose: .celebrate, time: 0.4, blinkSeed: 0),
        ] {
            XCTAssertTrue(frame.overlays.contains(.sparkles))
            XCTAssertFalse(frame.overlays.contains(.confetti))
        }
        XCTAssertEqual(RingoMotion.keyFrame(pose: .celebrate).leftHand.rotation, -12)
    }

    func testSignedOutShowsZs() {
        XCTAssertTrue(RingoMotion.keyFrame(pose: .signedOut).overlays.contains(.zs))
    }

    func testCelebrateHopsTwiceThenFinishes() {
        XCTAssertEqual(
            RingoMotion.frame(pose: .celebrate, time: 0, blinkSeed: 0).figureOffset.height,
            RingoMotion.frame(pose: .celebrate, time: 0.8, blinkSeed: 0).figureOffset.height,
            accuracy: 1e-6,
        )
        XCTAssertLessThan(
            RingoMotion.frame(pose: .celebrate, time: 0.36, blinkSeed: 0).figureOffset.height,
            0,
        )
        XCTAssertFalse(RingoMotion.isFinished(pose: .celebrate, time: 0))
        XCTAssertFalse(RingoMotion.isFinished(pose: .celebrate, time: 1.59))
        XCTAssertTrue(RingoMotion.isFinished(pose: .celebrate, time: 1.7))
    }

    func testOnlyCelebrateFinishes() {
        for pose in RingoPose.allCases where pose != .celebrate {
            XCTAssertFalse(RingoMotion.isFinished(pose: pose, time: 10000), "\(pose)")
        }
        XCTAssertFalse(RingoMotion.isFinished(pose: .idle, time: 1_000_000))
        XCTAssertFalse(RingoMotion.isFinished(pose: .stuffed, time: 1_000_000))
    }

    func testStuffedIsStill() {
        let frame = RingoMotion.frame(pose: .stuffed, time: 1.3, blinkSeed: 0)
        XCTAssertEqual(frame.leftHand, RingoHandFrame())
        XCTAssertEqual(frame.rightHand, RingoHandFrame())
        XCTAssertEqual(frame.bodyScale, CGSize(width: 1, height: 1))
        XCTAssertTrue(frame.overlays.contains(.sweat))
    }

    func testLoadingUsesFeedChewAndSpin() {
        let frame = RingoMotion.frame(pose: .loading, time: 0.21, blinkSeed: 0)
        XCTAssertNotEqual(frame.ringRotation, 0)
        XCTAssertLessThan(frame.mouthScale.height, 1)
        XCTAssertGreaterThan(frame.cheekScale, 1)
        XCTAssertNotEqual(frame.rightHand.offset, .zero)
    }

    func testRightHandValuesAreLocalAndMirroredOnScreen() {
        // The right hand is drawn inside a horizontal mirror, so its local
        // rotation and x offset have the opposite sign on screen.
        let wave = RingoMotion.frame(pose: .celebrate, time: 0.25, blinkSeed: 0)
        XCTAssertGreaterThan(wave.leftHand.rotation, 0)
        XCTAssertEqual(wave.rightHand.rotation, -wave.leftHand.rotation, accuracy: 1e-9)

        let sway = RingoMotion.frame(pose: .unreachable, time: 0, blinkSeed: 0)
        XCTAssertEqual(sway.rightHand.rotation, -8, accuracy: 1e-9)

        let tick = RingoMotion.frame(pose: .maintenance, time: 0, blinkSeed: 0)
        XCTAssertEqual(tick.rightHand.rotation, -14, accuracy: 1e-9)

        let shiver = RingoMotion.frame(pose: .serverError, time: 0.045, blinkSeed: 0)
        XCTAssertEqual(shiver.leftHand.offset.width, shiver.rightHand.offset.width, accuracy: 1e-9)
    }

    // MARK: - Geometry, body and clamping

    func testBodyScale() {
        XCTAssertEqual(RingoGeometry.bodyScale(.normal), CGSize(width: 1, height: 1))
        assertScale(RingoGeometry.bodyScale(.fat(0)), 1, 1)
        assertScale(RingoGeometry.bodyScale(.fat(0.5)), 1.225, 0.97)
        assertScale(RingoGeometry.bodyScale(.fat(1)), 1.45, 0.94)
    }

    func testOnlyStuffedIsFallen() {
        for pose in RingoPose.allCases {
            XCTAssertEqual(RingoGeometry.isFallen(pose), pose == .stuffed, "\(pose)")
        }
    }

    func testFallenTransform() {
        let transform = RingoGeometry.figureTransform(pose: .stuffed, body: .fat(1))
        XCTAssertEqual(transform.rotation, 90)
        XCTAssertEqual(transform.rotationAnchor, CGPoint(x: 100, y: 104))
        XCTAssertEqual(transform.offset, CGSize(width: 0, height: 22))
        assertScale(transform.scale, 0.94, 1.45)
        XCTAssertEqual(transform.scaleAnchor, CGPoint(x: 100, y: 104))
    }

    func testStuffedForcesTheFallenFatScaleForTheDefaultBody() {
        // The reference forces fat = 1 when the pose is fallen, so the
        // default `.normal` body still lies wide.
        assertScale(RingoGeometry.figureTransform(pose: .stuffed, body: .normal).scale, 0.94, 1.45)
        assertScale(RingoGeometry.figureTransform(pose: .stuffed, body: .fat(0.2)).scale, 0.94, 1.45)
        XCTAssertEqual(
            RingoGeometry.figureTransform(pose: .stuffed, body: .normal).scale,
            RingoGeometry.figureTransform(pose: .stuffed, body: .fat(1)).scale,
        )
    }

    func testNormalTransformUsesUprightFatAnchor() {
        let transform = RingoGeometry.figureTransform(pose: .idle, body: .fat(0.5))
        XCTAssertEqual(transform.rotation, 0)
        XCTAssertEqual(transform.offset, .zero)
        assertScale(transform.scale, 1.225, 0.97)
        XCTAssertEqual(transform.scaleAnchor, CGPoint(x: 100, y: 132))
    }

    func testMacroFractionsClamp() {
        let clamped = RingoRing.macros(fat: 1.4, protein: -0.2, carbs: 0.5).clampedMacros
        XCTAssertEqual(clamped?.fat, 1)
        XCTAssertEqual(clamped?.protein, 0)
        XCTAssertEqual(clamped?.carbs, 0.5)

        let exact = RingoRing.macros(fat: 0, protein: 1, carbs: 0.25).clampedMacros
        XCTAssertEqual(exact?.fat, 0)
        XCTAssertEqual(exact?.protein, 1)
        XCTAssertEqual(exact?.carbs, 0.25)

        XCTAssertNil(RingoRing.decorative.clampedMacros)
    }

    // MARK: - Sizes

    func testSizeThresholds() {
        XCTAssertFalse(RingoGeometry.showsHands(size: 39))
        XCTAssertTrue(RingoGeometry.showsHands(size: 40))
        XCTAssertFalse(RingoGeometry.showsLegs(size: 27))
        XCTAssertTrue(RingoGeometry.showsLegs(size: 28))
        XCTAssertFalse(RingoGeometry.showsHands(size: 16))
        XCTAssertFalse(RingoGeometry.showsLegs(size: 16))
        // The ring and face are never dropped, even at the smallest sizes.
        XCTAssertTrue(RingoGeometry.showsRingAndFace(size: 16))
        XCTAssertTrue(RingoGeometry.showsRingAndFace(size: 1))
        XCTAssertFalse(RingoGeometry.showsRingAndFace(size: 0))
    }

    // MARK: - Source invariants

    func testRingoViewIsHiddenFromAccessibilityWithNoOtherModifiers() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Ui/Ringo.swift")
        guard FileManager.default.isReadableFile(atPath: sourceURL.path) else {
            throw XCTSkip("Hosted simulator tests cannot read the source tree; run this check outside the sandbox.")
        }
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: ".accessibilityHidden(true)").count - 1, 1)
        XCTAssertFalse(source.contains(".accessibilityHidden(false)"))
        for modifier in [
            ".accessibilityIdentifier",
            ".accessibilityLabel",
            ".accessibilityElement",
            ".accessibilityAddTraits",
            ".focusable",
            ".focusEffect",
            ".onTapGesture",
            ".gesture(",
        ] {
            XCTAssertFalse(source.contains(modifier), modifier)
        }
    }

    // MARK: - Colours

    func testPalette() {
        XCTAssertEqual(RingoPalette.limbHex, 0x1E9F95)
        XCTAssertEqual(RingoPalette.tintHex, 0xA6F0E8)
        XCTAssertEqual(RingoPalette.fatHex, 0xFFD447)
        XCTAssertEqual(RingoPalette.proteinHex, 0xFF6B8E)
        XCTAssertEqual(RingoPalette.carbsHex, 0x8CD867)
        XCTAssertEqual(RingoPalette.trackHex(for: .light), 0xE6E3DC)
        XCTAssertEqual(RingoPalette.trackHex(for: .dark), 0x2F3833)
        XCTAssertEqual(RingoPalette.inkHex, 0x1C202C)
        XCTAssertEqual(RingoPalette.cheekHex, 0xFF8AAA)
        XCTAssertEqual(RingoPalette.glintHex, 0xFFFFFF)
        XCTAssertEqual(RingoPalette.questionHex, 0x137A72)
        XCTAssertNotEqual(RingoPalette.trackHex(for: .light), RingoPalette.trackHex(for: .dark))
        XCTAssertEqual(RingoPalette.macroArcHex(0), RingoPalette.fatHex)
        XCTAssertEqual(RingoPalette.macroArcHex(1), RingoPalette.proteinHex)
        XCTAssertEqual(RingoPalette.macroArcHex(2), RingoPalette.carbsHex)
    }

    // MARK: - Helpers

    private func assertScale(
        _ size: CGSize,
        _ width: CGFloat,
        _ height: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        XCTAssertEqual(size.width, width, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(size.height, height, accuracy: 1e-9, file: file, line: line)
    }

    private func requireEquatable<T: Equatable>(_ value: T) -> T {
        value
    }

    private func requireSendable<T: Sendable>(_ value: T) -> T {
        value
    }
}
