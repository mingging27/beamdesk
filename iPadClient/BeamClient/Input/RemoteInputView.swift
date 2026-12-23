import SwiftUI
import UIKit
import BeamCore

/// Multi-modal iPadOS input surface supporting:
/// 1. Direct Touch (tap, double-tap, long-press right-click, drag, 2-finger tap/scroll, pinch zoom, 3-finger Space swipe)
/// 2. Virtual Trackpad Mode (relative cursor with acceleration curve)
/// 3. External Magic Keyboard & Mouse/Trackpad (UIHover, indirect scroll, primary/secondary click, hardware keyDown/keyUp)
/// 4. On-screen iOS Keyboard with full Korean Hangul IME support
public struct RemoteInputView: UIViewRepresentable {
    @ObservedObject var session: ClientSession
    let inputMode: InputControlMode
    let naturalScrolling: Bool
    let trackpadSensitivity: Double
    let hapticsEnabled: Bool
    @Binding var activeModifiers: BeamModifiers
    @Binding var showSoftKeyboard: Bool
    @Binding var zoomLevel: CGFloat

    public func makeUIView(context: Context) -> RemoteInputSurfaceView {
        let view = RemoteInputSurfaceView()
        view.session = session
        view.configure(
            inputMode: inputMode,
            naturalScrolling: naturalScrolling,
            trackpadSensitivity: trackpadSensitivity,
            hapticsEnabled: hapticsEnabled
        )
        view.onModifiersConsumed = {
            DispatchQueue.main.async {
                activeModifiers = []
            }
        }
        view.onZoomChanged = { scale in
            DispatchQueue.main.async {
                zoomLevel = scale
            }
        }
        view.onSoftKeyboardDismissed = {
            DispatchQueue.main.async {
                showSoftKeyboard = false
            }
        }
        return view
    }

    public func updateUIView(_ uiView: RemoteInputSurfaceView, context: Context) {
        uiView.session = session
        uiView.configure(
            inputMode: inputMode,
            naturalScrolling: naturalScrolling,
            trackpadSensitivity: trackpadSensitivity,
            hapticsEnabled: hapticsEnabled
        )
        uiView.stickyModifiers = activeModifiers
        uiView.setSoftKeyboardVisible(showSoftKeyboard)
    }
}

public final class RemoteInputSurfaceView: UIView, UIGestureRecognizerDelegate, UITextFieldDelegate {
    weak var session: ClientSession?
    var stickyModifiers: BeamModifiers = []
    var onModifiersConsumed: (() -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?
    var onSoftKeyboardDismissed: (() -> Void)?

    private var inputMode: InputControlMode = .directTouch
    private var naturalScrolling: Bool = true
    private var trackpadSensitivity: Double = 1.4
    private var hapticsEnabled: Bool = true

    private var lastPanLocation: CGPoint = .zero
    private var lastScrollLocation: CGPoint = .zero
    private var isDirectDragging: Bool = false
    private var pinchBaseZoom: CGFloat = 1.0
    private var pinchBasePanNDC: CGPoint = .zero
    private var lastSingleTouchDownTimestamp: TimeInterval? = nil
    private var lastTwoFingerTouchDownTimestamp: TimeInterval? = nil

    // Hidden UITextField proxy for full Korean Hangul & Emoji iPadOS soft keyboard IME composition
    private let imeTextField = UITextField(frame: CGRect(x: -100, y: -100, width: 10, height: 10))
    private let imeSentinel = "\u{200B}" // Zero-width space sentinel so Backspace is always detectable

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        setupIMEProxy()
        setupGestureRecognizers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var canBecomeFirstResponder: Bool { true }

    func configure(inputMode: InputControlMode, naturalScrolling: Bool, trackpadSensitivity: Double, hapticsEnabled: Bool) {
        self.inputMode = inputMode
        self.naturalScrolling = naturalScrolling
        self.trackpadSensitivity = trackpadSensitivity
        self.hapticsEnabled = hapticsEnabled
    }

    func setSoftKeyboardVisible(_ visible: Bool) {
        if visible {
            if !imeTextField.isFirstResponder {
                resetIMESentinel()
                imeTextField.becomeFirstResponder()
            }
        } else {
            if imeTextField.isFirstResponder {
                imeTextField.resignFirstResponder()
                becomeFirstResponder()
            }
        }
    }

    private func setupIMEProxy() {
        imeTextField.alpha = 0.01
        imeTextField.autocorrectionType = .no
        imeTextField.autocapitalizationType = .none
        imeTextField.spellCheckingType = .no
        imeTextField.smartQuotesType = .no
        imeTextField.smartDashesType = .no
        imeTextField.returnKeyType = .default
        imeTextField.delegate = self
        imeTextField.addTarget(self, action: #selector(imeEditingChanged), for: .editingChanged)
        addSubview(imeTextField)
        resetIMESentinel()
    }

    private func resetIMESentinel() {
        imeTextField.text = imeSentinel
    }

    // MARK: - Gesture Setup

    private func setupGestureRecognizers() {
        // 1. Single-finger tap (Left Click)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1
        singleTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]

        // 2. Double-finger tap (Right Click)
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2

        // 3. Single-finger double tap (Double Click)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1
        singleTap.require(toFail: doubleTap)

        // 4. Long press (Right Click in Direct Touch)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45

        // 5. 1-finger pan (Drag in Direct Touch, Cursor move in Trackpad mode)
        let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
        oneFingerPan.minimumNumberOfTouches = 1
        oneFingerPan.maximumNumberOfTouches = 1
        oneFingerPan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]

        // 6. 2-finger pan (Smooth Trackpad Scroll)
        let twoFingerScroll = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerScroll(_:)))
        twoFingerScroll.minimumNumberOfTouches = 2
        twoFingerScroll.maximumNumberOfTouches = 2
        twoFingerScroll.delegate = self

        // 7. Pinch (Viewport GPU Zoom 1x..4x)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self

        // 8. 3-finger swipes (macOS Space Switch / Mission Control)
        let swipeLeft = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
        swipeLeft.numberOfTouchesRequired = 3
        swipeLeft.direction = .left

        let swipeRight = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
        swipeRight.numberOfTouchesRequired = 3
        swipeRight.direction = .right

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
        swipeUp.numberOfTouchesRequired = 3
        swipeUp.direction = .up

        // 9. Hardware Magic Keyboard / Bluetooth Mouse Hover + Indirect Click + Hardware Scroll
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

        let indirectPrimaryClick = UITapGestureRecognizer(target: self, action: #selector(handleIndirectPrimaryClick(_:)))
        indirectPrimaryClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        indirectPrimaryClick.buttonMaskRequired = .primary

        let indirectSecondaryClick = UITapGestureRecognizer(target: self, action: #selector(handleIndirectSecondaryClick(_:)))
        indirectSecondaryClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        indirectSecondaryClick.buttonMaskRequired = .secondary

        let indirectDrag = UIPanGestureRecognizer(target: self, action: #selector(handleIndirectDrag(_:)))
        indirectDrag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]

        let hardwareScroll = UIPanGestureRecognizer(target: self, action: #selector(handleHardwareScroll(_:)))
        hardwareScroll.allowedScrollTypesMask = [.continuous, .discrete]
        hardwareScroll.maximumNumberOfTouches = 0

        [singleTap, twoFingerTap, doubleTap, longPress, oneFingerPan, twoFingerScroll, pinch,
         swipeLeft, swipeRight, swipeUp, hover, indirectPrimaryClick, indirectSecondaryClick,
         indirectDrag, hardwareScroll].forEach { addGestureRecognizer($0) }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // Allow pinch zoom and 2-finger pan cleanly without fighting
        return (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
            || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
    }

    // MARK: - Touch Down Timestamps (UITouch.timestamp)

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        let activeCount = event?.allTouches?.filter { $0.phase == .began || $0.phase == .moved || $0.phase == .stationary }.count ?? touches.count
        if let earliest = touches.map(\.timestamp).min() {
            if activeCount >= 2 {
                lastTwoFingerTouchDownTimestamp = earliest
            } else {
                lastSingleTouchDownTimestamp = earliest
            }
        }
    }

    // MARK: - Touch & Pointer Gesture Handlers

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        if !imeTextField.isFirstResponder { becomeFirstResponder() }
        guard let session else { return }
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        if inputMode == .trackpad {
            session.sendInput(.mouseDown(button: 0, x: -1, y: -1, clickCount: 1), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 0, x: -1, y: -1))
        } else if let pt = normalizedPoint(for: gr.location(in: self)) {
            session.sendInput(.mouseMove(x: Float(pt.x), y: Float(pt.y), seq: session.nextMouseSequence()))
            session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: 1), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
        }
        triggerHaptic(.light)
    }

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        if inputMode == .trackpad {
            session.sendInput(.mouseDown(button: 0, x: -1, y: -1, clickCount: 2), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 0, x: -1, y: -1))
        } else if let pt = normalizedPoint(for: gr.location(in: self)) {
            session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: 2), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
        }
        triggerHaptic(.medium)
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let touchDownAt = lastTwoFingerTouchDownTimestamp ?? lastSingleTouchDownTimestamp
        lastTwoFingerTouchDownTimestamp = nil
        if inputMode == .trackpad {
            session.sendInput(.mouseDown(button: 1, x: -1, y: -1, clickCount: 1), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 1, x: -1, y: -1))
        } else if let pt = normalizedPoint(for: gr.location(in: self)) {
            session.sendInput(.mouseDown(button: 1, x: Float(pt.x), y: Float(pt.y), clickCount: 1), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 1, x: Float(pt.x), y: Float(pt.y)))
        }
        triggerHaptic(.medium)
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard gr.state == .began, let session else { return }
        if inputMode == .trackpad {
            session.sendInput(.mouseDown(button: 1, x: -1, y: -1, clickCount: 1))
            session.sendInput(.mouseUp(button: 1, x: -1, y: -1))
        } else if let pt = normalizedPoint(for: gr.location(in: self)) {
            session.sendInput(.mouseDown(button: 1, x: Float(pt.x), y: Float(pt.y), clickCount: 1))
            session.sendInput(.mouseUp(button: 1, x: Float(pt.x), y: Float(pt.y)))
        }
        triggerHaptic(.heavy)
    }

    @objc private func handleOneFingerPan(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }
        let loc = gr.location(in: self)

        if inputMode == .trackpad {
            switch gr.state {
            case .began:
                lastPanLocation = loc
            case .changed:
                let dx = loc.x - lastPanLocation.x
                let dy = loc.y - lastPanLocation.y
                lastPanLocation = loc
                // Smooth pointer acceleration curve (macOS-like feel)
                let speed = hypot(dx, dy)
                let accel = min(2.4, 1.0 + speed * 0.035) * trackpadSensitivity
                session.sendInput(.mouseMoveDelta(
                    dx: Float(dx * accel),
                    dy: Float(dy * accel),
                    seq: session.nextMouseSequence()
                ))
            default:
                break
            }
        } else {
            guard let pt = normalizedPoint(for: loc) else { return }
            switch gr.state {
            case .began:
                isDirectDragging = true
                let touchDownAt = lastSingleTouchDownTimestamp
                lastSingleTouchDownTimestamp = nil
                session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: 1), occurredAt: touchDownAt)
            case .changed:
                session.sendInput(.mouseMove(x: Float(pt.x), y: Float(pt.y), seq: session.nextMouseSequence()))
            case .ended, .cancelled, .failed:
                if isDirectDragging {
                    isDirectDragging = false
                    session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
                }
            default:
                break
            }
        }
    }

    @objc private func handleTwoFingerScroll(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }
        let loc = gr.location(in: self)
        switch gr.state {
        case .began:
            lastScrollLocation = loc
        case .changed:
            let dx = loc.x - lastScrollLocation.x
            let dy = loc.y - lastScrollLocation.y
            lastScrollLocation = loc

            // If zoomed in (> 1.05x), let 2-finger drag smoothly pan the zoomed viewport!
            let current = session.transformState.currentZoomAndPan()
            if current.zoom > 1.05 {
                let nextPan = CGPoint(
                    x: current.panNDC.x + (dx / max(1, bounds.width)) * 2.0,
                    y: current.panNDC.y - (dy / max(1, bounds.height)) * 2.0
                )
                session.transformState.setZoomAndPan(zoom: current.zoom, panNDC: nextPan)
                session.metalRenderer?.requestRedraw()
                return
            }

            let sign: CGFloat = naturalScrolling ? 1.0 : -1.0
            session.sendInput(.scroll(
                dx: Float(dx * 2.2 * sign),
                dy: Float(dy * 2.2 * sign),
                isPrecise: true
            ))
        default:
            break
        }
    }

    @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
        guard let session else { return }
        switch gr.state {
        case .began:
            let cur = session.transformState.currentZoomAndPan()
            pinchBaseZoom = cur.zoom
            pinchBasePanNDC = cur.panNDC
        case .changed:
            let nextZoom = max(1.0, min(4.0, pinchBaseZoom * gr.scale))
            let nextPan = nextZoom <= 1.02 ? .zero : pinchBasePanNDC
            session.transformState.setZoomAndPan(zoom: nextZoom, panNDC: nextPan)
            session.metalRenderer?.requestRedraw()
            onZoomChanged?(nextZoom)
        default:
            break
        }
    }

    @objc private func handleThreeFingerSwipe(_ gr: UISwipeGestureRecognizer) {
        guard let session else { return }
        switch gr.direction {
        case .left:
            session.sendInput(.systemShortcut(.spaceRight))
        case .right:
            session.sendInput(.systemShortcut(.spaceLeft))
        case .up:
            session.sendInput(.systemShortcut(.missionControl))
        default:
            break
        }
        triggerHaptic(.medium)
    }

    // MARK: - Hardware Magic Keyboard Trackpad / Mouse Handlers

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        guard let session, gr.state == .began || gr.state == .changed else { return }
        guard let pt = normalizedPoint(for: gr.location(in: self)) else { return }
        session.sendInput(.mouseMove(x: Float(pt.x), y: Float(pt.y), seq: session.nextMouseSequence()))
    }

    @objc private func handleIndirectPrimaryClick(_ gr: UITapGestureRecognizer) {
        if !imeTextField.isFirstResponder { becomeFirstResponder() }
        guard let session, let pt = normalizedPoint(for: gr.location(in: self)) else { return }
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: 1), occurredAt: touchDownAt)
        session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
    }

    @objc private func handleIndirectSecondaryClick(_ gr: UITapGestureRecognizer) {
        guard let session, let pt = normalizedPoint(for: gr.location(in: self)) else { return }
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        session.sendInput(.mouseDown(button: 1, x: Float(pt.x), y: Float(pt.y), clickCount: 1), occurredAt: touchDownAt)
        session.sendInput(.mouseUp(button: 1, x: Float(pt.x), y: Float(pt.y)))
    }

    @objc private func handleIndirectDrag(_ gr: UIPanGestureRecognizer) {
        guard let session, let pt = normalizedPoint(for: gr.location(in: self)) else { return }
        switch gr.state {
        case .began:
            let touchDownAt = lastSingleTouchDownTimestamp
            lastSingleTouchDownTimestamp = nil
            session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: 1), occurredAt: touchDownAt)
        case .changed:
            session.sendInput(.mouseMove(x: Float(pt.x), y: Float(pt.y), seq: session.nextMouseSequence()))
        case .ended, .cancelled:
            session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
        default:
            break
        }
    }

    @objc private func handleHardwareScroll(_ gr: UIPanGestureRecognizer) {
        guard let session, gr.state == .changed else { return }
        let translation = gr.translation(in: self)
        gr.setTranslation(.zero, in: self)
        let sign: CGFloat = naturalScrolling ? 1.0 : -1.0
        session.sendInput(.scroll(
            dx: Float(translation.x * 2.5 * sign),
            dy: Float(translation.y * 2.5 * sign),
            isPrecise: true
        ))
    }

    // MARK: - Hardware External Keyboard (Magic Keyboard)

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: Int(key.keyCode.rawValue)) {
                let mods = mapModifiers(key.modifierFlags).union(stickyModifiers)
                session?.sendInput(.keyDown(macKeyCode: macCode, modifiers: mods.rawValue), occurredAt: event?.timestamp)
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: Int(key.keyCode.rawValue)) {
                let mods = mapModifiers(key.modifierFlags).union(stickyModifiers)
                session?.sendInput(.keyUp(macKeyCode: macCode, modifiers: mods.rawValue))
                if !stickyModifiers.isEmpty {
                    stickyModifiers = []
                    onModifiersConsumed?()
                }
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    // MARK: - Soft Keyboard / Korean Hangul IME Proxy

    @objc private func imeEditingChanged() {
        // Wait until Korean Hangul IME finishes active marked composition before flushing characters
        if imeTextField.markedTextRange != nil {
            return
        }
        let current = imeTextField.text ?? ""
        if current.isEmpty {
            // Sentinel was deleted -> user pressed Backspace!
            session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
            session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
            resetIMESentinel()
            return
        }

        let cleaned = current.replacingOccurrences(of: imeSentinel, with: "")
        if !cleaned.isEmpty {
            if !stickyModifiers.isEmpty, cleaned.count == 1, let asciiKey = asciiToMacKeyCode(cleaned.lowercased()) {
                session?.sendInput(.keyDown(macKeyCode: asciiKey, modifiers: stickyModifiers.rawValue))
                session?.sendInput(.keyUp(macKeyCode: asciiKey, modifiers: stickyModifiers.rawValue))
                stickyModifiers = []
                onModifiersConsumed?()
            } else {
                session?.sendInput(.unicodeText(cleaned))
            }
            resetIMESentinel()
        }
    }

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        return false
    }

    public func textFieldDidEndEditing(_ textField: UITextField) {
        onSoftKeyboardDismissed?()
    }

    // MARK: - Helpers

    private func normalizedPoint(for point: CGPoint) -> CGPoint? {
        session?.transformState.normalizedMacPoint(from: point, in: bounds)
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private func mapModifiers(_ flags: UIKeyModifierFlags) -> BeamModifiers {
        var mods: BeamModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.alternate) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.alphaShift) { mods.insert(.capsLock) }
        return mods
    }

    private func asciiToMacKeyCode(_ char: String) -> UInt16? {
        let map: [String: UInt16] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
            "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
            "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15,
            "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C,
            "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23,
            "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, ",": 0x2B, "/": 0x2C,
            "n": 0x2D, "m": 0x2E, ".": 0x2F, " ": 0x31
        ]
        return map[char]
    }
}
