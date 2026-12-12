import CoreGraphics

/// Pure day-paging math for the Diary page. No SwiftUI, no TCA.
struct DiaryPagerModel: Equatable, Sendable {
    enum AxisLock: Equatable, Sendable {
        case undecided
        case horizontal
        case vertical
    }

    enum Direction: Equatable, Sendable {
        /// Toward earlier days: positive deltaX in LTR.
        case previous
        /// Toward later days: negative deltaX in LTR.
        case next
    }

    /// Plain value inputs (BRIEF C2: UIKit pans have no predictedEndTranslation).
    struct Input: Equatable, Sendable {
        var deltaX: CGFloat
        var deltaY: CGFloat
        var velocityX: CGFloat
        var predictedDx: CGFloat
        var width: CGFloat
        var isToday: Bool
    }

    struct Tracking: Equatable, Sendable {
        /// Horizontal offset to apply to the outgoing page (0 before a lock).
        var offset: CGFloat
        var axisLock: AxisLock
        /// One-shot: true on the first frame that reaches the Today rubber-band cap.
        var todayLimitClamped: Bool
        /// Reduce Motion progress: min(1, abs(deltaX) / commitDistance).
        var pagingProgress: CGFloat
    }

    static let lockDistance: CGFloat = 12
    static let lockRatio: CGFloat = 1.5
    static let commitFraction: CGFloat = 0.35
    static let commitCap: CGFloat = 220
    static let velocityThreshold: CGFloat = 800
    static let velocityMinFraction: CGFloat = 0.08
    static let todayRubberFraction: CGFloat = 0.3
    static let todayRubberCapFraction: CGFloat = 0.15

    private(set) var axisLock: AxisLock
    private(set) var committedDirection: Direction?
    private(set) var isCancelled: Bool
    private var todayLimitClamped: Bool

    init() {
        axisLock = .undecided
        committedDirection = nil
        isCancelled = false
        todayLimitClamped = false
    }

    /// Gesture start. Resets lock, cap, clamp flag and cancel flag. The view owns
    /// one model per drag and calls this at the start of every new drag.
    mutating func begin() {
        axisLock = .undecided
        committedDirection = nil
        isCancelled = false
        todayLimitClamped = false
    }

    /// Feed the latest values. Updates the lock and the Today-clamp one-shot.
    mutating func track(_ input: Input) -> Tracking {
        if isCancelled {
            return Tracking(offset: 0, axisLock: axisLock, todayLimitClamped: false, pagingProgress: 0)
        }
        if axisLock == .undecided {
            axisLock = Self.lock(deltaX: input.deltaX, deltaY: input.deltaY)
        }
        let horizontal = axisLock == .horizontal
        let offset = horizontal ? Self.offset(deltaX: input.deltaX, width: input.width, isToday: input.isToday) : 0
        let progress = horizontal ? Self.pagingProgress(deltaX: input.deltaX, width: input.width) : 0

        var clamped = false
        if horizontal, input.isToday, input.deltaX < 0, input.width > 0,
           -input.deltaX >= input.width / 2, !todayLimitClamped
        {
            todayLimitClamped = true
            clamped = true
        }

        return Tracking(
            offset: offset,
            axisLock: axisLock,
            todayLimitClamped: clamped,
            pagingProgress: progress,
        )
    }

    /// Finger up. Returns the committed direction at most once per gesture.
    mutating func release(_ input: Input) -> Direction? {
        guard !isCancelled, committedDirection == nil, axisLock == .horizontal else { return nil }
        guard let direction = Self.commitDirection(input) else { return nil }
        if input.isToday, direction == .next {
            return nil
        }
        committedDirection = direction
        return direction
    }

    /// System cancel / second touch / backgrounding / sheet. No commit, no haptic.
    mutating func cancel() {
        isCancelled = true
        axisLock = .undecided
        committedDirection = nil
        todayLimitClamped = false
    }

    /// The logical offset (positive = previous in LTR) mapped to the screen.
    /// Right-to-left mirrors every page offset, so this is the single place
    /// layout direction is applied to the rendered position.
    static func displayOffset(_ offset: CGFloat, isRightToLeft: Bool) -> CGFloat {
        isRightToLeft ? -offset : offset
    }

    static func commitDistance(width: CGFloat) -> CGFloat {
        min(commitFraction * width, commitCap)
    }

    static func velocityMinDistance(width: CGFloat) -> CGFloat {
        velocityMinFraction * width
    }

    static func offset(deltaX: CGFloat, width: CGFloat, isToday: Bool) -> CGFloat {
        guard width > 0 else { return 0 }
        if isToday, deltaX < 0 {
            let excess = -deltaX
            return -min(todayRubberFraction * excess, todayRubberCapFraction * width)
        }
        return min(max(deltaX, -width), width)
    }

    static func pagingProgress(deltaX: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(1, abs(deltaX) / commitDistance(width: width))
    }

    static func lock(deltaX: CGFloat, deltaY: CGFloat) -> AxisLock {
        guard max(abs(deltaX), abs(deltaY)) >= lockDistance else { return .undecided }
        return abs(deltaX) >= lockRatio * abs(deltaY) ? .horizontal : .vertical
    }

    static func commitDirection(_ input: Input) -> Direction? {
        guard input.width > 0, input.deltaX != 0 else { return nil }
        let sign: CGFloat = input.deltaX > 0 ? 1 : -1
        let threshold = commitDistance(width: input.width)
        let byDistance = abs(input.deltaX) >= threshold
        let byPrediction = abs(input.predictedDx) >= threshold && input.predictedDx * sign > 0
        let byVelocity = abs(input.velocityX) >= velocityThreshold
            && abs(input.deltaX) >= velocityMinDistance(width: input.width)
            && input.velocityX * sign > 0
        guard byDistance || byPrediction || byVelocity else { return nil }
        return sign > 0 ? .previous : .next
    }
}
