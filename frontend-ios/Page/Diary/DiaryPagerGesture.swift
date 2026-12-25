import SwiftUI
import UIKit

/// One event from the UIKit day-paging pan. Translation and velocity are
/// already converted to the stationary coordinate space of the container that
/// hosts the Diary list, so offsetting the live page cannot feed back into them.
enum DiaryPagerGestureEvent: Equatable {
    case began(translation: CGPoint, velocity: CGPoint)
    case changed(translation: CGPoint, velocity: CGPoint)
    case ended(translation: CGPoint, velocity: CGPoint)
    case cancelled
    case failed
}

/// Shared handle so the page can force-cancel the active pan (interruption or
/// second touch) without owning the recognizer.
final class DiaryPagerGestureHandle {
    weak var recognizer: UIPanGestureRecognizer?

    /// Disabling a recognizer cancels it; re-enabling lets the next touch begin.
    func cancel() {
        guard let recognizer, recognizer.isEnabled else { return }
        recognizer.isEnabled = false
        recognizer.isEnabled = true
    }
}

/// Non-interactive marker placed in the background of a live log row's visible
/// label. Markers register themselves weakly when they enter a window, so a
/// reused or removed row simply drops out of the collection instead of leaving
/// a stale stored frame behind.
final class DiaryLogRowMarkerView: UIView {
    static let markers = NSHashTable<DiaryLogRowMarkerView>.weakObjects()
    static let verticalTolerance: CGFloat = 4

    override func didMoveToWindow() {
        super.didMoveToWindow()
        Self.markers.add(self)
    }

    /// True when the touch's vertical position falls inside a live marker in
    /// the same window. Rows are full width and an open swipe action shifts
    /// them sideways, so horizontal position must never decide exclusion.
    static func isLogRowTouch(_ touch: UITouch) -> Bool {
        guard let window = touch.window else { return false }
        let locationY = touch.location(in: nil).y
        for marker in markers.allObjects {
            guard marker.window === window, !marker.isEffectivelyHidden else { continue }
            let rect = marker.convert(marker.bounds, to: nil)
            if locationY >= rect.minY - verticalTolerance,
               locationY <= rect.maxY + verticalTolerance
            {
                return true
            }
        }
        return false
    }

    /// Reused cells may keep a marker while hidden or faded out.
    private var isEffectivelyHidden: Bool {
        var view: UIView? = self
        while let current = view {
            if current.isHidden || current.alpha == 0 {
                return true
            }
            view = current.superview
        }
        return false
    }
}

struct DiaryLogRowMarker: UIViewRepresentable {
    func makeUIView(context _: Context) -> DiaryLogRowMarkerView {
        let view = DiaryLogRowMarkerView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_: DiaryLogRowMarkerView, context _: Context) {}
}

/// Pan recognizer that also notices a second finger: `maximumNumberOfTouches`
/// is one, so the extra touch is not tracked by the pan itself.
final class DiaryPanGestureRecognizer: UIPanGestureRecognizer {
    var onExtraTouch: (() -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if numberOfTouches >= 1 {
            onExtraTouch?()
            return
        }
        super.touchesBegan(touches, with: event)
    }
}

/// Day-paging pan bridged into SwiftUI. Attach it to the container that hosts
/// the List, never to the page that moves.
struct DiaryPagerGesture: UIGestureRecognizerRepresentable {
    let handle: DiaryPagerGestureHandle
    /// Whether the pager may start on a touch.
    let shouldReceiveTouch: (UITouch) -> Bool
    let onEvent: (DiaryPagerGestureEvent) -> Void
    let onSecondTouch: () -> Void

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> DiaryPanGestureRecognizer {
        let recognizer = DiaryPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        // A recognized horizontal day swipe wins over the button underneath,
        // so Add Food or Log latest must not also activate.
        recognizer.cancelsTouchesInView = true
        recognizer.delegate = context.coordinator
        recognizer.onExtraTouch = { [weak coordinator = context.coordinator] in
            coordinator?.parent?.onSecondTouch()
        }
        handle.recognizer = recognizer
        context.coordinator.parent = self
        return recognizer
    }

    func updateUIGestureRecognizer(_: DiaryPanGestureRecognizer, context: Context) {
        context.coordinator.parent = self
    }

    func handleUIGestureRecognizerAction(_ recognizer: DiaryPanGestureRecognizer, context: Context) {
        let translation = context.converter.localTranslation
            ?? recognizer.translation(in: recognizer.view)
        let velocity = context.converter.localVelocity
            ?? recognizer.velocity(in: recognizer.view)
        switch recognizer.state {
        case .began:
            onEvent(.began(translation: translation, velocity: velocity))
        case .changed:
            onEvent(.changed(translation: translation, velocity: velocity))
        case .ended:
            onEvent(.ended(translation: translation, velocity: velocity))
        case .cancelled:
            onEvent(.cancelled)
        case .failed:
            onEvent(.failed)
        case .possible:
            break
        @unknown default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: DiaryPagerGesture?

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch,
        ) -> Bool {
            guard let parent else { return false }
            // The extra-touch path normally cancels first; this is the backstop.
            if gestureRecognizer.state == .began || gestureRecognizer.state == .changed {
                parent.onSecondTouch()
                return false
            }
            return parent.shouldReceiveTouch(touch)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let translation = pan.translation(in: pan.view)
            let velocity = pan.velocity(in: pan.view)
            // Claim only horizontal-dominant drags; vertical scrolls and pulls
            // belong to the List. Same ratio as the pager model's axis lock.
            // Deliberately do not require the 12 pt lock distance here: UIKit
            // asks once, so refusing could kill paging for the whole touch. A
            // sub-12 pt horizontal wobble on a tap is treated like a scroll.
            let ratio = DiaryPagerModel.lockRatio
            let translationHorizontal = abs(translation.x) >= ratio * abs(translation.y)
            let velocityHorizontal = abs(velocity.x) >= ratio * abs(velocity.y)
            return translationHorizontal || velocityHorizontal
        }

        func gestureRecognizer(
            _: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer,
        ) -> Bool {
            // The List keeps scrolling vertically until the pager locks its axis.
            otherGestureRecognizer.view is UIScrollView
        }
    }
}
