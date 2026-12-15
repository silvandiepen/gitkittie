import SwiftUI

enum ReviewMarkupDragPhase {
    case start, move, end, cancel
}

/// Pointer events are kept separate from image coordinates and exported marks.
struct ReviewMarkupInput {
    var drag: (CGPoint, CGPoint, ReviewMarkupDragPhase) -> Void
    var navigate: (_ anchor: CGPoint, _ destination: CGPoint, _ magnification: CGFloat) -> Void
    var zoomByKey: (CGFloat) -> Void
    var handlesKeyboard = true
    /// Where a context menu was asked for (right-click, control-click, the start of a long press).
    var context: (CGPoint) -> Void = { _ in }
    /// A short two-finger (undo) or three-finger (redo) tap. iPhone and iPad only.
    var multiTap: (ReviewTouchTap) -> Void = { _ in }
}

#if os(macOS)
import AppKit

extension ReviewMarkupInput: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.input = self
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopMonitoring()
    }

    final class Surface: NSView {
        var input: ReviewMarkupInput?
        private var start: CGPoint?
        private var keyMonitor: Any?
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let input, input.handlesKeyboard, event.window == window,
                      event.modifierFlags.contains(.command),
                      event.modifierFlags.intersection([.option, .control]).isEmpty else { return event }
                switch event.charactersIgnoringModifiers {
                case "+", "=": input.zoomByKey(1.5)
                case "-", "_": input.zoomByKey(1 / 1.5)
                default: return event
                }
                return nil
            }
        }

        func stopMonitoring() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }

        override func rightMouseDown(with event: NSEvent) {
            input?.context(position(event))
            super.rightMouseDown(with: event)
        }

        override func mouseDown(with event: NSEvent) {
            let at = position(event)
            if event.modifierFlags.contains(.control) {
                // Control-click is the context menu too, and does not draw.
                input?.context(at)
                super.mouseDown(with: event)
                return
            }
            start = at
            input?.drag(at, at, .start)
        }

        override func mouseDragged(with event: NSEvent) {
            if let start { input?.drag(start, position(event), .move) }
        }

        override func mouseUp(with event: NSEvent) {
            if let start { input?.drag(start, position(event), .end) }
            start = nil
        }

        override func otherMouseDragged(with event: NSEvent) {
            guard event.buttonNumber == 2 else { super.otherMouseDragged(with: event); return }
            pan(event.deltaX, event.deltaY)
        }

        override func scrollWheel(with event: NSEvent) {
            let speed: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            pan(event.scrollingDeltaX * speed, event.scrollingDeltaY * speed)
        }

        override func magnify(with event: NSEvent) {
            let at = position(event)
            input?.navigate(at, at, max(0.1, 1 + event.magnification))
        }

        private func pan(_ x: CGFloat, _ y: CGFloat) {
            let origin = CGPoint(x: bounds.midX, y: bounds.midY)
            input?.navigate(origin, CGPoint(x: origin.x + x, y: origin.y + y), 1)
        }

        private func position(_ event: NSEvent) -> CGPoint {
            convert(event.locationInWindow, from: nil)
        }
    }
}

#else
import UIKit

extension ReviewMarkupInput: UIViewRepresentable {
    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) { view.input = self }

    final class Surface: UIView {
        var input: ReviewMarkupInput?
        private var primary: UITouch?
        private var start: CGPoint?
        private var fingers: [UITouch] = []
        private var previousPair: (center: CGPoint, distance: CGFloat)?
        private var navigating = false
        private var taps = ReviewTouchTapClassifier()
        private func id(_ touch: UITouch) -> Int { ObjectIdentifier(touch).hashValue }

        init() {
            super.init(frame: .zero)
            isMultipleTouchEnabled = true
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
            scroll.allowedTouchTypes = []
            scroll.allowedScrollTypesMask = .all
            scroll.cancelsTouchesInView = false
            addGestureRecognizer(scroll)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            fingers.append(contentsOf: touches.filter { $0.type == .direct })
            // Tap counting is for fingers only: a pencil in use means the hand is resting, not tapping.
            if primary?.type != .pencil, !touches.contains(where: { $0.type == .pencil }) {
                for touch in touches where touch.type == .direct {
                    taps.down(id(touch), at: touch.location(in: self), time: touch.timestamp)
                }
            }
            if fingers.count >= 2 && primary?.type != .pencil {
                if let start { input?.drag(start, start, .cancel) }
                primary = nil
                start = nil
                navigating = true
                previousPair = pair()
            } else if !navigating, primary == nil, let touch = touches.first(where: { $0.type == .pencil }) ?? touches.first {
                let at = touch.location(in: self)
                primary = touch
                start = at
                input?.context(at)
                input?.drag(at, at, .start)
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            for touch in touches where touch.type == .direct { taps.move(id(touch), to: touch.location(in: self)) }
            if navigating {
                if let previous = previousPair, let current = pair() {
                    // Fingers that have hardly moved are still a tap: they do not pan or zoom yet.
                    if !taps.isTapCandidate {
                        input?.navigate(previous.center, current.center, current.distance / previous.distance)
                    }
                    previousPair = current
                }
            } else if let primary, touches.contains(primary), let start {
                input?.drag(start, primary.location(in: self), .move)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            finish(touches, phase: .end)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            finish(touches, phase: .cancel)
        }

        private func finish(_ touches: Set<UITouch>, phase: ReviewMarkupDragPhase) {
            if let primary, touches.contains(primary), let start {
                input?.drag(start, primary.location(in: self), phase)
                self.primary = nil
                self.start = nil
            }
            for touch in touches where touch.type == .direct {
                if phase == .cancel { taps.cancel() } else if let tap = taps.up(id(touch), time: touch.timestamp) {
                    input?.multiTap(tap)
                }
            }
            fingers.removeAll(where: touches.contains)
            if navigating { previousPair = pair() }
            if fingers.isEmpty { navigating = false }
        }

        private func pair() -> (center: CGPoint, distance: CGFloat)? {
            guard fingers.count >= 2 else { return nil }
            let a = fingers[0].location(in: self), b = fingers[1].location(in: self)
            return (CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), max(1, hypot(a.x - b.x, a.y - b.y)))
        }

        @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
            let delta = gesture.translation(in: self)
            let origin = CGPoint(x: bounds.midX, y: bounds.midY)
            input?.navigate(origin, CGPoint(x: origin.x + delta.x, y: origin.y + delta.y), 1)
            gesture.setTranslation(.zero, in: self)
        }
    }
}
#endif
