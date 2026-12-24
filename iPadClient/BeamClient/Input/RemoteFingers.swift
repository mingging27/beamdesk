import UIKit
import BeamCore

/// Fingers on the glass. They touch the Mac's screen directly, or in trackpad mode they move its pointer.
struct FingerState {
    /// Gestures are recognised a little later and further on than where they began.
    var dragStart = DragStartAnchor()
    var oneFingerDownAt: TimeInterval?
    var twoFingersDownAt: TimeInterval?
    /// This touch only stops a page that was still moving, as everywhere on the iPad.
    var stoppedMomentum = false

    var isDragging = false
    var lastTrackpadTapAt: TimeInterval = -.infinity
    var lastPanLocation = CGPoint.zero

    var scroll: Scroll?
    var pinch: Pinch?

    /// Two fingers that scroll the Mac. The whole gesture scrolls what it began on, even when the fingers leave that pane.
    struct Scroll {
        /// Where on the Mac, or nil for where its pointer is.
        let anchor: MacPoint?
        /// How far the Mac scrolls for one point of movement.
        let gain: CGFloat
        var lastLocation: CGPoint
        var hasMovedMac = false
    }

    struct Pinch {
        let zoom: CGFloat
        let panNDC: CGPoint
        /// The point between the fingers.
        let centerNDC: CGPoint
    }
}

extension RemoteInputSurfaceView {
    func addFingerGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(tappedWithTwoFingers(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(pressedLong(_:)))
        longPress.minimumPressDuration = 0.45

        let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(movedOneFinger(_:)))
        oneFingerPan.maximumNumberOfTouches = 1
        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(movedTwoFingers(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self

        let swipes = [UISwipeGestureRecognizer.Direction.left, .right, .up].map { direction in
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swipedWithThreeFingers(_:)))
            swipe.numberOfTouchesRequired = 3
            swipe.direction = direction
            return swipe
        }

        // With a mouse these would hold back or take over what `RemoteMouse.swift` does.
        let fingers = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        for recognizer in [tap, twoFingerTap, longPress, oneFingerPan, twoFingerPan] + swipes {
            recognizer.allowedTouchTypes = fingers
            addGestureRecognizer(recognizer)
        }

        pinch.addTarget(self, action: #selector(pinched(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    func fingersBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let first = touches.min(by: { $0.timestamp < $1.timestamp }) else { return }
        fingers.stoppedMomentum = first.timestamp < momentumEndsAt
        if fingers.stoppedMomentum {
            momentumEndsAt = 0
            session?.sendInput(.scrollEnd(vx: 0, vy: 0))
        }

        let onGlass = event?.allTouches?.filter { [.began, .moved, .stationary].contains($0.phase) }.count ?? touches.count
        if onGlass >= 2 {
            fingers.twoFingersDownAt = first.timestamp
            fingers.dragStart.clear()
        } else {
            let location = first.location(in: self)
            fingers.oneFingerDownAt = first.timestamp
            fingers.dragStart.recordTouchDown(x: Double(location.x), y: Double(location.y), timestamp: first.timestamp)
        }
    }

    // MARK: - Clicks

    /// Clicks without waiting for a second tap. Two in a row are a click and then a double-click, as on the Mac.
    @objc private func tapped(_ gr: UITapGestureRecognizer) {
        takeKeyboard()
        let touchDownAt = fingers.oneFingerDownAt
        fingers.oneFingerDownAt = nil
        fingers.dragStart.clear()
        guard !fingers.stoppedMomentum else { return }
        if inputMode == .trackpad { fingers.lastTrackpadTapAt = ProcessInfo.processInfo.systemUptime }
        let clickCount = click(0, at: gr.location(in: self), touchDownAt: touchDownAt)
        triggerHaptic(clickCount >= 2 ? .medium : .light)
    }

    @objc private func tappedWithTwoFingers(_ gr: UITapGestureRecognizer) {
        let touchDownAt = fingers.twoFingersDownAt ?? fingers.oneFingerDownAt
        fingers.twoFingersDownAt = nil
        _ = click(1, at: gr.location(in: self), touchDownAt: touchDownAt)
        triggerHaptic(.medium)
    }

    @objc private func pressedLong(_ gr: UILongPressGestureRecognizer) {
        guard gr.state == .began else { return }
        clickResolver.reset()
        fingers.dragStart.clear()
        _ = click(1, at: gr.location(in: self), touchDownAt: nil)
        triggerHaptic(.heavy)
    }

    /// Returns 2 for a double-click and so on.
    private func click(_ button: UInt8, at location: CGPoint, touchDownAt: TimeInterval?) -> UInt8 {
        let isTrackpad = inputMode == .trackpad
        let clickCount = clickResolver.registerClick(
            button: button,
            x: Double(location.x),
            y: Double(location.y),
            isRelativeMode: isTrackpad,
            at: TouchTimestampResolver.resolve(touchTimestamp: touchDownAt)
        )
        if let session, let point = isTrackpad ? .pointer : macPoint(for: location) {
            session.sendInput(.mouseDown(button: button, x: point.x, y: point.y, clickCount: clickCount), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: button, x: point.x, y: point.y))
        }
        return clickCount
    }

    // MARK: - One finger that moves

    @objc private func movedOneFinger(_ gr: UIPanGestureRecognizer) {
        if inputMode == .trackpad { movePointer(gr) } else { drag(gr) }
    }

    private func movePointer(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }
        let location = gr.location(in: self)
        switch gr.state {
        case .began:
            fingers.lastPanLocation = location
            fingers.dragStart.clear()
            // A tap followed at once by a moving finger holds the button down. A longer pause would turn many
            // ordinary pointer movements after a click into drags.
            let touchDownAt = fingers.oneFingerDownAt ?? ProcessInfo.processInfo.systemUptime
            if touchDownAt - fingers.lastTrackpadTapAt < 0.25 {
                fingers.isDragging = true
                session.sendInput(.mouseDown(button: 0, x: MacPoint.pointer.x, y: MacPoint.pointer.y, clickCount: 1), occurredAt: touchDownAt)
                triggerHaptic(.light)
            }
        case .changed:
            let dx = location.x - fingers.lastPanLocation.x, dy = location.y - fingers.lastPanLocation.y
            fingers.lastPanLocation = location
            clickResolver.noteRelativePointerMove(dx: Double(dx), dy: Double(dy))
            let gain = min(2.4, 1.0 + hypot(dx, dy) * 0.035) * trackpadSensitivity
            session.sendInput(.mouseMoveDelta(dx: Float(dx * gain), dy: Float(dy * gain), seq: session.nextMouseSequence()))
        case .ended, .cancelled, .failed:
            endDrag(at: .pointer)
        default:
            break
        }
    }

    private func drag(_ gr: UIPanGestureRecognizer) {
        let location = gr.location(in: self)
        guard let session, let point = macPoint(for: location) else { return }
        switch gr.state {
        case .began:
            fingers.isDragging = true
            clickResolver.reset()
            let start = fingers.dragStart.consumeOrFallback(
                currentX: Double(location.x),
                currentY: Double(location.y),
                fallbackTimestamp: fingers.oneFingerDownAt ?? ProcessInfo.processInfo.systemUptime
            )
            fingers.oneFingerDownAt = nil
            let startPoint = macPoint(for: CGPoint(x: start.x, y: start.y)) ?? point
            session.sendInput(.mouseDown(button: 0, x: startPoint.x, y: startPoint.y, clickCount: 1), occurredAt: start.timestamp)
            session.sendInput(.mouseMove(x: point.x, y: point.y, seq: session.nextMouseSequence()))
        case .changed:
            guard fingers.isDragging else { return }
            session.sendInput(.mouseMove(x: point.x, y: point.y, seq: session.nextMouseSequence()))
        case .ended, .cancelled, .failed:
            endDrag(at: point)
        default:
            break
        }
    }

    private func endDrag(at point: MacPoint) {
        guard fingers.isDragging else { return }
        fingers.isDragging = false
        session?.sendInput(.mouseUp(button: 0, x: point.x, y: point.y))
    }

    // MARK: - Two and three fingers

    /// Scrolls the Mac, or moves the enlarged picture on the iPad.
    @objc private func movedTwoFingers(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }
        let location = gr.location(in: self)
        // `pinched` moves the picture as well.
        if pinch.state == .began || pinch.state == .changed {
            fingers.scroll?.lastLocation = location
            return
        }

        switch gr.state {
        case .began:
            if inputMode == .directTouch, let point = macPoint(for: location) {
                // The page stays under the fingers.
                fingers.scroll = .init(anchor: point, gain: session.macPointsPerViewPoint(in: bounds.size), lastLocation: location)
            } else {
                fingers.scroll = .init(anchor: nil, gain: Self.freeScrollGain, lastLocation: location)
            }
        case .changed:
            guard let scroll = fingers.scroll else { return }
            fingers.scroll?.lastLocation = location
            let dx = location.x - scroll.lastLocation.x, dy = location.y - scroll.lastLocation.y
            let picture = session.transformState.currentZoomAndPan()
            if picture.zoom > 1.05 {
                showPicture(zoom: picture.zoom, panNDC: CGPoint(
                    x: picture.panNDC.x + (dx / max(1, bounds.width)) * 2.0,
                    y: picture.panNDC.y - (dy / max(1, bounds.height)) * 2.0
                ))
            } else {
                fingers.scroll?.hasMovedMac = true
                scrollMac(dx: dx, dy: dy, gain: scroll.gain, at: scroll.anchor)
            }
        case .ended:
            if let scroll = fingers.scroll, scroll.hasMovedMac { letScrollRunOut(velocity: gr.velocity(in: self), gain: scroll.gain) }
            fingers.scroll = nil
        case .cancelled, .failed:
            fingers.scroll = nil
        default:
            break
        }
    }

    /// Enlarges the picture on the iPad only, without asking the Mac.
    @objc private func pinched(_ gr: UIPinchGestureRecognizer) {
        guard let session else { return }
        let location = gr.location(in: self)
        let center = CGPoint(
            x: (location.x / max(1, bounds.width)) * 2.0 - 1.0,
            y: 1.0 - (location.y / max(1, bounds.height)) * 2.0
        )
        switch gr.state {
        case .began:
            let picture = session.transformState.currentZoomAndPan()
            fingers.pinch = .init(zoom: picture.zoom, panNDC: picture.panNDC, centerNDC: center)
        case .changed:
            guard let start = fingers.pinch else { return }
            let zoom = max(1.0, min(4.0, start.zoom * gr.scale))
            let ratio = zoom / max(0.01, start.zoom)
            // What was between the fingers stays there.
            let pan = zoom <= 1.02 ? .zero : CGPoint(
                x: center.x - (start.centerNDC.x - start.panNDC.x) * ratio,
                y: center.y - (start.centerNDC.y - start.panNDC.y) * ratio
            )
            showPicture(zoom: zoom, panNDC: pan)
            onZoomChanged?(zoom)
        default:
            break
        }
    }

    private func showPicture(zoom: CGFloat, panNDC: CGPoint) {
        session?.transformState.setZoomAndPan(zoom: zoom, panNDC: panNDC)
        session?.metalRenderer?.requestRedraw()
    }

    @objc private func swipedWithThreeFingers(_ gr: UISwipeGestureRecognizer) {
        let shortcut: SystemShortcutAction = switch gr.direction {
        case .left: .spaceRight
        case .right: .spaceLeft
        default: .missionControl
        }
        session?.sendInput(.systemShortcut(shortcut))
        triggerHaptic(.medium)
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}
