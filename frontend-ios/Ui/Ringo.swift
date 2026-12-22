import SwiftUI

// Ringo, the shared family mascot: a face inside a progress ring, with little
// legs and two floating mitten hands. Geometry and colours follow
// docs/plans/co-family-design/reference/ringo-reference.html (CalCo column).
// This file is compiled into the app and the widget extension, so it uses
// SwiftUI only: no TCA, no localisation and no domain types.

// MARK: - Contract

/// The 15 Ringo poses from `ringo-spec.md` §3, in spec order.
enum RingoPose: String, CaseIterable, Sendable {
    case idle
    case loading
    case notFound
    case unreachable
    case offline
    case serverError
    case signedOut
    case forbidden
    case rateLimited
    case maintenance
    case empty
    case celebrate
    case stuffed
    case hungry
    case strong
}

/// Ringo's ring content. CalCo has no `.progress` case: its ring shows macros.
enum RingoRing: Equatable, Sendable {
    case decorative
    case macros(fat: Double, protein: Double, carbs: Double)

    /// The macro fractions, clamped to 0...1. `nil` for `.decorative`, whose
    /// fractions depend on the pose.
    var clampedMacros: (fat: Double, protein: Double, carbs: Double)? {
        guard case let .macros(fat, protein, carbs) = self else { return nil }
        return (fat.clampedUnit, protein.clampedUnit, carbs.clampedUnit)
    }
}

/// Ringo's body shape. `fat` is calories over target, 0...1.
enum RingoBody: Equatable, Sendable {
    case normal
    case fat(Double)
}

/// A second progress ring around the first, held by both hands. It follows the
/// body, so the two rings stay concentric when Ringo is wide or sitting down.
struct RingoHeldRing: Equatable, Sendable {
    let progress: Double
    let color: Color
}

// MARK: - View

/// Draws Ringo. Decorative for accessibility: adjacent text carries the
/// meaning, including progress numbers.
struct RingoView: View {
    let pose: RingoPose
    let size: CGFloat
    private let ring: RingoRing
    private let ringoBody: RingoBody
    private let heldRing: RingoHeldRing?
    private let tracksOpacity: Double
    private let animated: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var blinkSeed = Double.random(in: 0 ... 1)

    init(
        pose: RingoPose,
        size: CGFloat,
        ring: RingoRing = .decorative,
        body: RingoBody = .normal,
        heldRing: RingoHeldRing? = nil,
        tracksOpacity: Double = 1,
        animated: Bool = true,
    ) {
        self.pose = pose
        self.size = size
        self.ring = ring
        ringoBody = body
        self.heldRing = heldRing
        self.tracksOpacity = tracksOpacity
        self.animated = animated
    }

    private var isAnimating: Bool {
        animated && !reduceMotion
    }

    var body: some View {
        Group {
            if isAnimating {
                TimelineView(.animation) { timeline in
                    RingoCanvas(
                        pose: pose,
                        ring: ring,
                        ringoBody: ringoBody,
                        heldRing: heldRing,
                        tracksOpacity: tracksOpacity,
                        size: size,
                        colorScheme: colorScheme,
                        frame: RingoMotion.frame(
                            pose: pose,
                            time: timeline.date.timeIntervalSinceReferenceDate,
                            blinkSeed: blinkSeed,
                        ),
                        isAnimating: true,
                    )
                }
            } else {
                RingoCanvas(
                    pose: pose,
                    ring: ring,
                    ringoBody: ringoBody,
                    heldRing: heldRing,
                    tracksOpacity: tracksOpacity,
                    size: size,
                    colorScheme: colorScheme,
                    frame: RingoMotion.keyFrame(pose: pose),
                    isAnimating: false,
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Drawing

/// Shared 200-unit canvas measurements. Coordinates are canvas units; the
/// whole drawing is scaled by `size / 200`.
enum RingoMetrics {
    static let canvas: CGFloat = 200
    static let ringRadius: CGFloat = 62
    static let ringWidth: CGFloat = 12
    static let ringDiameter: CGFloat = ringRadius * 2
    /// The idle hands' distance from the ring centre, so the ring runs through both.
    static let heldRingRadius: CGFloat = 81
    static let heldRingWidth: CGFloat = 11
    static let ringCenter = UnitPoint(x: 0.5, y: 0.52)
    static let bodyAnchor = UnitPoint(x: 0.5, y: 0.88)
    static let eyesAnchor = UnitPoint(x: 0.5, y: 0.49)
    static let mouthAnchor = UnitPoint(x: 0.5, y: 0.58)
    static let figureRotationAnchor = UnitPoint(x: 0.5, y: 0.94)
}

private struct RingoCanvas: View {
    let pose: RingoPose
    let ring: RingoRing
    let ringoBody: RingoBody
    let heldRing: RingoHeldRing?
    let tracksOpacity: Double
    let size: CGFloat
    let colorScheme: ColorScheme
    let frame: RingoFrame
    let isAnimating: Bool

    private var figureTransform: RingoFigureTransform {
        RingoGeometry.figureTransform(pose: pose, body: ringoBody, holdsRing: heldRing != nil)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ground
            figure
            if isNapping, RingoGeometry.showsLegs(size: size) {
                RingoSoles()
            }
            RingoOverlayLayer(frame: overlayFrame, isNapping: isNapping, isAnimating: isAnimating)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        .scaleEffect(size / RingoMetrics.canvas, anchor: .topLeading)
        .frame(width: size, height: size, alignment: .topLeading)
    }

    private var isNapping: Bool {
        RingoGeometry.isNapping(pose)
    }

    /// The held ring reaches the corner where the nap's Zs float.
    private var overlayFrame: RingoFrame {
        guard isNapping, heldRing != nil else { return frame }
        var frame = frame
        frame.overlays.remove(.zs)
        return frame
    }

    private var ground: some View {
        Ellipse()
            .fill(.black.opacity(0.12))
            .frame(width: isNapping ? 118 : 92, height: 12)
            .position(x: 100, y: 189)
    }

    private var figure: some View {
        ZStack(alignment: .topLeading) {
            if !isNapping, RingoGeometry.showsLegs(size: size) {
                RingoLegs()
            }
            bodyGroup
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        .rotationEffect(.degrees(frame.figureRotation), anchor: RingoMetrics.figureRotationAnchor)
        .offset(y: frame.figureOffset.height)
        .offset(y: figureTransform.offset.height)
    }

    private var track: Color {
        RingoPalette.track(for: colorScheme).opacity(tracksOpacity)
    }

    private var hands: (left: CGPoint, right: CGPoint) {
        guard heldRing != nil else { return pose.hands }
        return isNapping ? RingoGeometry.napGrip : RingoPose.idle.hands
    }

    private var shell: some View {
        ZStack(alignment: .topLeading) {
            if let heldRing {
                RingoHeldRingView(ring: heldRing, track: track)
            }
            if RingoGeometry.showsRingAndFace(size: size) {
                RingoRingView(
                    pose: pose,
                    ring: ring,
                    track: track,
                    rotation: frame.ringRotation,
                    scale: frame.ringScale,
                )
                RingoFace()
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var features: some View {
        ZStack(alignment: .topLeading) {
            RingoEyes(kind: pose.eyes)
                .scaleEffect(x: 1, y: frame.eyeScaleY, anchor: RingoMetrics.eyesAnchor)
                .offset(frame.eyeOffset)
            RingoCheeks(scale: isNapping ? RingoGeometry.napCheekScale : frame.cheekScale)
            RingoMouth(kind: pose.mouth)
                .scaleEffect(
                    x: frame.mouthScale.width,
                    y: frame.mouthScale.height,
                    anchor: RingoMetrics.mouthAnchor,
                )
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var bodyGroup: some View {
        ZStack(alignment: .topLeading) {
            shell
                .scaleEffect(isNapping ? RingoGeometry.napShellScale : CGSize(width: 1, height: 1),
                             anchor: RingoMetrics.ringCenter)
            if pose == .hungry {
                RingoBib()
            }
            features
                .scaleEffect(isNapping ? RingoGeometry.napFeatureScale : 1, anchor: RingoMetrics.ringCenter)
                .offset(y: RingoGeometry.featureLift(pose))
            if pose == .maintenance {
                RingoHat()
            }
            if pose == .strong {
                RingoHeadband()
            }
            if RingoGeometry.showsHands(size: size) {
                RingoHand(
                    side: .left,
                    origin: hands.left,
                    motion: heldRing == nil ? frame.leftHand : RingoHandFrame(),
                    prop: heldRing == nil ? pose.leftProp : nil,
                    time: frame.time,
                    isAnimating: isAnimating,
                    colorScheme: colorScheme,
                )
                RingoHand(
                    side: .right,
                    origin: hands.right,
                    motion: heldRing == nil ? frame.rightHand : RingoHandFrame(),
                    prop: heldRing == nil ? pose.rightProp : nil,
                    time: frame.time,
                    isAnimating: isAnimating,
                    colorScheme: colorScheme,
                )
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        .scaleEffect(x: frame.bodyScale.width, y: frame.bodyScale.height, anchor: RingoMetrics.bodyAnchor)
        .scaleEffect(
            x: figureTransform.scale.width,
            y: figureTransform.scale.height,
            anchor: figureTransform.scaleAnchor.unitPoint,
        )
    }
}

/// The nap's feet: he sits facing the viewer, so only the soles show.
private struct RingoSoles: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            sole(tilt: -16).position(x: 58, y: 178)
            sole(tilt: 16).position(x: 142, y: 178)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private func sole(tilt: Double) -> some View {
        ZStack {
            Ellipse()
                .fill(RingoPalette.limb)
                .frame(width: 27, height: 33)
            Ellipse()
                .fill(.white.opacity(0.3))
                .frame(width: 14, height: 17)
                .offset(y: 3)
        }
        .rotationEffect(.degrees(tilt))
    }
}

private struct RingoLegs: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 88, y: 160))
                path.addLine(to: CGPoint(x: 86, y: 182))
                path.move(to: CGPoint(x: 112, y: 160))
                path.addLine(to: CGPoint(x: 114, y: 182))
            }
            .stroke(RingoPalette.limb, style: StrokeStyle(lineWidth: 9, lineCap: .round))
            Ellipse()
                .fill(RingoPalette.limb)
                .frame(width: 16, height: 9)
                .position(x: 84, y: 184)
            Ellipse()
                .fill(RingoPalette.limb)
                .frame(width: 16, height: 9)
                .position(x: 116, y: 184)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }
}

private struct RingoFace: View {
    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [.white, RingoPalette.tint],
                    startPoint: .top,
                    endPoint: .bottom,
                ),
            )
            .frame(width: 92, height: 92)
            .position(x: 100, y: 104)
    }
}

private struct RingoHeldRingView: View {
    let ring: RingoHeldRing
    let track: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            circle(fraction: 1, color: track)
            if ring.progress.clampedUnit > 0 {
                circle(fraction: ring.progress.clampedUnit, color: ring.color)
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private func circle(fraction: Double, color: Color) -> some View {
        Circle()
            .trim(from: 0, to: fraction)
            .stroke(color, style: StrokeStyle(lineWidth: RingoMetrics.heldRingWidth, lineCap: .round))
            .frame(width: RingoMetrics.heldRingRadius * 2, height: RingoMetrics.heldRingRadius * 2)
            .rotationEffect(.degrees(-90))
            .position(x: 100, y: 104)
    }
}

private struct RingoRingView: View {
    let pose: RingoPose
    let ring: RingoRing
    let track: Color
    let rotation: Double
    let scale: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .stroke(track, lineWidth: RingoMetrics.ringWidth)
                .frame(width: RingoMetrics.ringDiameter, height: RingoMetrics.ringDiameter)
                .position(x: 100, y: 104)
            arcs
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    @ViewBuilder private var arcs: some View {
        switch pose.ringMode {
        case .dim:
            EmptyView()
        case .broken:
            Circle()
                .trim(from: 0, to: 1)
                .stroke(
                    RingoPalette.brokenArc,
                    style: StrokeStyle(lineWidth: RingoMetrics.ringWidth, lineCap: .round, dash: [40, 26]),
                )
                .opacity(0.7)
                .frame(width: RingoMetrics.ringDiameter, height: RingoMetrics.ringDiameter)
                .rotationEffect(.degrees(-90))
                .position(x: 100, y: 104)
        case .full, .macros:
            ZStack(alignment: .topLeading) {
                ForEach(0 ..< 3, id: \.self) { index in
                    segment(index)
                }
            }
            .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
            .rotationEffect(.degrees(rotation), anchor: RingoMetrics.ringCenter)
            .scaleEffect(scale, anchor: RingoMetrics.ringCenter)
        }
    }

    private func segment(_ index: Int) -> some View {
        let fraction = fraction(index)
        let circumference = 2 * CGFloat.pi * RingoMetrics.ringRadius
        let dash = (circumference / 3 - RingoMetrics.ringWidth) * fraction
        return Circle()
            .trim(from: 0, to: dash / circumference)
            .stroke(
                RingoPalette.macroArc(index),
                style: StrokeStyle(lineWidth: RingoMetrics.ringWidth, lineCap: .round),
            )
            .opacity(fraction > 0 ? 1 : 0)
            .frame(width: RingoMetrics.ringDiameter, height: RingoMetrics.ringDiameter)
            .rotationEffect(.degrees(-90 + Double(index) * 120 + 3))
            .position(x: 100, y: 104)
    }

    private func fraction(_ index: Int) -> Double {
        switch pose.ringMode {
        case .dim, .broken:
            0
        case .full:
            1
        case .macros:
            switch ring {
            case .decorative:
                [1, 0.6, 0.8][index]
            case let .macros(fat, protein, carbs):
                [fat, protein, carbs][index].clampedUnit
            }
        }
    }
}

private struct RingoEyes: View {
    let kind: RingoEyeKind

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch kind {
            case .open, .up:
                filledEye(x: 85)
                filledEye(x: 115)
            case .closed, .happy, .x, .squeeze:
                strokePath
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    @ViewBuilder private func filledEye(x: CGFloat) -> some View {
        if kind == .open {
            Circle()
                .fill(RingoPalette.ink)
                .frame(width: 11.6, height: 11.6)
                .position(x: x, y: 98)
            Circle()
                .fill(RingoPalette.glint)
                .frame(width: 3.8, height: 3.8)
                .position(x: x + 2, y: 95.9)
        } else {
            Circle()
                .fill(RingoPalette.ink)
                .frame(width: 11.6, height: 11.6)
                .position(x: x, y: 95.5)
            Circle()
                .fill(RingoPalette.glint)
                .frame(width: 4, height: 4)
                .position(x: x + 1.8, y: 93)
        }
    }

    private var strokePath: some View {
        eyePath.stroke(
            RingoPalette.ink,
            style: StrokeStyle(lineWidth: 3.12, lineCap: .round, lineJoin: .round),
        )
    }

    private var eyePath: Path {
        var path = Path()
        for (x, sign) in [(CGFloat(85), CGFloat(1)), (115, -1)] {
            switch kind {
            case .closed:
                path.move(to: CGPoint(x: x - 6.2, y: 97))
                path.addQuadCurve(to: CGPoint(x: x + 6.2, y: 97), control: CGPoint(x: x, y: 103.3))
            case .happy:
                path.move(to: CGPoint(x: x - 6.2, y: 100.6))
                path.addQuadCurve(to: CGPoint(x: x + 6.2, y: 100.6), control: CGPoint(x: x, y: 92.7))
            case .x:
                path.move(to: CGPoint(x: x - 4.5, y: 93.5))
                path.addLine(to: CGPoint(x: x + 4.5, y: 102.5))
                path.move(to: CGPoint(x: x + 4.5, y: 93.5))
                path.addLine(to: CGPoint(x: x - 4.5, y: 102.5))
            case .squeeze:
                path.move(to: CGPoint(x: x - 5 * sign, y: 93.5))
                path.addLine(to: CGPoint(x: x + 4.5 * sign, y: 98))
                path.addLine(to: CGPoint(x: x - 5 * sign, y: 102.5))
            case .open, .up:
                break
            }
        }
        return path
    }
}

private struct RingoCheeks: View {
    let scale: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            cheek.position(x: 76, y: 111)
            cheek.position(x: 124, y: 111)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var cheek: some View {
        Ellipse()
            .fill(RingoPalette.cheek.opacity(0.45))
            .frame(width: 15, height: 9)
            .scaleEffect(scale)
    }
}

private struct RingoMouth: View {
    let kind: RingoMouthKind

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch kind {
            case .smile:
                stroke(smilePath)
            case .lick:
                stroke(smilePath)
                tonguePath.fill(RingoPalette.tongue)
            case .wobbly:
                stroke(wobblyPath)
            case .flat:
                stroke(flatPath)
            case .big:
                bigMouth
            case .chew:
                chewMouth
            case .o:
                Ellipse()
                    .fill(RingoPalette.ink)
                    .frame(width: 7.2, height: 9)
                    .position(x: 100, y: 117)
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private func stroke(_ path: Path) -> some View {
        path.stroke(
            RingoPalette.ink,
            style: StrokeStyle(lineWidth: 3.15, lineCap: .round, lineJoin: .round),
        )
    }

    private var bigMouth: some View {
        ZStack(alignment: .topLeading) {
            bigMouthPath
                .stroke(RingoPalette.ink, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            bigMouthPath
                .fill(RingoPalette.ink)
            Ellipse()
                .fill(RingoPalette.cheek)
                .frame(width: 8, height: 4.6)
                .position(x: 100, y: 121)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var chewMouth: some View {
        ZStack(alignment: .topLeading) {
            chewMouthPath
                .stroke(RingoPalette.ink, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            chewMouthPath
                .fill(RingoPalette.ink)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var smilePath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 93.7, y: 115.1))
        path.addQuadCurve(to: CGPoint(x: 106.3, y: 115.1), control: CGPoint(x: 100, y: 121.4))
        return path
    }

    private var tonguePath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 101, y: 119.5))
        path.addQuadCurve(to: CGPoint(x: 106.5, y: 125), control: CGPoint(x: 102, y: 127))
        path.addQuadCurve(to: CGPoint(x: 107, y: 117.5), control: CGPoint(x: 109.5, y: 123))
        path.closeSubpath()
        return path
    }

    private var wobblyPath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 91.9, y: 116.9))
        path.addQuadCurve(to: CGPoint(x: 100, y: 116.9), control: CGPoint(x: 95.95, y: 112.4))
        path.addQuadCurve(to: CGPoint(x: 108.1, y: 116.9), control: CGPoint(x: 104.05, y: 121.4))
        return path
    }

    private var flatPath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 94.6, y: 116))
        path.addLine(to: CGPoint(x: 105.4, y: 116))
        return path
    }

    private var bigMouthPath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 90.1, y: 112.4))
        path.addQuadCurve(to: CGPoint(x: 109.9, y: 112.4), control: CGPoint(x: 100, y: 129.5))
        path.closeSubpath()
        return path
    }

    private var chewMouthPath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 92.8, y: 114.2))
        path.addQuadCurve(to: CGPoint(x: 107.2, y: 114.2), control: CGPoint(x: 100, y: 123.2))
        path.closeSubpath()
        return path
    }
}

private struct RingoHat: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 64, y: 48))
                path.addQuadCurve(to: CGPoint(x: 136, y: 48), control: CGPoint(x: 100, y: 4))
                path.closeSubpath()
            }
            .fill(RingoPalette.hat)
            Path(roundedRect: CGRect(x: 96.5, y: 16, width: 7, height: 31), cornerRadius: 3.5)
                .fill(RingoPalette.hatBand)
            Path(roundedRect: CGRect(x: 56, y: 44, width: 88, height: 9), cornerRadius: 4.5)
                .fill(RingoPalette.hatBand)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }
}

/// Drawn behind the features, so the tongue stays on top.
private struct RingoBib: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            bib.fill(.white)
            bib.stroke(RingoPalette.macroArc(1), style: StrokeStyle(lineWidth: 2.6, lineJoin: .round))
            heart.fill(RingoPalette.macroArc(1))
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var bib: Path {
        var path = Path()
        path.move(to: CGPoint(x: 70, y: 125))
        path.addQuadCurve(to: CGPoint(x: 130, y: 125), control: CGPoint(x: 100, y: 133))
        path.addQuadCurve(to: CGPoint(x: 100, y: 155), control: CGPoint(x: 124, y: 153))
        path.addQuadCurve(to: CGPoint(x: 70, y: 125), control: CGPoint(x: 76, y: 153))
        path.closeSubpath()
        return path
    }

    private var heart: Path {
        var path = Path()
        path.move(to: CGPoint(x: 100, y: 148))
        path.addCurve(
            to: CGPoint(x: 100, y: 139),
            control1: CGPoint(x: 91, y: 142),
            control2: CGPoint(x: 94, y: 135),
        )
        path.addCurve(
            to: CGPoint(x: 100, y: 148),
            control1: CGPoint(x: 106, y: 135),
            control2: CGPoint(x: 109, y: 142),
        )
        path.closeSubpath()
        return path
    }
}

private struct RingoHeadband: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 66, y: 73))
                path.addQuadCurve(to: CGPoint(x: 134, y: 73), control: CGPoint(x: 100, y: 63))
                path.addLine(to: CGPoint(x: 142.5, y: 87.5))
                path.addQuadCurve(to: CGPoint(x: 57.5, y: 87.5), control: CGPoint(x: 100, y: 77))
                path.closeSubpath()
            }
            .fill(RingoPalette.macroArc(1))
            Path { path in
                path.move(to: CGPoint(x: 61.6, y: 80))
                path.addQuadCurve(to: CGPoint(x: 138.4, y: 80), control: CGPoint(x: 100, y: 70.5))
            }
            .stroke(.white, lineWidth: 1.6)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }
}

// MARK: - Hands and props

private enum RingoHandSide {
    case left
    case right
}

enum RingoProp: Equatable {
    case fork
    case plug
    case wrench
    case plate
    case palm
    case tableFork
    case spoon
    case dumbbell
}

private struct RingoHand: View {
    let side: RingoHandSide
    let origin: CGPoint
    let motion: RingoHandFrame
    let prop: RingoProp?
    let time: Double
    let isAnimating: Bool
    let colorScheme: ColorScheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let prop {
                RingoPropView(
                    prop: prop,
                    time: time,
                    isAnimating: isAnimating,
                    colorScheme: colorScheme,
                )
            }
            if prop == .palm {
                RingoPalm()
            } else {
                RingoMitt()
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        // The reference animates the inner hand group and mirrors the outer
        // wrapper: rotation and x translation stay in the hand's local space
        // and the right hand's mirror flips them on screen.
        .rotationEffect(.degrees(motion.rotation))
        .offset(motion.offset)
        .scaleEffect(x: side == .right ? -1 : 1, y: 1)
        .position(x: origin.x, y: origin.y)
    }
}

private struct RingoMitt: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(RingoPalette.limb)
                .frame(width: 19, height: 19)
                .position(x: 100, y: 100)
            Circle()
                .fill(RingoPalette.limb)
                .frame(width: 9.2, height: 9.2)
                .position(x: 93, y: 96)
            Circle()
                .fill(.white.opacity(0.35))
                .frame(width: 5.2, height: 5.2)
                .position(x: 97.5, y: 96.5)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }
}

private struct RingoPalm: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(RingoPalette.limb)
                .frame(width: 21, height: 21)
                .position(x: 100, y: 100)
            ForEach(0 ..< 4, id: \.self) { index in
                let x = [-7, -2.3, 2.3, 7][index]
                Path(
                    roundedRect: CGRect(
                        x: 100 + x - 2.2,
                        y: 100 - 19 + abs(Double(index) - 1.5) * 2,
                        width: 4.4,
                        height: 12,
                    ),
                    cornerRadius: 2.2,
                )
                .fill(RingoPalette.limb)
            }
            Circle()
                .fill(RingoPalette.limb)
                .frame(width: 8, height: 8)
                .position(x: 88, y: 102)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }
}

private struct RingoPropView: View {
    let prop: RingoProp
    let time: Double
    let isAnimating: Bool
    let colorScheme: ColorScheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch prop {
            case .fork:
                fork
            case .plug:
                plug
            case .wrench:
                wrench
            case .plate:
                plate
            case .palm:
                EmptyView()
            case .tableFork:
                tableFork
            case .spoon:
                spoon
            case .dumbbell:
                dumbbell
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        .offset(x: 100, y: 100)
    }

    private var fork: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: -2))
                path.addLine(to: CGPoint(x: 6, y: -32))
            }
            .stroke(RingoPalette.fork, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            Path { path in
                path.move(to: CGPoint(x: 12, y: -34))
                path.addLine(to: CGPoint(x: 11, y: -45))
                path.move(to: CGPoint(x: 6, y: -34))
                path.addLine(to: CGPoint(x: 6, y: -46))
                path.move(to: CGPoint(x: 0, y: -34))
                path.addLine(to: CGPoint(x: 1, y: -45))
            }
            .stroke(RingoPalette.fork, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            Path { path in
                path.move(to: CGPoint(x: 12, y: -35))
                path.addQuadCurve(to: CGPoint(x: 0, y: -35), control: CGPoint(x: 6, y: -28))
            }
            .stroke(RingoPalette.fork, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    /// Held upright, unlike the loading `fork`, which leans towards his mouth.
    private var tableFork: some View {
        ZStack(alignment: .topLeading) {
            cutleryHandle
            Path { path in
                path.move(to: CGPoint(x: -7, y: -46))
                path.addLine(to: CGPoint(x: -7, y: -37))
                path.addQuadCurve(to: CGPoint(x: 0, y: -31), control: CGPoint(x: -7, y: -31))
                path.addQuadCurve(to: CGPoint(x: 7, y: -37), control: CGPoint(x: 7, y: -31))
                path.addLine(to: CGPoint(x: 7, y: -46))
                path.move(to: CGPoint(x: 0, y: -46))
                path.addLine(to: CGPoint(x: 0, y: -32))
            }
            .stroke(RingoPalette.fork, style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var spoon: some View {
        ZStack(alignment: .topLeading) {
            cutleryHandle
            Ellipse()
                .fill(RingoPalette.fork)
                .frame(width: 14, height: 19)
                .position(x: 0, y: -40)
            Ellipse()
                .fill(RingoPalette.spoonBowl)
                .frame(width: 7, height: 12)
                .position(x: -1.5, y: -41)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var cutleryHandle: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: -4))
            path.addLine(to: CGPoint(x: 0, y: -32))
        }
        .stroke(RingoPalette.fork, style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
    }

    private var dumbbell: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: -17, y: 0))
                path.addLine(to: CGPoint(x: 17, y: 0))
            }
            .stroke(RingoPalette.dumbbellBar, lineWidth: 4.5)
            Path(roundedRect: CGRect(x: -24, y: -11, width: 8, height: 22), cornerRadius: 3)
                .fill(RingoPalette.dumbbellWeight)
            Path(roundedRect: CGRect(x: 16, y: -11, width: 8, height: 22), cornerRadius: 3)
                .fill(RingoPalette.dumbbellWeight)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        .rotationEffect(.degrees(-12), anchor: .topLeading)
    }

    private var plug: some View {
        let sparkOpacity = isAnimating ? (RingoMotion.cycle(time, period: 0.7) < 0.5 ? 1.0 : 0.0) : 1.0
        return ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: 2, y: 8))
                path.addCurve(
                    to: CGPoint(x: 44, y: 60),
                    control1: CGPoint(x: -4, y: 36),
                    control2: CGPoint(x: 18, y: 52),
                )
            }
            .stroke(RingoPalette.plugCable, style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
            Path(roundedRect: CGRect(x: -8, y: -9, width: 17, height: 17), cornerRadius: 4)
                .fill(RingoPalette.plug)
            Path(roundedRect: CGRect(x: -16, y: -6, width: 8, height: 3.2), cornerRadius: 1.2)
                .fill(RingoPalette.plugMetal)
            Path(roundedRect: CGRect(x: -16, y: 1.5, width: 8, height: 3.2), cornerRadius: 1.2)
                .fill(RingoPalette.plugMetal)
            Path { path in
                path.move(to: CGPoint(x: -22, y: -12))
                path.addLine(to: CGPoint(x: -27, y: -17))
                path.move(to: CGPoint(x: -24, y: -1))
                path.addLine(to: CGPoint(x: -31, y: -1))
                path.move(to: CGPoint(x: -22, y: 10))
                path.addLine(to: CGPoint(x: -27, y: 15))
            }
            .stroke(RingoPalette.spark, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
            .opacity(sparkOpacity)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var wrench: some View {
        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: -2, y: -2))
                path.addLine(to: CGPoint(x: -18, y: -22))
            }
            .stroke(RingoPalette.wrench, style: StrokeStyle(lineWidth: 6, lineCap: .round))
            Circle()
                .fill(RingoPalette.wrench)
                .frame(width: 17, height: 17)
                .position(x: -21, y: -27)
            notch
                .fill(colorScheme == .dark ? RingoPalette.cardDark : RingoPalette.card)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var notch: Path {
        let transform = CGAffineTransform(translationX: -21, y: -33)
            .rotated(by: -40 * .pi / 180)
            .translatedBy(x: 21, y: 33)
        return Path(CGRect(x: -25, y: -38, width: 7, height: 8)).applying(transform)
    }

    private var plate: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(.white)
                .frame(width: 34, height: 34)
                .position(x: -18, y: -14)
            Circle()
                .stroke(RingoPalette.plateRim, lineWidth: 3)
                .frame(width: 34, height: 34)
                .position(x: -18, y: -14)
            Circle()
                .stroke(RingoPalette.plateInner, lineWidth: 2)
                .frame(width: 22, height: 22)
                .position(x: -18, y: -14)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }
}

// MARK: - Overlays

private struct RingoOverlayLayer: View {
    let frame: RingoFrame
    let isNapping: Bool
    let isAnimating: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if frame.overlays.contains(.question) {
                question
            }
            if frame.overlays.contains(.cloud) {
                cloud
            }
            if frame.overlays.contains(.sweat) {
                sweat
            }
            if frame.overlays.contains(.zs) {
                zs
            }
            if frame.overlays.contains(.sparkles) {
                sparkles
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private var question: some View {
        let phase = isAnimating ? RingoMotion.cycle(frame.time, period: 1.6) : 0
        let bob = -3 * (1 - cos(2 * .pi * phase))
        let rotation = isAnimating ? -6 + 6 * (1 - cos(2 * .pi * phase)) : 0
        return Text("?")
            .font(.system(size: 34, weight: .heavy, design: .rounded))
            .foregroundStyle(RingoPalette.question)
            .rotationEffect(.degrees(rotation))
            .offset(y: bob)
            .position(x: 168, y: 37)
    }

    private var sweat: some View {
        let phase = isAnimating ? RingoMotion.cycle(frame.time, period: 1.8) : 0
        let opacity = isAnimating ? sweatOpacity(phase) : 1
        return sweatPath
            .fill(RingoPalette.sweat)
            .offset(y: 26 * phase)
            .opacity(opacity)
    }

    private func sweatOpacity(_ phase: Double) -> Double {
        if phase < 0.15 {
            return phase / 0.15
        }
        return (1 - phase) / 0.85
    }

    private var sweatPath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 158, y: 62))
        path.addQuadCurve(to: CGPoint(x: 158, y: 76), control: CGPoint(x: 165, y: 72))
        path.addQuadCurve(to: CGPoint(x: 158, y: 62), control: CGPoint(x: 151, y: 72))
        path.closeSubpath()
        return path
    }

    private var cloud: some View {
        let phase = isAnimating ? RingoMotion.cycle(frame.time, period: 4) : 0
        let drift = isAnimating ? -6 * cos(2 * .pi * phase) : 0
        return ZStack(alignment: .topLeading) {
            cloudPath.fill(RingoPalette.cloud)
            ForEach(0 ..< 3, id: \.self) { index in
                rainDrop(index)
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
        .offset(x: drift)
    }

    private func rainDrop(_ index: Int) -> some View {
        let phase = isAnimating ? RingoMotion.cycle(frame.time, period: 1.1, delay: Double(index) * 0.35) : 0
        let opacity = isAnimating ? min(phase / 0.2, 1) * (1 - max(0, (phase - 0.2) / 0.8)) : 1
        let x = [84.0, 100, 116][index]
        return Path { path in
            path.move(to: CGPoint(x: x, y: 42))
            path.addLine(to: CGPoint(x: x - 2, y: 48))
        }
        .stroke(RingoPalette.rain, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
        .offset(y: 22 * phase)
        .opacity(opacity)
    }

    private var cloudPath: Path {
        var path = Path()
        path.move(to: CGPoint(x: 70, y: 22))
        path.addRingoArc(
            from: CGPoint(x: 70, y: 22),
            to: CGPoint(x: 92, y: 13),
            radius: 12,
            largeArc: false,
            sweep: true,
        )
        path.addRingoArc(
            from: CGPoint(x: 92, y: 13),
            to: CGPoint(x: 120, y: 17),
            radius: 15,
            largeArc: false,
            sweep: true,
        )
        path.addRingoArc(
            from: CGPoint(x: 120, y: 17),
            to: CGPoint(x: 123, y: 38),
            radius: 11,
            largeArc: false,
            sweep: true,
        )
        path.addLine(to: CGPoint(x: 71, y: 38))
        path.addRingoArc(
            from: CGPoint(x: 71, y: 38),
            to: CGPoint(x: 70, y: 22),
            radius: 9,
            largeArc: false,
            sweep: true,
        )
        path.closeSubpath()
        return path
    }

    private var zs: some View {
        ZStack(alignment: .topLeading) {
            ForEach(0 ..< 3, id: \.self) { index in
                zGlyph(index)
            }
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private func zGlyph(_ index: Int) -> some View {
        let sizes: [CGFloat] = [16, 20, 25]
        let size = sizes[index]
        let phase = isAnimating ? RingoMotion.cycle(frame.time, period: 3, delay: Double(index)) : 0
        let opacity = isAnimating ? min(phase / 0.2, 1) * (1 - max(0, (phase - 0.2) / 0.8)) : 1
        // The nap spreads its Zs out so the still frame, which widgets use, reads as "zzZ".
        let scale = isNapping && !isAnimating ? 1 : 0.6 + 0.55 * phase
        let position = isNapping
            ? RingoGeometry.napZs[index]
            : CGPoint(x: 148 + size * 0.3, y: 52 - size * 0.35)
        return Text(index == 2 ? "Z" : "z")
            .font(.system(size: size, weight: .heavy, design: .rounded))
            .foregroundStyle(RingoPalette.zzz)
            .scaleEffect(scale)
            .opacity(opacity)
            .offset(x: 14 * phase, y: -30 * phase)
            .position(position)
    }

    private var sparkles: some View {
        ZStack(alignment: .topLeading) {
            sparkle(x: 30, y: 96, size: 7, color: RingoPalette.sparkleGold, delay: 0)
            sparkle(x: 172, y: 98, size: 6, color: RingoPalette.sparklePink, delay: 0.6)
            sparkle(x: 100, y: 24, size: 6, color: RingoPalette.sparkleBlue, delay: 1.1)
        }
        .frame(width: RingoMetrics.canvas, height: RingoMetrics.canvas, alignment: .topLeading)
    }

    private func sparkle(x: CGFloat, y: CGFloat, size: CGFloat, color: Color, delay: Double) -> some View {
        let phase = isAnimating ? RingoMotion.cycle(frame.time, period: 1.8, delay: delay) : 0.5
        let scale = isAnimating ? (1 - cos(2 * .pi * phase)) / 2 : 1
        return StarShape()
            .fill(color)
            .frame(width: size * 2, height: size * 2)
            .scaleEffect(scale)
            .opacity(scale)
            .position(x: x, y: y)
    }
}

private struct StarShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = rect.midX
        let y = rect.midY
        let sx = rect.width / 2
        let sy = rect.height / 2
        path.move(to: CGPoint(x: x, y: y - sy))
        path.addQuadCurve(to: CGPoint(x: x + sx, y: y), control: CGPoint(x: x, y: y))
        path.addQuadCurve(to: CGPoint(x: x, y: y + sy), control: CGPoint(x: x, y: y))
        path.addQuadCurve(to: CGPoint(x: x - sx, y: y), control: CGPoint(x: x, y: y))
        path.addQuadCurve(to: CGPoint(x: x, y: y - sy), control: CGPoint(x: x, y: y))
        path.closeSubpath()
        return path
    }
}

// MARK: - Motion

enum RingoOverlay: String, CaseIterable, Sendable {
    case question
    case sweat
    case cloud
    case zs
    case hat
    case sparkles
    case confetti
}

/// Hand animation in the hand's local space, matching the reference keyframes.
/// The right hand is mirrored when drawn, so its on-screen rotation and x
/// offset have the opposite sign.
struct RingoHandFrame: Equatable, Sendable {
    var offset: CGSize = .zero
    var rotation: Double = 0
}

struct RingoFrame: Equatable, Sendable {
    var time: Double = 0
    var bodyScale = CGSize(width: 1, height: 1)
    var figureOffset: CGSize = .zero
    var figureRotation: Double = 0
    var ringRotation: Double = 0
    var ringScale: CGFloat = 1
    var leftHand = RingoHandFrame()
    var rightHand = RingoHandFrame()
    var eyeScaleY: CGFloat = 1
    var eyeOffset: CGSize = .zero
    var mouthScale = CGSize(width: 1, height: 1)
    var cheekScale: CGFloat = 1
    var overlays: Set<RingoOverlay> = []
}

enum RingoMotion {
    static let breatheDuration: Double = 3.2
    static let signedOutBreatheDuration: Double = 4.5
    static let handBobDuration: Double = 2.4
    static let feedDuration: Double = 1.2
    static let chewDuration: Double = 0.42
    static let spinDuration: Double = 1.3
    static let maintenanceSpinDuration: Double = 6
    static let celebrateHopDuration: Double = 0.8
    static let celebrateWaveDuration: Double = 0.5
    static let celebrateDuration: Double = 1.6

    static func frame(pose: RingoPose, time: Double, blinkSeed: Double) -> RingoFrame {
        var frame = RingoFrame()
        frame.time = time
        frame.overlays = pose.overlays
        if pose.eyes.allowsBlink {
            frame.eyeScaleY = blink(time: time, seed: blinkSeed)
        }
        switch pose {
        case .idle, .hungry, .strong, .empty, .offline, .forbidden, .maintenance, .notFound, .unreachable:
            frame.bodyScale = breathe(time, duration: breatheDuration)
        case .signedOut, .stuffed:
            frame.bodyScale = breathe(time, duration: signedOutBreatheDuration)
        case .rateLimited:
            frame.bodyScale = pant(time)
        case .celebrate:
            frame.bodyScale = celebrateSquash(time)
            frame.figureOffset.height = celebrateHop(time)
            frame.ringScale = celebratePulse(time)
        case .serverError:
            frame.figureRotation = wobble(time)
        case .loading:
            break
        }
        switch pose {
        case .idle, .hungry, .strong, .empty, .offline, .loading:
            frame.leftHand.offset.height = handBob(time)
            frame.rightHand.offset.height = handBob(time - handBobDuration / 2)
        case .notFound:
            frame.leftHand.offset.height = handBob(time)
            frame.eyeOffset = look(time)
        case .unreachable:
            frame.leftHand.offset.height = handBob(time)
            frame.rightHand.rotation = sway(time)
        case .serverError:
            // Both hands share the reference's shiver phase; the right hand's
            // mirror makes them shake towards each other on screen.
            frame.leftHand.offset.width = shiver(time)
            frame.rightHand.offset.width = shiver(time)
        case .forbidden, .maintenance:
            frame.leftHand.offset.height = handBob(time)
        case .celebrate:
            frame.leftHand = wave(time)
            frame.rightHand = wave(time - celebrateWaveDuration / 2)
        case .signedOut, .rateLimited, .stuffed:
            break
        }
        if pose == .loading {
            frame.rightHand.offset = feedOffset(time)
            let chew = chew(time)
            frame.mouthScale = chew.mouth
            frame.cheekScale = chew.cheek
            frame.ringRotation = spin(time, duration: spinDuration)
        }
        if pose == .maintenance {
            frame.rightHand.rotation = tick(time)
            frame.ringRotation = spin(time, duration: maintenanceSpinDuration)
        }
        return frame
    }

    static func keyFrame(pose: RingoPose) -> RingoFrame {
        var frame = RingoFrame()
        frame.overlays = pose.overlays
        if pose == .celebrate {
            frame.leftHand.rotation = -12
            frame.rightHand.rotation = -12
        }
        return frame
    }

    static func isFinished(pose: RingoPose, time: Double) -> Bool {
        pose == .celebrate && time >= celebrateDuration
    }

    /// `time` wrapped into a 0..<1 phase for `period`, shifted by `delay`.
    static func cycle(_ time: Double, period: Double, delay: Double = 0) -> Double {
        guard period > 0 else { return 0 }
        let phase = (time - delay).truncatingRemainder(dividingBy: period) / period
        return phase < 0 ? phase + 1 : phase
    }

    static func easeInOut(_ value: Double) -> Double {
        let x = value.clampedUnit
        return x * x * (3 - 2 * x)
    }

    private static func breathe(_ time: Double, duration: Double) -> CGSize {
        let amount = (1 - cos(2 * .pi * time / duration)) / 2
        return CGSize(width: 1 + 0.015 * amount, height: 1 + 0.035 * amount)
    }

    private static func handBob(_ time: Double) -> CGFloat {
        CGFloat(-3 * (1 - cos(2 * .pi * time / handBobDuration)))
    }

    private static func feedOffset(_ time: Double) -> CGSize {
        let phase = cycle(time, period: feedDuration)
        let amount: Double = if phase < 0.45 {
            easeInOut(phase / 0.45)
        } else if phase <= 0.6 {
            1
        } else {
            easeInOut((1 - phase) / 0.4)
        }
        // Local space: the right hand's mirror turns this into the on-screen
        // (-46, -14) feed toward the face.
        return CGSize(width: 46 * amount, height: -14 * amount)
    }

    private static func chew(_ time: Double) -> (mouth: CGSize, cheek: CGFloat) {
        let amount = (1 - cos(2 * .pi * time / chewDuration)) / 2
        return (
            CGSize(width: 1 + 0.15 * amount, height: 1 - 0.75 * amount),
            CGFloat(1 + 0.35 * amount),
        )
    }

    private static func spin(_ time: Double, duration: Double) -> Double {
        cycle(time, period: duration) * 360
    }

    private static func look(_ time: Double) -> CGSize {
        let phase = cycle(time, period: 4)
        let keys: [(Double, CGSize)] = [
            (0, .zero),
            (0.18, .zero),
            (0.26, CGSize(width: -4, height: 0)),
            (0.44, CGSize(width: -4, height: 0)),
            (0.52, CGSize(width: 4, height: -1)),
            (0.70, CGSize(width: 4, height: -1)),
            (0.78, CGSize(width: 0, height: -3)),
            (0.92, CGSize(width: 0, height: -3)),
            (1, .zero),
        ]
        return interpolate(phase, keys)
    }

    private static func interpolate(_ phase: Double, _ keys: [(Double, CGSize)]) -> CGSize {
        guard let first = keys.first else { return .zero }
        if phase <= first.0 {
            return first.1
        }
        for index in 1 ..< keys.count {
            let (startTime, startValue) = keys[index - 1]
            let (endTime, endValue) = keys[index]
            if phase <= endTime {
                let local = easeInOut((phase - startTime) / max(endTime - startTime, .ulpOfOne))
                return CGSize(
                    width: startValue.width + (endValue.width - startValue.width) * local,
                    height: startValue.height + (endValue.height - startValue.height) * local,
                )
            }
        }
        return keys[keys.count - 1].1
    }

    private static func wobble(_ time: Double) -> Double {
        -7 * sin(2 * .pi * time / 1.6)
    }

    private static func shiver(_ time: Double) -> CGFloat {
        CGFloat(sin(2 * .pi * time / 0.18))
    }

    private static func sway(_ time: Double) -> Double {
        -8 * cos(2 * .pi * time / 2.4)
    }

    private static func tick(_ time: Double) -> Double {
        -2 - 12 * cos(2 * .pi * time / 0.7)
    }

    private static func pant(_ time: Double) -> CGSize {
        let amount = (1 - cos(2 * .pi * time / 0.5)) / 2
        return CGSize(width: 1 + 0.04 * amount, height: 1 - 0.05 * amount)
    }

    private static func celebrateHop(_ time: Double) -> CGFloat {
        let phase = cycle(time, period: celebrateHopDuration)
        if phase < 0.45 {
            return CGFloat(-26 * easeInOut(phase / 0.45))
        }
        return CGFloat(-26 * (1 - easeInOut((phase - 0.45) / 0.55)))
    }

    private static func celebrateSquash(_ time: Double) -> CGSize {
        let phase = cycle(time, period: celebrateHopDuration)
        let keys: [(Double, CGSize)] = [
            (0, CGSize(width: 1.1, height: 0.9)),
            (0.2, CGSize(width: 0.95, height: 1.07)),
            (0.45, CGSize(width: 1, height: 1)),
            (1, CGSize(width: 1.1, height: 0.9)),
        ]
        return interpolate(phase, keys)
    }

    private static func celebratePulse(_ time: Double) -> CGFloat {
        let amount = (1 - cos(2 * .pi * time / celebrateHopDuration)) / 2
        return CGFloat(1 + 0.06 * amount)
    }

    private static func wave(_ time: Double) -> RingoHandFrame {
        let amount = (1 - cos(2 * .pi * time / celebrateWaveDuration)) / 2
        return RingoHandFrame(
            offset: CGSize(width: 0, height: -6 * amount),
            rotation: -18 + 36 * amount,
        )
    }

    private static func blink(time: Double, seed: Double) -> CGFloat {
        let period = 3.6 + 3 * seed.clampedUnit
        let phase = cycle(time + seed * period, period: period)
        if phase < 0.93 {
            return 1
        }
        if phase < 0.955 {
            return CGFloat(1 - (phase - 0.93) / 0.025 * 0.92)
        }
        return CGFloat(0.08 + (phase - 0.955) / 0.045 * 0.92)
    }
}

// MARK: - Geometry

/// Pure geometry shared by the renderer and the tests.
enum RingoGeometry {
    static func showsHands(size: CGFloat) -> Bool {
        size >= 40
    }

    static func showsLegs(size: CGFloat) -> Bool {
        size >= 28
    }

    /// The ring and face are drawn at every size; only hands and legs drop out.
    static func showsRingAndFace(size: CGFloat) -> Bool {
        size > 0
    }

    static func bodyScale(_ body: RingoBody) -> CGSize {
        guard case let .fat(value) = body else { return CGSize(width: 1, height: 1) }
        let x = value.clampedUnit
        return CGSize(width: 1 + 0.45 * x, height: 1 - 0.06 * x)
    }

    static func isNapping(_ pose: RingoPose) -> Bool {
        pose == .stuffed
    }

    /// The nap widens the rings and face only. Eyes, cheeks and mouth keep
    /// their proportions, so the face stays readable on the wide body.
    static let napShellScale = CGSize(width: 1.3, height: 0.95)
    static let napFeatureScale: CGFloat = 1.1
    static let napFeatureLift: CGFloat = -5
    static let napCheekScale: CGFloat = 1.25
    /// Makes room for the bib under his mouth.
    static let hungryFeatureLift: CGFloat = -5

    static func featureLift(_ pose: RingoPose) -> CGFloat {
        switch pose {
        case .stuffed: napFeatureLift
        case .hungry: hungryFeatureLift
        default: 0
        }
    }

    static let napZs = [CGPoint(x: 166, y: 58), CGPoint(x: 178, y: 40), CGPoint(x: 193, y: 18)]

    /// The idle grip moved out with `napShellScale`, so both hands stay on the held ring.
    static let napGrip: (left: CGPoint, right: CGPoint) = {
        let idle = RingoPose.idle.hands
        func moved(_ hand: CGPoint) -> CGPoint {
            CGPoint(
                x: 100 + (hand.x - 100) * napShellScale.width,
                y: 104 + (hand.y - 104) * napShellScale.height,
            )
        }
        return (moved(idle.left), moved(idle.right))
    }()

    static func figureTransform(
        pose: RingoPose,
        body: RingoBody,
        holdsRing: Bool = false,
    ) -> RingoFigureTransform {
        if isNapping(pose) {
            return RingoFigureTransform(
                // The held ring already reaches the ground.
                offset: CGSize(width: 0, height: holdsRing ? 0 : 18),
                scale: CGSize(width: 1, height: 1),
                scaleAnchor: CGPoint(x: 100, y: 104),
            )
        }
        return RingoFigureTransform(
            offset: .zero,
            scale: bodyScale(body),
            scaleAnchor: CGPoint(x: 100, y: 132),
        )
    }
}

struct RingoFigureTransform: Equatable, Sendable {
    var offset: CGSize
    var scale: CGSize
    var scaleAnchor: CGPoint
}

// MARK: - Pose tables

enum RingoEyeKind: Equatable {
    case open
    case closed
    case happy
    case x
    case squeeze
    case up

    var allowsBlink: Bool {
        self == .open || self == .up
    }
}

enum RingoMouthKind {
    case smile
    case lick
    case big
    case chew
    case o
    case wobbly
    case flat
}

enum RingoRingMode {
    case macros
    case full
    case dim
    case broken
}

extension RingoPose {
    var eyes: RingoEyeKind {
        switch self {
        case .idle, .loading, .notFound, .unreachable, .forbidden, .maintenance, .hungry: .open
        case .offline, .empty: .up
        case .serverError: .x
        case .signedOut, .stuffed: .closed
        case .rateLimited: .squeeze
        case .celebrate, .strong: .happy
        }
    }

    var mouth: RingoMouthKind {
        switch self {
        case .idle, .maintenance, .empty, .stuffed: .smile
        case .loading: .chew
        case .notFound, .unreachable, .offline: .wobbly
        case .serverError, .signedOut, .rateLimited: .o
        case .forbidden: .flat
        case .celebrate, .strong: .big
        case .hungry: .lick
        }
    }

    var ringMode: RingoRingMode {
        switch self {
        case .unreachable, .offline, .signedOut: .dim
        case .serverError: .broken
        case .celebrate: .full
        default: .macros
        }
    }

    var hands: (left: CGPoint, right: CGPoint) {
        switch self {
        case .idle, .loading: (CGPoint(x: 24, y: 132), CGPoint(x: 176, y: 132))
        case .notFound: (CGPoint(x: 24, y: 132), CGPoint(x: 150, y: 74))
        case .unreachable: (CGPoint(x: 24, y: 132), CGPoint(x: 174, y: 128))
        case .offline: (CGPoint(x: 26, y: 140), CGPoint(x: 174, y: 140))
        case .serverError: (CGPoint(x: 58, y: 122), CGPoint(x: 142, y: 122))
        case .signedOut: (CGPoint(x: 30, y: 146), CGPoint(x: 170, y: 146))
        case .forbidden: (CGPoint(x: 24, y: 132), CGPoint(x: 164, y: 60))
        case .rateLimited: (CGPoint(x: 74, y: 160), CGPoint(x: 126, y: 160))
        case .maintenance: (CGPoint(x: 24, y: 132), CGPoint(x: 176, y: 126))
        case .empty: (CGPoint(x: 24, y: 132), CGPoint(x: 176, y: 118))
        case .celebrate: (CGPoint(x: 34, y: 50), CGPoint(x: 166, y: 50))
        // Swapped sides turn the thumbs inwards, so the mitts rest on his tummy.
        case .stuffed: (CGPoint(x: 124, y: 141), CGPoint(x: 76, y: 141))
        case .hungry: (CGPoint(x: 22, y: 126), CGPoint(x: 178, y: 126))
        case .strong: (CGPoint(x: 24, y: 132), CGPoint(x: 180, y: 84))
        }
    }

    var leftProp: RingoProp? {
        self == .hungry ? .tableFork : nil
    }

    var rightProp: RingoProp? {
        switch self {
        case .hungry: .spoon
        case .strong: .dumbbell
        case .loading: .fork
        case .unreachable: .plug
        case .forbidden: .palm
        case .maintenance: .wrench
        case .empty: .plate
        default: nil
        }
    }

    var overlays: Set<RingoOverlay> {
        switch self {
        case .notFound: [.question]
        case .offline: [.cloud]
        case .serverError, .rateLimited: [.sweat]
        case .signedOut, .stuffed: [.zs]
        case .maintenance: [.hat]
        case .celebrate: [.sparkles]
        default: []
        }
    }
}

// MARK: - Palette

enum RingoPalette {
    static let limbHex: UInt32 = 0x1E9F95
    static let tintHex: UInt32 = 0xA6F0E8
    static let fatHex: UInt32 = 0xFFD447
    static let proteinHex: UInt32 = 0xFF6B8E
    static let carbsHex: UInt32 = 0x8CD867
    static let trackLightHex: UInt32 = 0xE6E3DC
    static let trackDarkHex: UInt32 = 0x2F3833
    static let inkHex: UInt32 = 0x1C202C
    static let cheekHex: UInt32 = 0xFF8AAA
    static let glintHex: UInt32 = 0xFFFFFF
    /// The reference draws the "?" in the retired brand blue; CalCo Lagoon
    /// keeps the palette current (approved deviation from the reference).
    static let questionHex: UInt32 = 0x137A72
    static let questionDarkHex: UInt32 = 0x4FD1C5

    static var limb: Color {
        color(limbHex)
    }

    static var tint: Color {
        color(tintHex)
    }

    static var ink: Color {
        color(inkHex)
    }

    static var cheek: Color {
        color(cheekHex)
    }

    static var glint: Color {
        color(glintHex)
    }

    static func trackHex(for colorScheme: ColorScheme) -> UInt32 {
        colorScheme == .dark ? trackDarkHex : trackLightHex
    }

    static func track(for colorScheme: ColorScheme) -> Color {
        color(trackHex(for: colorScheme))
    }

    static func macroArcHex(_ index: Int) -> UInt32 {
        [fatHex, proteinHex, carbsHex][index]
    }

    static func macroArc(_ index: Int) -> Color {
        color(macroArcHex(index))
    }

    static var question: Color {
        FamilyPalette.dynamic(light: questionHex, dark: questionDarkHex)
    }

    static var brokenArc: Color {
        color(0x4FD1C5)
    }

    static var hat: Color {
        color(0xFFC531)
    }

    static var hatBand: Color {
        color(0xF0A500)
    }

    static var sweat: Color {
        color(0x7CC4FF)
    }

    static var cloud: Color {
        color(0xB8C2CF)
    }

    static var rain: Color {
        color(0x7CC4FF)
    }

    static var zzz: Color {
        FamilyPalette.dynamic(light: 0x5A6A9C, dark: 0x9DACDB)
    }

    static var sparkleGold: Color {
        color(0xFFC531)
    }

    static var sparklePink: Color {
        color(0xFF8AAA)
    }

    static var sparkleBlue: Color {
        color(0x7CC4FF)
    }

    static var fork: Color {
        color(0x9AA5B1)
    }

    static var spoonBowl: Color {
        color(0xC9D0D8)
    }

    static var dumbbellBar: Color {
        FamilyPalette.dynamic(light: 0x7C8794, dark: 0xA9B3C0)
    }

    static var dumbbellWeight: Color {
        FamilyPalette.dynamic(light: 0x4A5160, dark: 0x8A94A6)
    }

    static var tongue: Color {
        color(0xFF7A9C)
    }

    static var plug: Color {
        FamilyPalette.dynamic(light: 0x5B6375, dark: 0x8E98AD)
    }

    static var plugCable: Color {
        FamilyPalette.dynamic(light: 0x4A5160, dark: 0x7C879B)
    }

    static var plugMetal: Color {
        color(0xB8C0CC)
    }

    static var spark: Color {
        color(0xFFB020)
    }

    static var wrench: Color {
        color(0x8A94A6)
    }

    static var plateRim: Color {
        color(0x2CC5C9)
    }

    static var plateInner: Color {
        color(0xE3F4F4)
    }

    static var card: Color {
        color(0xFFFFFF)
    }

    static var cardDark: Color {
        color(0x1C221F)
    }

    static func color(_ hex: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1,
        )
    }
}

// MARK: - Helpers

private extension Double {
    var clampedUnit: Double {
        min(max(self, 0), 1)
    }
}

private extension CGPoint {
    var unitPoint: UnitPoint {
        UnitPoint(x: x / RingoMetrics.canvas, y: y / RingoMetrics.canvas)
    }
}

private extension Path {
    /// Appends the SVG endpoint arc (`A rx ry 0 largeArc sweep x y`) between
    /// two points, approximated with cubic curves.
    mutating func addRingoArc(
        from start: CGPoint,
        to end: CGPoint,
        radius: CGFloat,
        largeArc: Bool,
        sweep: Bool,
    ) {
        let dx = (start.x - end.x) / 2
        let dy = (start.y - end.y) / 2
        let distance = (dx * dx + dy * dy).squareRoot()
        let r = max(radius, distance / 2)
        let height = max(0, r * r - distance * distance).squareRoot()
        let sign: CGFloat = largeArc != sweep ? 1 : -1
        let coefficient = sign * height / max(distance, .ulpOfOne)
        let center = CGPoint(
            x: coefficient * dy + (start.x + end.x) / 2,
            y: -coefficient * dx + (start.y + end.y) / 2,
        )
        let startAngle = atan2(start.y - center.y, start.x - center.x)
        let endAngle = atan2(end.y - center.y, end.x - center.x)
        var delta = endAngle - startAngle
        if sweep {
            if delta <= 0 {
                delta += 2 * .pi
            }
        } else if delta >= 0 {
            delta -= 2 * .pi
        }
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(segments)
        var angle = startAngle
        for _ in 0 ..< segments {
            let nextAngle = angle + step
            let nextPoint = CGPoint(x: center.x + r * cos(nextAngle), y: center.y + r * sin(nextAngle))
            let handle = 4.0 / 3.0 * tan(step / 4)
            let control1 = CGPoint(
                x: center.x + r * cos(angle) - handle * r * sin(angle),
                y: center.y + r * sin(angle) + handle * r * cos(angle),
            )
            let control2 = CGPoint(
                x: center.x + r * cos(nextAngle) + handle * r * sin(nextAngle),
                y: center.y + r * sin(nextAngle) - handle * r * cos(nextAngle),
            )
            addCurve(to: nextPoint, control1: control1, control2: control2)
            angle = nextAngle
        }
    }
}

// MARK: - Previews

#Preview("Ringo poses") {
    LazyVGrid(columns: Array(repeating: GridItem(.fixed(140)), count: 4), spacing: 16) {
        ForEach(RingoPose.allCases, id: \.self) { pose in
            VStack(spacing: 4) {
                RingoView(pose: pose, size: 120)
                Text(pose.rawValue)
                    .font(.caption2)
            }
        }
    }
    .padding()
}

#Preview("Ringo sizes") {
    HStack(alignment: .bottom, spacing: 12) {
        ForEach([16, 20, 24, 28, 32, 40, 64, 96, 150], id: \.self) { size in
            RingoView(pose: .idle, size: CGFloat(size))
        }
    }
    .padding()
}

#Preview("Ringo macros") {
    HStack(spacing: 12) {
        ForEach(Array(macroPreviewRings.enumerated()), id: \.offset) { _, ring in
            RingoView(pose: .idle, size: 110, ring: ring)
        }
        RingoView(
            pose: .celebrate,
            size: 110,
            ring: .macros(fat: 1, protein: 1, carbs: 1),
        )
    }
    .padding()
}

#Preview("Ringo over") {
    HStack(spacing: 12) {
        RingoView(pose: .idle, size: 110, ring: .macros(fat: 0.33, protein: 0.9, carbs: 0.62))
        RingoView(
            pose: .idle,
            size: 110,
            ring: .macros(fat: 0.33, protein: 0.9, carbs: 0.62),
            body: .fat(0.35),
        )
        RingoView(
            pose: .idle,
            size: 110,
            ring: .macros(fat: 0.33, protein: 0.9, carbs: 0.62),
            body: .fat(0.7),
        )
        RingoView(
            pose: .stuffed,
            size: 110,
            ring: .macros(fat: 0.33, protein: 0.9, carbs: 0.62),
            body: .fat(1),
        )
    }
    .padding()
}

#Preview("Ringo dark") {
    HStack(spacing: 16) {
        RingoView(pose: .idle, size: 120)
        RingoView(pose: .celebrate, size: 120)
        RingoView(pose: .stuffed, size: 120, body: .fat(1))
    }
    .padding()
    .preferredColorScheme(.dark)
}

private let macroPreviewRings: [RingoRing] = [
    .macros(fat: 0.33, protein: 0.9, carbs: 0.62),
    .macros(fat: 0.1, protein: 0.2, carbs: 0.15),
    .macros(fat: 0.6, protein: 0.7, carbs: 0.8),
    .macros(fat: 1, protein: 1, carbs: 1),
]
