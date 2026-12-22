@testable import CalCo
import Foundation
import Testing

final class RingoMotionTests {
    // MARK: - API contract

    @Test func poseContract() {
        #expect(RingoPose.allCases.count == 15)
        #expect(RingoPose.allCases.map(\.rawValue) == [
            "idle", "loading", "notFound", "unreachable", "offline", "serverError",
            "signedOut", "forbidden", "rateLimited", "maintenance", "empty", "celebrate", "stuffed",
            "hungry", "strong",
        ])
    }

    @Test func ringAndBodyCases() {
        let ring: RingoRing = .decorative
        #expect(ring == .decorative)
        #expect(ring != .macros(fat: 0.3, protein: 0.9, carbs: 0.6))
        #expect(RingoBody.normal == .normal)
        #expect(RingoBody.fat(0.5) == .fat(0.5))
        #expect(RingoBody.fat(0.5) != .normal)
        _ = requireEquatable(RingoRing.macros(fat: 0.3, protein: 0.9, carbs: 0.6))
        _ = requireEquatable(RingoBody.fat(0.5))
        _ = requireSendable(RingoPose.idle)
        _ = requireSendable(RingoRing.decorative)
        _ = requireSendable(RingoBody.normal)
    }

    @Test func viewInitializersCompile() {
        _ = RingoView(pose: .idle, size: 120)
        _ = RingoView(
            pose: .stuffed,
            size: 80,
            ring: .macros(fat: 1, protein: 1, carbs: 1),
            body: .fat(1),
            animated: false,
        )
    }

    @Test func idleHandsGripTheHeldRing() {
        let hands = RingoPose.idle.hands
        for hand in [hands.left, hands.right] {
            #expect(abs(hypot(hand.x - 100, hand.y - 104) - RingoMetrics.heldRingRadius) <= RingoMetrics
                .heldRingWidth / 4)
        }
    }

    // MARK: - Motion

    @Test func frameIsDeterministic() {
        for pose in RingoPose.allCases {
            for time in [0.0, 0.37, 1.9, 4.2] {
                #expect(
                    RingoMotion.frame(pose: pose, time: time, blinkSeed: 0.42) == RingoMotion.frame(
                        pose: pose,
                        time: time,
                        blinkSeed: 0.42,
                    ),
                    "\(pose) at \(time)",
                )
            }
        }
    }

    @Test func breathePeriodAndAmplitude() {
        for time in [0.0, 0.7, 1.9] {
            let first = RingoMotion.frame(pose: .idle, time: time, blinkSeed: 0).bodyScale
            let later = RingoMotion.frame(pose: .idle, time: time + 3.2, blinkSeed: 0).bodyScale
            #expect(abs(first.width - later.width) <= 1e-6)
            #expect(abs(first.height - later.height) <= 1e-6)
        }
        // Quarter period is half the amplitude; half period is the full one.
        let quarter = RingoMotion.frame(pose: .idle, time: 0.8, blinkSeed: 0).bodyScale
        #expect(abs(quarter.width - 1.0075) <= 1e-9)
        #expect(abs(quarter.height - 1.0175) <= 1e-9)
        #expect(quarter.height > 1)
        let halfway = RingoMotion.frame(pose: .idle, time: 1.6, blinkSeed: 0).bodyScale
        #expect(abs(halfway.width - 1.015) <= 1e-9)
        #expect(abs(halfway.height - 1.035) <= 1e-9)
        #expect(halfway.height > 1)
    }

    @Test func handBobPeriodPhaseAndAmplitude() {
        for time in [0.0, 0.4, 1.1] {
            let left = RingoMotion.frame(pose: .idle, time: time, blinkSeed: 0).leftHand.offset.height
            let leftLater = RingoMotion.frame(pose: .idle, time: time + 2.4, blinkSeed: 0).leftHand.offset.height
            #expect(abs(left - leftLater) <= 1e-6)

            let right = RingoMotion.frame(pose: .idle, time: time, blinkSeed: 0).rightHand.offset.height
            let shiftedLeft = RingoMotion.frame(pose: .idle, time: time + 1.2, blinkSeed: 0).leftHand.offset.height
            #expect(abs(right - shiftedLeft) <= 1e-6)
        }
        // Midpoint of the cycle: the mitt is fully raised.
        let leftMid = RingoMotion.frame(pose: .idle, time: 1.2, blinkSeed: 0).leftHand.offset.height
        #expect(abs(leftMid - -6) <= 1e-9)
        // The right mitt is half a cycle out of phase.
        let leftStart = RingoMotion.frame(pose: .idle, time: 0, blinkSeed: 0).leftHand.offset.height
        let rightStart = RingoMotion.frame(pose: .idle, time: 0, blinkSeed: 0).rightHand.offset.height
        #expect(abs(leftStart - 0) <= 1e-9)
        #expect(abs(rightStart - -6) <= 1e-9)
    }

    @Test func feedPeriodIsOnePointTwoSeconds() {
        for time in [0.0, 0.3, 0.55, 0.9] {
            let first = RingoMotion.frame(pose: .loading, time: time, blinkSeed: 0).rightHand.offset
            let later = RingoMotion.frame(pose: .loading, time: time + 1.2, blinkSeed: 0).rightHand.offset
            #expect(abs(first.width - later.width) <= 1e-6)
            #expect(abs(first.height - later.height) <= 1e-6)
        }
        // Local space: the right hand's mirror turns this into the on-screen
        // (-46, -14) feed toward the face.
        let hold = RingoMotion.frame(pose: .loading, time: 0.6, blinkSeed: 0).rightHand.offset
        #expect(abs(hold.width - 46) <= 1e-9)
        #expect(abs(hold.height - -14) <= 1e-9)
    }

    @Test func spinPeriodIsOnePointThreeSeconds() {
        for time in [0.0, 0.2, 0.9] {
            let first = RingoMotion.frame(pose: .loading, time: time, blinkSeed: 0).ringRotation
            let later = RingoMotion.frame(pose: .loading, time: time + 1.3, blinkSeed: 0).ringRotation
            var difference = abs(first - later).truncatingRemainder(dividingBy: 360)
            difference = min(difference, 360 - difference)
            #expect(abs(difference - 0) <= 1e-6)
        }
    }

    @Test func durationConstants() {
        #expect(RingoMotion.feedDuration == 1.2)
        #expect(RingoMotion.chewDuration == 0.42)
        #expect(RingoMotion.spinDuration == 1.3)
        #expect(RingoMotion.celebrateDuration == 1.6)
        #expect(RingoMotion.handBobDuration == 2.4)
        #expect(RingoMotion.breatheDuration == 3.2)
    }

    @Test func keyFrameExistsForEveryPoseAndHasNoRingRotation() {
        for pose in RingoPose.allCases {
            let frame = RingoMotion.keyFrame(pose: pose)
            #expect(frame.ringRotation == 0, "\(pose)")
            #expect(frame.bodyScale == CGSize(width: 1, height: 1), "\(pose)")
            #expect(frame.figureOffset == .zero, "\(pose)")
            #expect(frame.figureRotation == 0, "\(pose)")
            #expect(frame.ringScale == 1, "\(pose)")
            #expect(frame.eyeOffset == .zero, "\(pose)")
            #expect(frame.eyeScaleY == 1, "\(pose)")
            #expect(frame.mouthScale == CGSize(width: 1, height: 1), "\(pose)")
            #expect(frame.cheekScale == 1, "\(pose)")
            #expect(frame.overlays == pose.overlays, "\(pose)")
            if pose != .celebrate {
                #expect(frame.leftHand == RingoHandFrame(), "\(pose)")
                #expect(frame.rightHand == RingoHandFrame(), "\(pose)")
            }
        }
    }

    @Test func celebrateHasSparklesAndNoConfetti() {
        for frame in [
            RingoMotion.keyFrame(pose: .celebrate),
            RingoMotion.frame(pose: .celebrate, time: 0.4, blinkSeed: 0),
        ] {
            #expect(frame.overlays.contains(.sparkles))
            #expect(!frame.overlays.contains(.confetti))
        }
        #expect(RingoMotion.keyFrame(pose: .celebrate).leftHand.rotation == -12)
    }

    @Test func signedOutShowsZs() {
        #expect(RingoMotion.keyFrame(pose: .signedOut).overlays.contains(.zs))
    }

    @Test func celebrateHopsTwiceThenFinishes() {
        #expect(abs(RingoMotion.frame(pose: .celebrate, time: 0, blinkSeed: 0).figureOffset.height - RingoMotion.frame(
            pose: .celebrate,
            time: 0.8,
            blinkSeed: 0,
        ).figureOffset.height) <= 1e-6)
        #expect(RingoMotion.frame(pose: .celebrate, time: 0.36, blinkSeed: 0).figureOffset.height < 0)
        #expect(!RingoMotion.isFinished(pose: .celebrate, time: 0))
        #expect(!RingoMotion.isFinished(pose: .celebrate, time: 1.59))
        #expect(RingoMotion.isFinished(pose: .celebrate, time: 1.7))
    }

    @Test func onlyCelebrateFinishes() {
        for pose in RingoPose.allCases where pose != .celebrate {
            #expect(!RingoMotion.isFinished(pose: pose, time: 10000), "\(pose)")
        }
        #expect(!RingoMotion.isFinished(pose: .idle, time: 1_000_000))
        #expect(!RingoMotion.isFinished(pose: .stuffed, time: 1_000_000))
    }

    @Test func stuffedNapsWithStillHands() {
        let frame = RingoMotion.frame(pose: .stuffed, time: 1.3, blinkSeed: 0)
        #expect(frame.leftHand == RingoHandFrame())
        #expect(frame.rightHand == RingoHandFrame())
        #expect(frame.bodyScale == RingoMotion.frame(pose: .signedOut, time: 1.3, blinkSeed: 0).bodyScale)
        #expect(frame.overlays == [.zs])
        #expect(RingoMotion.keyFrame(pose: .stuffed).bodyScale == CGSize(width: 1, height: 1))
    }

    @Test func moodPosesMoveLikeIdle() {
        for pose in [RingoPose.hungry, .strong] {
            let frame = RingoMotion.frame(pose: pose, time: 1.3, blinkSeed: 0)
            let idle = RingoMotion.frame(pose: .idle, time: 1.3, blinkSeed: 0)
            #expect(frame.bodyScale == idle.bodyScale, "\(pose)")
            #expect(frame.leftHand == idle.leftHand, "\(pose)")
            #expect(frame.rightHand == idle.rightHand, "\(pose)")
        }
    }

    @Test func moodPosesHoldTheirProps() {
        #expect(RingoPose.hungry.leftProp == .tableFork)
        #expect(RingoPose.hungry.rightProp == .spoon)
        #expect(RingoPose.strong.rightProp == .dumbbell)
        for pose in RingoPose.allCases where pose != .hungry {
            #expect(pose.leftProp == nil, "\(pose)")
        }
    }

    @Test func loadingUsesFeedChewAndSpin() {
        let frame = RingoMotion.frame(pose: .loading, time: 0.21, blinkSeed: 0)
        #expect(frame.ringRotation != 0)
        #expect(frame.mouthScale.height < 1)
        #expect(frame.cheekScale > 1)
        #expect(frame.rightHand.offset != .zero)
    }

    @Test func rightHandValuesAreLocalAndMirroredOnScreen() {
        // The right hand is drawn inside a horizontal mirror, so its local
        // rotation and x offset have the opposite sign on screen.
        let wave = RingoMotion.frame(pose: .celebrate, time: 0.25, blinkSeed: 0)
        #expect(wave.leftHand.rotation > 0)
        #expect(abs(wave.rightHand.rotation - -wave.leftHand.rotation) <= 1e-9)

        let sway = RingoMotion.frame(pose: .unreachable, time: 0, blinkSeed: 0)
        #expect(abs(sway.rightHand.rotation - -8) <= 1e-9)

        let tick = RingoMotion.frame(pose: .maintenance, time: 0, blinkSeed: 0)
        #expect(abs(tick.rightHand.rotation - -14) <= 1e-9)

        let shiver = RingoMotion.frame(pose: .serverError, time: 0.045, blinkSeed: 0)
        #expect(abs(shiver.leftHand.offset.width - shiver.rightHand.offset.width) <= 1e-9)
    }

    // MARK: - Geometry, body and clamping

    @Test func testBodyScale() {
        #expect(RingoGeometry.bodyScale(.normal) == CGSize(width: 1, height: 1))
        assertScale(RingoGeometry.bodyScale(.fat(0)), 1, 1)
        assertScale(RingoGeometry.bodyScale(.fat(0.5)), 1.225, 0.97)
        assertScale(RingoGeometry.bodyScale(.fat(1)), 1.45, 0.94)
    }

    @Test func stuffedSitsUprightWhateverTheBody() {
        for body in [RingoBody.normal, .fat(0.2), .fat(1)] {
            let transform = RingoGeometry.figureTransform(pose: .stuffed, body: body)
            #expect(transform.offset == CGSize(width: 0, height: 18))
            assertScale(transform.scale, 1, 1)
        }
        #expect(RingoGeometry.figureTransform(pose: .stuffed, body: .fat(1), holdsRing: true).offset == .zero)
    }

    @Test func nappingHandsGripTheWidenedHeldRing() {
        let grip = RingoGeometry.napGrip
        for hand in [grip.left, grip.right] {
            let distance = hypot(
                (hand.x - 100) / RingoGeometry.napShellScale.width,
                (hand.y - 104) / RingoGeometry.napShellScale.height,
            )
            #expect(abs(distance - RingoMetrics.heldRingRadius) <= RingoMetrics.heldRingWidth / 4)
        }
    }

    @Test func normalTransformUsesUprightFatAnchor() {
        let transform = RingoGeometry.figureTransform(pose: .idle, body: .fat(0.5))
        #expect(transform.offset == .zero)
        assertScale(transform.scale, 1.225, 0.97)
        #expect(transform.scaleAnchor == CGPoint(x: 100, y: 132))
    }

    @Test func macroFractionsClamp() {
        let clamped = RingoRing.macros(fat: 1.4, protein: -0.2, carbs: 0.5).clampedMacros
        #expect(clamped?.fat == 1)
        #expect(clamped?.protein == 0)
        #expect(clamped?.carbs == 0.5)

        let exact = RingoRing.macros(fat: 0, protein: 1, carbs: 0.25).clampedMacros
        #expect(exact?.fat == 0)
        #expect(exact?.protein == 1)
        #expect(exact?.carbs == 0.25)

        #expect(RingoRing.decorative.clampedMacros == nil)
    }

    // MARK: - Sizes

    @Test func sizeThresholds() {
        #expect(!RingoGeometry.showsHands(size: 39))
        #expect(RingoGeometry.showsHands(size: 40))
        #expect(!RingoGeometry.showsLegs(size: 27))
        #expect(RingoGeometry.showsLegs(size: 28))
        #expect(!RingoGeometry.showsHands(size: 16))
        #expect(!RingoGeometry.showsLegs(size: 16))
        // The ring and face are never dropped, even at the smallest sizes.
        #expect(RingoGeometry.showsRingAndFace(size: 16))
        #expect(RingoGeometry.showsRingAndFace(size: 1))
        #expect(!RingoGeometry.showsRingAndFace(size: 0))
    }

    // MARK: - Source invariants

    fileprivate static let ringoSourceURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Ui/Ringo.swift")

    @Test(.enabled(
        if: FileManager.default.isReadableFile(atPath: RingoMotionTests.ringoSourceURL.path),
        "Hosted simulator tests cannot read the source tree; run this check outside the sandbox.",
    ))
    func ringoViewIsHiddenFromAccessibilityWithNoOtherModifiers() throws {
        let source = try String(contentsOf: Self.ringoSourceURL, encoding: .utf8)
        #expect(source.components(separatedBy: ".accessibilityHidden(true)").count - 1 == 1)
        #expect(!source.contains(".accessibilityHidden(false)"))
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
            #expect(!source.contains(modifier), Comment(rawValue: modifier))
        }
    }

    // MARK: - Colours

    @Test func palette() {
        #expect(RingoPalette.limbHex == 0x1E9F95)
        #expect(RingoPalette.tintHex == 0xA6F0E8)
        #expect(RingoPalette.fatHex == 0xFFD447)
        #expect(RingoPalette.proteinHex == 0xFF6B8E)
        #expect(RingoPalette.carbsHex == 0x8CD867)
        #expect(RingoPalette.trackHex(for: .light) == 0xE6E3DC)
        #expect(RingoPalette.trackHex(for: .dark) == 0x2F3833)
        #expect(RingoPalette.inkHex == 0x1C202C)
        #expect(RingoPalette.cheekHex == 0xFF8AAA)
        #expect(RingoPalette.glintHex == 0xFFFFFF)
        #expect(RingoPalette.questionHex == 0x137A72)
        #expect(RingoPalette.questionDarkHex == 0x4FD1C5)
        #expect(RingoPalette.trackHex(for: .light) != RingoPalette.trackHex(for: .dark))
        #expect(RingoPalette.macroArcHex(0) == RingoPalette.fatHex)
        #expect(RingoPalette.macroArcHex(1) == RingoPalette.proteinHex)
        #expect(RingoPalette.macroArcHex(2) == RingoPalette.carbsHex)
    }

    // MARK: - Helpers

    private func assertScale(
        _ size: CGSize,
        _ width: CGFloat,
        _ height: CGFloat,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        #expect(abs(size.width - width) <= 1e-9, sourceLocation: sourceLocation)
        #expect(abs(size.height - height) <= 1e-9, sourceLocation: sourceLocation)
    }

    private func requireEquatable<T: Equatable>(_ value: T) -> T {
        value
    }

    private func requireSendable<T: Sendable>(_ value: T) -> T {
        value
    }
}
