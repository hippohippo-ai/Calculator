import SwiftUI
import UIKit

/// Transparent, full-screen blind-operation surface for the black camera screen.
///
/// Single finger:
/// - quick tap → photo
/// - hold 0.40 s → start recording; release → stop recording and save
/// - swipe left or right (horizontal dominant, ≥ 70 pt) → exit camera
/// Two fingers:
/// - double tap → exit camera
///
/// Touches are handled directly so a long-press release can never also fire a tap.
struct CameraTouchSurfaceView: UIViewRepresentable {
    var isEnabled: Bool = true
    var onTap: () -> Void = {}
    var onLongPressStart: () -> Void = {}
    var onLongPressEnd: () -> Void = {}
    var onSwipeExit: () -> Void = {}
    var onTwoFingerDoubleTapExit: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> CameraTouchSurfaceUIView {
        let view = CameraTouchSurfaceUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isMultipleTouchEnabled = true
        view.coordinator = context.coordinator

        let doubleTwoFinger = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTwoFingerDoubleTap(_:))
        )
        doubleTwoFinger.numberOfTouchesRequired = 2
        doubleTwoFinger.numberOfTapsRequired = 2
        doubleTwoFinger.cancelsTouchesInView = false
        doubleTwoFinger.delaysTouchesBegan = false
        doubleTwoFinger.delaysTouchesEnded = false
        view.addGestureRecognizer(doubleTwoFinger)

        // Gesture recognizers back up the raw-touch swipe detection so a horizontal
        // swipe exits reliably in either direction on every iOS version.
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.handleSwipeExit(_:))
            )
            swipe.direction = direction
            swipe.numberOfTouchesRequired = 1
            swipe.cancelsTouchesInView = false
            swipe.delaysTouchesBegan = false
            swipe.delaysTouchesEnded = false
            view.addGestureRecognizer(swipe)
        }

        applyCallbacks(to: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: CameraTouchSurfaceUIView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        applyCallbacks(to: context.coordinator)
        uiView.coordinator = context.coordinator
        uiView.isUserInteractionEnabled = isEnabled
        if !isEnabled {
            uiView.cancelActiveTouch()
        }
    }

    private func applyCallbacks(to coordinator: Coordinator) {
        coordinator.isEnabled = isEnabled
        coordinator.onTap = onTap
        coordinator.onLongPressStart = onLongPressStart
        coordinator.onLongPressEnd = onLongPressEnd
        coordinator.onSwipeExit = onSwipeExit
        coordinator.onTwoFingerDoubleTapExit = onTwoFingerDoubleTapExit
    }

    final class Coordinator: NSObject {
        var isEnabled = true
        var onTap: () -> Void = {}
        var onLongPressStart: () -> Void = {}
        var onLongPressEnd: () -> Void = {}
        var onSwipeExit: () -> Void = {}
        var onTwoFingerDoubleTapExit: () -> Void = {}

        @objc func handleSwipeExit(_ recognizer: UISwipeGestureRecognizer) {
            guard recognizer.state == .ended, isEnabled else { return }
            onSwipeExit()
        }

        @objc func handleTwoFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, isEnabled else { return }
            onTwoFingerDoubleTapExit()
        }
    }
}

/// UIKit touch handler. Not intended to be used directly outside `CameraTouchSurfaceView`.
final class CameraTouchSurfaceUIView: UIView {
    weak var coordinator: CameraTouchSurfaceView.Coordinator?

    private var activeTouch: UITouch?
    private var startPoint: CGPoint = .zero
    private var startTime: TimeInterval = 0
    private var longPressTimer: DispatchWorkItem?
    private var didTriggerLongPress = false
    private var gestureHandled = false
    private var cancelledByMultitouch = false

    private let longPressDelay: TimeInterval = 0.40
    private let longPressSlop: CGFloat = 14
    private let tapMaxDuration: TimeInterval = 0.35
    private let tapMaxDistance: CGFloat = 14
    private let swipeDistance: CGFloat = 70

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard coordinator?.isEnabled ?? false else { return }

        let totalTouches = event?.allTouches?.count ?? touches.count
        if activeTouch != nil || totalTouches > 1 {
            // A second finger arrived: this is not a single-finger tap or long press.
            cancelledByMultitouch = true
            if !didTriggerLongPress {
                cancelLongPressTimer()
            }
            return
        }

        guard let touch = touches.first else { return }
        activeTouch = touch
        startPoint = touch.location(in: self)
        startTime = touch.timestamp
        didTriggerLongPress = false
        gestureHandled = false
        cancelledByMultitouch = false
        scheduleLongPressTimer()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard let touch = activeTouch, touches.contains(touch) else { return }

        let location = touch.location(in: self)
        let dx = location.x - startPoint.x
        let dy = location.y - startPoint.y

        guard !didTriggerLongPress, !gestureHandled else { return }

        if abs(dx) > abs(dy) * 1.5, abs(dx) >= swipeDistance {
            gestureHandled = true
            cancelLongPressTimer()
            if coordinator?.isEnabled ?? false {
                coordinator?.onSwipeExit()
            }
            return
        }

        if hypot(dx, dy) > longPressSlop {
            gestureHandled = true
            cancelLongPressTimer()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard let touch = activeTouch, touches.contains(touch) else { return }

        let enabled = coordinator?.isEnabled ?? false
        let wasLongPress = didTriggerLongPress
        let wasHandled = gestureHandled
        let wasMultitouch = cancelledByMultitouch
        let location = touch.location(in: self)
        let dx = location.x - startPoint.x
        let dy = location.y - startPoint.y
        let duration = touch.timestamp - startTime
        let movement = hypot(dx, dy)

        cancelLongPressTimer()
        resetTouchState()

        guard enabled else { return }

        if wasLongPress {
            coordinator?.onLongPressEnd()
            return
        }
        if wasHandled || wasMultitouch {
            return
        }
        if abs(dx) >= swipeDistance, abs(dx) > abs(dy) * 1.5 {
            coordinator?.onSwipeExit()
            return
        }
        if duration < tapMaxDuration, movement <= tapMaxDistance {
            coordinator?.onTap()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        guard let touch = activeTouch, touches.contains(touch) else { return }
        let enabled = coordinator?.isEnabled ?? false
        let wasLongPress = didTriggerLongPress
        cancelLongPressTimer()
        resetTouchState()
        if wasLongPress, enabled {
            coordinator?.onLongPressEnd()
        }
    }

    /// Cancels any in-flight touch without firing callbacks (used when input is disabled).
    func cancelActiveTouch() {
        cancelLongPressTimer()
        resetTouchState()
    }

    // MARK: - Long press timer

    private func scheduleLongPressTimer() {
        cancelLongPressTimer()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.activeTouch != nil,
                  !self.cancelledByMultitouch,
                  !self.gestureHandled,
                  !self.didTriggerLongPress,
                  self.coordinator?.isEnabled ?? false else {
                return
            }
            self.didTriggerLongPress = true
            self.coordinator?.onLongPressStart()
        }
        longPressTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + longPressDelay, execute: item)
    }

    private func cancelLongPressTimer() {
        longPressTimer?.cancel()
        longPressTimer = nil
    }

    private func resetTouchState() {
        activeTouch = nil
        didTriggerLongPress = false
        gestureHandled = false
        cancelledByMultitouch = false
        longPressTimer = nil
    }
}
