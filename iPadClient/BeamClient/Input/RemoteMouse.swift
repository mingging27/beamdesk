import UIKit
import BeamCore

/// A mouse or trackpad that is connected to the iPad works as if it were connected to the Mac: the pointer follows, and
/// each button goes down and comes up on the Mac when it does so here.
extension RemoteInputSurfaceView {
    func addMouseGestures() {
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(mouseMoved(_:))))

        let trackpadScroll = UIPanGestureRecognizer(target: self, action: #selector(trackpadScrolled(_:)))
        trackpadScroll.allowedScrollTypesMask = .continuous
        trackpadScroll.maximumNumberOfTouches = 0
        addGestureRecognizer(trackpadScroll)

        let wheelScroll = UIPanGestureRecognizer(target: self, action: #selector(wheelScrolled(_:)))
        wheelScroll.allowedScrollTypesMask = .discrete
        wheelScroll.maximumNumberOfTouches = 0
        addGestureRecognizer(wheelScroll)
    }

    /// iPadOS makes a touch of its own for a mouse. It lasts from when the first button goes down until all are up again.
    /// Returns false when `touches` are fingers.
    @discardableResult
    func mouseChanged(_ touches: Set<UITouch>, buttons: UIEvent.ButtonMask) -> Bool {
        guard let mouse = touches.first(where: { $0.type == .indirectPointer }) else { return false }
        let change = mouseButtons.update(mask: buttons.rawValue)
        let location = mouse.location(in: self)
        guard let session, let point = macPoint(for: location) else { return true }

        for button in change.released {
            session.sendInput(.mouseUp(button: button, x: point.x, y: point.y))
        }
        for button in change.pressed {
            takeKeyboard()
            let clickCount = clickResolver.registerClick(button: button, x: Double(location.x), y: Double(location.y), at: mouse.timestamp)
            session.sendInput(.mouseDown(button: button, x: point.x, y: point.y, clickCount: clickCount), occurredAt: mouse.timestamp)
        }
        if change.pressed.isEmpty, change.released.isEmpty {
            session.sendInput(.mouseMove(x: point.x, y: point.y, seq: session.nextMouseSequence()))
        }
        return true
    }

    @objc private func mouseMoved(_ gr: UIHoverGestureRecognizer) {
        guard gr.state == .began || gr.state == .changed,
              let session, let point = macPoint(for: gr.location(in: self)) else { return }
        session.sendInput(.mouseMove(x: point.x, y: point.y, seq: session.nextMouseSequence()))
    }

    @objc private func trackpadScrolled(_ gr: UIPanGestureRecognizer) {
        wheelScrolled(gr)
        if gr.state == .ended { letScrollRunOut(velocity: gr.velocity(in: self), gain: Self.freeScrollGain) }
    }

    /// The pointer is already where the scroll should happen.
    @objc private func wheelScrolled(_ gr: UIPanGestureRecognizer) {
        guard gr.state == .changed else { return }
        let translation = gr.translation(in: self)
        gr.setTranslation(.zero, in: self)
        scrollMac(dx: translation.x, dy: translation.y, gain: Self.freeScrollGain, at: nil)
    }
}
