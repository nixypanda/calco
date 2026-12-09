import CoreGraphics

/// Pure day-paging math for the Diary page. No SwiftUI, no TCA.
struct DiaryPagerModel: Equatable, Sendable {
    enum AxisLock: Equatable, Sendable {
        case undecided
        case horizontal
        case vertical
    }

    enum Direction: Equatable, Sendable {
        /// Toward earlier days: positive dx in LTR.
        case previous
        /// Toward later days: negative dx in LTR.
        case next
    }

    /// Plain value inputs (BRIEF C2: UIKit pans have no predictedEndTranslation).
    struct Input: Equatable, Sendable {
        // swiftlint:disable:next identifier_name
        var dx: CGFloat
        // swiftlint:disable:next identifier_name
        var dy: CGFloat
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
        /// Reduce Motion progress: min(1, abs(dx) / commitDistance).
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
            axisLock = Self.lock(dx: input.dx, dy: input.dy)
        }
        let horizontal = axisLock == .horizontal
        let offset = horizontal ? Self.offset(dx: input.dx, width: input.width, isToday: input.isToday) : 0
        let progress = horizontal ? Self.pagingProgress(dx: input.dx, width: input.width) : 0

        var clamped = false
        if horizontal, input.isToday, input.dx < 0, input.width > 0,
           -input.dx >= input.width / 2, !todayLimitClamped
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

    static func commitDistance(width: CGFloat) -> CGFloat {
        min(commitFraction * width, commitCap)
    }

    static func velocityMinDistance(width: CGFloat) -> CGFloat {
        velocityMinFraction * width
    }

    // swiftlint:disable:next identifier_name
    static func offset(dx: CGFloat, width: CGFloat, isToday: Bool) -> CGFloat {
        guard width > 0 else { return 0 }
        if isToday, dx < 0 {
            let excess = -dx
            return -min(todayRubberFraction * excess, todayRubberCapFraction * width)
        }
        return min(max(dx, -width), width)
    }

    // swiftlint:disable:next identifier_name
    static func pagingProgress(dx: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(1, abs(dx) / commitDistance(width: width))
    }

    // swiftlint:disable:next identifier_name
    static func lock(dx: CGFloat, dy: CGFloat) -> AxisLock {
        guard max(abs(dx), abs(dy)) >= lockDistance else { return .undecided }
        return abs(dx) >= lockRatio * abs(dy) ? .horizontal : .vertical
    }

    static func commitDirection(_ input: Input) -> Direction? {
        guard input.width > 0, input.dx != 0 else { return nil }
        let sign: CGFloat = input.dx > 0 ? 1 : -1
        let threshold = commitDistance(width: input.width)
        let byDistance = abs(input.dx) >= threshold
        let byPrediction = abs(input.predictedDx) >= threshold && input.predictedDx * sign > 0
        let byVelocity = abs(input.velocityX) >= velocityThreshold
            && abs(input.dx) >= velocityMinDistance(width: input.width)
            && input.velocityX * sign > 0
        guard byDistance || byPrediction || byVelocity else { return nil }
        return sign > 0 ? .previous : .next
    }
}
