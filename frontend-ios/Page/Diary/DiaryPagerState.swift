import CalCoCore
import SwiftUI

extension DiaryDay {
    /// The shown day, or a neighbour sliding in beside it.
    struct DayPage: Equatable {
        enum Mode { case live, preview }

        let mode: Mode
        let day: DayView

        static func live(_ day: DayView) -> Self {
            Self(mode: .live, day: day)
        }

        static func preview(_ day: DayView) -> Self {
            Self(mode: .preview, day: day)
        }

        var isToday: Bool {
            day.isToday
        }

        var isPlaceholder: Bool {
            day.status == .loading
        }

        var summary: SummaryView {
            day.summary ?? .placeholder
        }

        var failure: Problem? {
            if case let .failed(problem) = day.status {
                problem
            } else {
                nil
            }
        }
    }

    enum PreviewDirection {
        case previous
        case next
    }

    /// Tuned to the day-swipe gesture, so not on the shared `Motion` scale.
    private enum PagerMotion {
        static let commit: TimeInterval = 0.24
        static let settleResponse: TimeInterval = 0.28
    }

    /// Transient day-paging state.
    struct PagerState {
        enum Phase {
            case idle
            case tracking(origin: String)
            case committing(origin: String, direction: DiaryPagerModel.Direction)
        }

        var model = DiaryPagerModel()
        var offset: CGFloat = 0
        var previewPrevious: DayPage?
        var previewNext: DayPage?
        var scrollProxy: ScrollViewProxy?
        var width: CGFloat = 0
        var isVerticalScrollDisabled = false
        var generation = 0
        /// Reduce Motion: fade progress and which preview is fading in.
        var progress: CGFloat = 0
        var incomingDirection: PreviewDirection?
        var commitHapticTrigger = 0
        var todayClampTrigger = 0
        var phase: Phase = .idle

        var isActive: Bool {
            switch phase {
            case .idle: false
            case .tracking, .committing: true
            }
        }

        var isCommitting: Bool {
            if case .committing = phase {
                return true
            }
            return false
        }

        var originDate: String? {
            switch phase {
            case .idle: nil
            case let .tracking(origin): origin
            case let .committing(origin, _): origin
            }
        }
    }
}

extension DiaryDay {
    // MARK: - Day paging

    func canStartPaging() -> Bool {
        scenePhase == .active && !pager.isCommitting
    }

    var layoutSign: CGFloat {
        layoutDirection == .rightToLeft ? -1 : 1
    }

    /// Logical pager offset rendered on screen (mirrored in RTL).
    var pagerDisplayOffset: CGFloat {
        DiaryPagerModel.displayOffset(pager.offset, isRightToLeft: layoutDirection == .rightToLeft)
    }

    var previousPageOffset: CGFloat {
        pagerDisplayOffset - layoutSign * pager.width
    }

    var nextPageOffset: CGFloat {
        pagerDisplayOffset + layoutSign * pager.width
    }

    func incomingDirection(for translationX: CGFloat) -> PreviewDirection? {
        if translationX > 0 {
            return pager.previewPrevious == nil ? nil : .previous
        }
        if translationX < 0 {
            return pager.previewNext == nil ? nil : .next
        }
        return nil
    }

    /// Reduce Motion keeps the outgoing page in place and dims it only
    /// while an incoming preview is actually fading in.
    var reduceMotionDim: CGFloat {
        pager.incomingDirection == nil ? 1 : 1 - 0.4 * pager.progress
    }

    func shouldReceivePagerTouch(_ touch: UITouch) -> Bool {
        guard canStartPaging(), !isCovered else { return false }
        if UIAccessibility.isVoiceOverRunning {
            return false
        }
        // Rows are full width and an open swipe action shifts the row
        // sideways, so only the touch's vertical position decides.
        return !DiaryLogRowMarkerView.isLogRowTouch(touch)
    }

    func pagerInput(
        translation: CGPoint,
        velocity: CGPoint,
        width: CGFloat,
    ) -> DiaryPagerModel.Input {
        // Layout direction is applied here, once, on the way into the
        // model; every rendered offset goes through displayOffset.
        DiaryPagerModel.Input(
            deltaX: translation.x * layoutSign,
            deltaY: translation.y,
            velocityX: velocity.x * layoutSign,
            // UIKit has no predicted end translation.
            predictedDx: (translation.x + 0.1 * velocity.x) * layoutSign,
            width: width,
            isToday: next == nil,
        )
    }

    func handlePagerEvent(
        _ event: DiaryPagerGestureEvent,
        width: CGFloat,
        proxy: ScrollViewProxy,
    ) {
        switch event {
        case let .began(translation, velocity):
            guard beginPager(width: width, proxy: proxy) else { return }
            trackPager(translation: translation, velocity: velocity, width: width)
        case let .changed(translation, velocity):
            trackPager(translation: translation, velocity: velocity, width: width)
        case let .ended(translation, velocity):
            endPager(translation: translation, velocity: velocity, width: width)
        case .cancelled, .failed:
            resetPager(cancelRecognizer: false)
        }
    }

    func beginPager(width: CGFloat, proxy: ScrollViewProxy) -> Bool {
        guard !pager.isActive, canStartPaging(), width > 0 else { return false }
        pager.generation += 1
        pager.model.begin()
        pager.scrollProxy = proxy
        pager.width = width
        pager.offset = 0
        pager.progress = 0
        pager.incomingDirection = nil
        pager.previewPrevious = nil
        pager.previewNext = nil
        pager.phase = .tracking(origin: current.date)
        return true
    }

    func trackPager(translation: CGPoint, velocity: CGPoint, width: CGFloat) {
        guard pager.isActive, !pager.isCommitting, let origin = pager.originDate else { return }
        let tracking = pager.model.track(pagerInput(
            translation: translation,
            velocity: velocity,
            width: width,
        ))
        if tracking.todayLimitClamped {
            pager.todayClampTrigger += 1
        }
        switch tracking.axisLock {
        case .undecided, .vertical:
            // A vertically locked gesture never moves the page.
            pager.offset = 0
            pager.progress = 0
            pager.incomingDirection = nil
        case .horizontal:
            if pager.previewPrevious == nil {
                guard current.date == origin else {
                    resetPager(cancelRecognizer: true)
                    return
                }
                // Snapshots are taken once at the horizontal lock.
                pager.previewPrevious = previous.map(DayPage.preview)
                pager.previewNext = next.map(DayPage.preview)
                // Freeze vertical scrolling only once the axis is horizontal.
                pager.isVerticalScrollDisabled = true
            }
            if reduceMotion {
                // No horizontal translation: the incoming page fades in.
                pager.offset = 0
                pager.progress = tracking.pagingProgress
                pager.incomingDirection = incomingDirection(for: translation.x * layoutSign)
            } else {
                pager.offset = tracking.offset
            }
        }
    }

    func endPager(translation: CGPoint, velocity: CGPoint, width: CGFloat) {
        guard pager.isActive, !pager.isCommitting, let origin = pager.originDate else {
            resetPager(cancelRecognizer: false)
            return
        }
        let direction = pager.model.release(pagerInput(
            translation: translation,
            velocity: velocity,
            width: width,
        ))
        let hasPreview = direction == .previous ? pager.previewPrevious != nil : pager.previewNext != nil
        if let direction, hasPreview, current.date == origin {
            commitPager(direction: direction, origin: origin)
        } else {
            settlePager()
        }
    }

    func commitPager(
        direction: DiaryPagerModel.Direction,
        origin: String,
    ) {
        pager.phase = .committing(origin: origin, direction: direction)
        pager.isVerticalScrollDisabled = true
        pager.commitHapticTrigger += 1
        let destination = direction == .previous ? pager.width : -pager.width
        let generation = pager.generation
        if reduceMotion {
            // Fade the incoming page to fully opaque, then swap.
            withAnimation(.easeOut(duration: Motion.standard)) {
                pager.progress = 1
            } completion: {
                guard pager.generation == generation else { return }
                finishCommitPager()
            }
        } else {
            withAnimation(.easeOut(duration: PagerMotion.commit)) {
                pager.offset = destination
            } completion: {
                guard pager.generation == generation else { return }
                finishCommitPager()
            }
        }
    }

    /// The one non-animated swap: send the date change, reset the offset,
    /// drop the previews and put the incoming page at the top.
    func finishCommitPager() {
        guard case let .committing(origin, direction) = pager.phase else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let stillOnOrigin = origin == current.date
            pager.phase = .idle
            pager.offset = 0
            pager.progress = 0
            pager.incomingDirection = nil
            pager.previewPrevious = nil
            pager.previewNext = nil
            pager.isVerticalScrollDisabled = false
            if stillOnOrigin {
                send(direction == .previous ? .previousDay : .nextDay)
                pager.scrollProxy?.scrollTo("diary.pageTop", anchor: .top)
            }
            pager.scrollProxy = nil
        }
    }

    func settlePager() {
        pager.phase = .idle
        pager.isVerticalScrollDisabled = false
        pager.offset = 0
        let generation = pager.generation
        let clearPreviews = {
            guard pager.generation == generation, !pager.isActive else { return }
            pager.previewPrevious = nil
            pager.previewNext = nil
            pager.incomingDirection = nil
            pager.scrollProxy = nil
        }
        if reduceMotion {
            withAnimation(.easeOut(duration: Motion.standard)) {
                pager.progress = 0
            } completion: {
                clearPreviews()
            }
        } else {
            withAnimation(.spring(response: PagerMotion.settleResponse, dampingFraction: 0.9)) {
                pager.offset = 0
            } completion: {
                // Keep the preview under the spring-back; a new drag bumps the
                // generation and must not be clobbered by this completion.
                clearPreviews()
            }
        }
    }

    /// Every interruption ends here: no commit, no stuck offset, no stuck
    /// scroll freeze. `cancelRecognizer` also cancels the UIKit pan.
    func resetPager(cancelRecognizer: Bool) {
        pager.generation += 1
        pager.phase = .idle
        pager.offset = 0
        pager.progress = 0
        pager.incomingDirection = nil
        pager.previewPrevious = nil
        pager.previewNext = nil
        pager.isVerticalScrollDisabled = false
        pager.scrollProxy = nil
        pager.model.cancel()
        if cancelRecognizer {
            let handle = pagerHandle
            Task { @MainActor in
                handle.cancel()
            }
        }
    }
}
