import SwiftUI
import UIKit
import BeamCore

/// Multi-modal iPadOS input surface supporting:
/// 1. Direct Touch (instant 0ms-wait tap + multi-click, exact touch-down drag anchor, 2-finger right-click/scroll, local GPU pinch zoom & pan, 3-finger Space swipe)
/// 2. Virtual Trackpad Mode (relative cursor with unified multi-click rule)
/// 3. External Magic Keyboard & Mouse/Trackpad (UIHover, indirect click/drag with unified multi-click & touch-down anchor,
///    hardware keyDown/keyUp/pressesCancelled, 0.1s keyHoldKeepAlive for Mac-side key repeat, coding shortcut priority)
/// 4. On-screen iOS Keyboard with incremental Korean Hangul IME processor (no jamo splitting)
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
        view.attach(to: session)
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
        uiView.attach(to: session)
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

public final class RemoteInputSurfaceView: UIView, UIGestureRecognizerDelegate {
    weak var session: ClientSession?
    var stickyModifiers: BeamModifiers = []
    var onModifiersConsumed: (() -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?
    var onSoftKeyboardDismissed: (() -> Void)?

    private var inputMode: InputControlMode = .directTouch
    private var naturalScrolling: Bool = true
    private var trackpadSensitivity: Double = 1.4
    private var hapticsEnabled: Bool = true

    private let clickResolver = MultiClickResolver(maxIntervalSeconds: 0.32, maxDistancePoints: 32.0, maxClickCount: 3)
    private let directDragAnchor = DragStartAnchor()
    private let indirectDragAnchor = DragStartAnchor()
    internal let imeProcessor = SoftKeyboardIMEProcessor()

    private var lastPanLocation: CGPoint = .zero
    private var lastScrollLocation: CGPoint = .zero
    private var isDirectDragging: Bool = false
    private var isIndirectDragging: Bool = false
    private var pinchBaseZoom: CGFloat = 1.0
    private var pinchBasePanNDC: CGPoint = .zero
    private var pinchBaseLocation: CGPoint = .zero
    private weak var pinchGestureRecognizer: UIPinchGestureRecognizer?
    private var lastSingleTouchDownTimestamp: TimeInterval? = nil
    private var lastTwoFingerTouchDownTimestamp: TimeInterval? = nil

    internal let shortcutDeduplicator = KeyboardShortcutDeduplicator()
    internal var keyKeepAliveTimer: Timer?
    private var lifecycleObservers: [NSObjectProtocol] = []

    internal let imeTextField = BeamIMETextField(frame: CGRect(x: -100, y: -100, width: 10, height: 10))
    internal let imeSentinel = SoftKeyboardIMEProcessor.sentinel
    internal var isResettingIMEField = false
    internal var isApplyingIMEAction = false

    internal lazy var codingPriorityKeyCommands: [UIKeyCommand] = buildCodingKeyCommands()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        setupIMEProxy()
        setupGestureRecognizers()
        setupLifecycleObservers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        keyKeepAliveTimer?.invalidate()
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public override var canBecomeFirstResponder: Bool { true }

    public override var keyCommands: [UIKeyCommand]? {
        codingPriorityKeyCommands
    }

    func attach(to session: ClientSession) {
        self.session = session
        session.onBeforeNonTextInput = { [weak self] in
            self?.commitAndResetSoftKeyboardIME()
        }
    }

    func configure(inputMode: InputControlMode, naturalScrolling: Bool, trackpadSensitivity: Double, hapticsEnabled: Bool) {
        if self.inputMode != inputMode {
            clickResolver.reset()
        }
        self.inputMode = inputMode
        self.naturalScrolling = naturalScrolling
        self.trackpadSensitivity = trackpadSensitivity
        self.hapticsEnabled = hapticsEnabled
    }

    private func setupLifecycleObservers() {
        let resignObs = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseAllLocalAndRemoteInputs()
        }
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.releaseAllLocalAndRemoteInputs()
        }
        lifecycleObservers = [resignObs, bgObs]
    }

    private func releaseAllLocalAndRemoteInputs() {
        keyKeepAliveTimer?.invalidate()
        keyKeepAliveTimer = nil
        shortcutDeduplicator.reset()
        isDirectDragging = false
        isIndirectDragging = false
        directDragAnchor.clear()
        indirectDragAnchor.clear()
        clickResolver.reset()
        session?.releaseAllRemoteInputs()
    }

    // MARK: - Gesture Setup

    private func setupGestureRecognizers() {
        // 1. Single-finger tap (IMMEDIATE Left Click — NO doubleTap require(toFail:) wait!)
        // Multi-clicks (clickCount 2 / 3) are resolved instantaneously via `MultiClickResolver`.
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1
        singleTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]

        // 2. Two-finger tap (Right Click)
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2

        // 3. Long press (Right Click in Direct Touch)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45

        // 4. 1-finger pan (Drag in Direct Touch using initial touch-down anchor; Cursor move in Trackpad mode)
        let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
        oneFingerPan.minimumNumberOfTouches = 1
        oneFingerPan.maximumNumberOfTouches = 1
        oneFingerPan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]

        // 5. 2-finger pan (Local Viewport Pan when zoomed; Smooth Trackpad Scroll otherwise)
        let twoFingerScroll = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerScroll(_:)))
        twoFingerScroll.minimumNumberOfTouches = 2
        twoFingerScroll.maximumNumberOfTouches = 2
        twoFingerScroll.delegate = self

        // 6. Pinch (Immediate Local GPU Viewport Zoom 1x..4x + Focal Pan — Zero Network Wait)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        self.pinchGestureRecognizer = pinch

        // 7. 3-finger swipes (macOS Space Switch / Mission Control)
        let swipeLeft = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
        swipeLeft.numberOfTouchesRequired = 3
        swipeLeft.direction = .left

        let swipeRight = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
        swipeRight.numberOfTouchesRequired = 3
        swipeRight.direction = .right

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(handleThreeFingerSwipe(_:)))
        swipeUp.numberOfTouchesRequired = 3
        swipeUp.direction = .up

        // 8. Hardware Magic Keyboard / Bluetooth Mouse Hover + Indirect Click (unified MultiClickResolver) + Drag + Scroll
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

        [singleTap, twoFingerTap, longPress, oneFingerPan, twoFingerScroll, pinch,
         swipeLeft, swipeRight, swipeUp, hover, indirectPrimaryClick, indirectSecondaryClick,
         indirectDrag, hardwareScroll].forEach { addGestureRecognizer($0) }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
            || (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
    }

    // MARK: - Touch Down Timestamps & Exact Drag Start Anchor ([B]#1)

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        let activeCount = event?.allTouches?.filter { $0.phase == .began || $0.phase == .moved || $0.phase == .stationary }.count ?? touches.count

        if let firstTouch = touches.min(by: { $0.timestamp < $1.timestamp }) {
            let loc = firstTouch.location(in: self)
            if firstTouch.type == .indirectPointer {
                lastSingleTouchDownTimestamp = firstTouch.timestamp
                indirectDragAnchor.recordTouchDown(x: Double(loc.x), y: Double(loc.y), timestamp: firstTouch.timestamp)
            } else if activeCount >= 2 {
                lastTwoFingerTouchDownTimestamp = firstTouch.timestamp
                directDragAnchor.clear()
            } else {
                lastSingleTouchDownTimestamp = firstTouch.timestamp
                directDragAnchor.recordTouchDown(x: Double(loc.x), y: Double(loc.y), timestamp: firstTouch.timestamp)
            }
        }
    }

    // MARK: - Touch & Pointer Gesture Handlers

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        if !imeTextField.isFirstResponder { becomeFirstResponder() }
        guard let session else { return }
        let loc = gr.location(in: self)
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        directDragAnchor.clear()

        let now = TouchTimestampResolver.resolve(touchTimestamp: touchDownAt)
        let clickCount = clickResolver.registerClick(
            button: 0,
            x: Double(loc.x),
            y: Double(loc.y),
            isRelativeMode: inputMode == .trackpad,
            at: now
        )

        if inputMode == .trackpad {
            session.sendInput(.mouseDown(button: 0, x: -1, y: -1, clickCount: clickCount), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 0, x: -1, y: -1))
        } else if let pt = normalizedPoint(for: loc) {
            // Send mouseDown + mouseUp strictly on ordered TCP (mouseDown already positions cursor at pt)
            session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: clickCount), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
        }
        triggerHaptic(clickCount >= 2 ? .medium : .light)
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let loc = gr.location(in: self)
        let touchDownAt = lastTwoFingerTouchDownTimestamp ?? lastSingleTouchDownTimestamp
        lastTwoFingerTouchDownTimestamp = nil
        let now = TouchTimestampResolver.resolve(touchTimestamp: touchDownAt)
        let clickCount = clickResolver.registerClick(
            button: 1,
            x: Double(loc.x),
            y: Double(loc.y),
            isRelativeMode: inputMode == .trackpad,
            at: now
        )

        if inputMode == .trackpad {
            session.sendInput(.mouseDown(button: 1, x: -1, y: -1, clickCount: clickCount), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 1, x: -1, y: -1))
        } else if let pt = normalizedPoint(for: loc) {
            session.sendInput(.mouseDown(button: 1, x: Float(pt.x), y: Float(pt.y), clickCount: clickCount), occurredAt: touchDownAt)
            session.sendInput(.mouseUp(button: 1, x: Float(pt.x), y: Float(pt.y)))
        }
        triggerHaptic(.medium)
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard gr.state == .began, let session else { return }
        clickResolver.reset()
        directDragAnchor.clear()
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
                directDragAnchor.clear()
            case .changed:
                let dx = loc.x - lastPanLocation.x
                let dy = loc.y - lastPanLocation.y
                lastPanLocation = loc
                clickResolver.noteRelativePointerMove(dx: Double(dx), dy: Double(dy))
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
            guard let curPt = normalizedPoint(for: loc) else { return }
            switch gr.state {
            case .began:
                isDirectDragging = true
                clickResolver.reset()
                let fallbackTs = lastSingleTouchDownTimestamp ?? ProcessInfo.processInfo.systemUptime
                lastSingleTouchDownTimestamp = nil
                // [B]#1: Start drag at EXACT initial finger touch-down position, NOT post-threshold pan recognition point!
                let anchor = directDragAnchor.consumeOrFallback(
                    currentX: Double(loc.x),
                    currentY: Double(loc.y),
                    fallbackTimestamp: fallbackTs
                )
                let anchorPt = normalizedPoint(for: CGPoint(x: anchor.x, y: anchor.y)) ?? curPt
                session.sendInput(.mouseDown(button: 0, x: Float(anchorPt.x), y: Float(anchorPt.y), clickCount: 1), occurredAt: anchor.timestamp)
                // Immediately follow with current position over the SAME ordered TCP stream if finger already moved
                if hypot(curPt.x - anchorPt.x, curPt.y - anchorPt.y) > 0.0005 {
                    session.sendInput(.mouseMove(x: Float(curPt.x), y: Float(curPt.y), seq: session.nextMouseSequence()))
                }
            case .changed:
                guard isDirectDragging else { return }
                session.sendInput(.mouseMove(x: Float(curPt.x), y: Float(curPt.y), seq: session.nextMouseSequence()))
            case .ended, .cancelled, .failed:
                if isDirectDragging {
                    isDirectDragging = false
                    session.sendInput(.mouseUp(button: 0, x: Float(curPt.x), y: Float(curPt.y)))
                }
            default:
                break
            }
        }
    }

    @objc private func handleTwoFingerScroll(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }
        // While actively pinching, let `handlePinch` drive both local zoom AND local pan smoothly without fighting
        if let pinch = pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed {
            lastScrollLocation = gr.location(in: self)
            return
        }

        let loc = gr.location(in: self)
        switch gr.state {
        case .began:
            lastScrollLocation = loc
        case .changed:
            let dx = loc.x - lastScrollLocation.x
            let dy = loc.y - lastScrollLocation.y
            lastScrollLocation = loc

            // Local viewport pan when zoomed in (> 1.05x) — ZERO network wait!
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
        let loc = gr.location(in: self)
        switch gr.state {
        case .began:
            let cur = session.transformState.currentZoomAndPan()
            pinchBaseZoom = cur.zoom
            pinchBasePanNDC = cur.panNDC
            pinchBaseLocation = loc
        case .changed:
            // Pure local GPU zoom + simultaneous 2-finger focal pan with ZERO network wait!
            let nextZoom = max(1.0, min(4.0, pinchBaseZoom * gr.scale))
            let ratio = nextZoom / max(0.01, pinchBaseZoom)
            let baseNDCX = (pinchBaseLocation.x / max(1, bounds.width)) * 2.0 - 1.0
            let baseNDCY = 1.0 - (pinchBaseLocation.y / max(1, bounds.height)) * 2.0
            let curNDCX = (loc.x / max(1, bounds.width)) * 2.0 - 1.0
            let curNDCY = 1.0 - (loc.y / max(1, bounds.height)) * 2.0

            let nextPan: CGPoint
            if nextZoom <= 1.02 {
                nextPan = .zero
            } else {
                nextPan = CGPoint(
                    x: curNDCX - (baseNDCX - pinchBasePanNDC.x) * ratio,
                    y: curNDCY - (baseNDCY - pinchBasePanNDC.y) * ratio
                )
            }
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

    // MARK: - Hardware Magic Keyboard Trackpad / Mouse Handlers (Unified MultiClickResolver + Anchor)

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        guard let session, gr.state == .began || gr.state == .changed else { return }
        guard let pt = normalizedPoint(for: gr.location(in: self)) else { return }
        session.sendInput(.mouseMove(x: Float(pt.x), y: Float(pt.y), seq: session.nextMouseSequence()))
    }

    @objc private func handleIndirectPrimaryClick(_ gr: UITapGestureRecognizer) {
        if !imeTextField.isFirstResponder { becomeFirstResponder() }
        guard let session else { return }
        let loc = gr.location(in: self)
        guard let pt = normalizedPoint(for: loc) else { return }
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        indirectDragAnchor.clear()

        let now = TouchTimestampResolver.resolve(touchTimestamp: touchDownAt)
        let clickCount = clickResolver.registerClick(button: 0, x: Double(loc.x), y: Double(loc.y), isRelativeMode: false, at: now)
        session.sendInput(.mouseDown(button: 0, x: Float(pt.x), y: Float(pt.y), clickCount: clickCount), occurredAt: touchDownAt)
        session.sendInput(.mouseUp(button: 0, x: Float(pt.x), y: Float(pt.y)))
    }

    @objc private func handleIndirectSecondaryClick(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let loc = gr.location(in: self)
        guard let pt = normalizedPoint(for: loc) else { return }
        let touchDownAt = lastSingleTouchDownTimestamp
        lastSingleTouchDownTimestamp = nil
        indirectDragAnchor.clear()

        let now = TouchTimestampResolver.resolve(touchTimestamp: touchDownAt)
        let clickCount = clickResolver.registerClick(button: 1, x: Double(loc.x), y: Double(loc.y), isRelativeMode: false, at: now)
        session.sendInput(.mouseDown(button: 1, x: Float(pt.x), y: Float(pt.y), clickCount: clickCount), occurredAt: touchDownAt)
        session.sendInput(.mouseUp(button: 1, x: Float(pt.x), y: Float(pt.y)))
    }

    @objc private func handleIndirectDrag(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }
        let loc = gr.location(in: self)
        guard let curPt = normalizedPoint(for: loc) else { return }
        switch gr.state {
        case .began:
            isIndirectDragging = true
            clickResolver.reset()
            let fallbackTs = lastSingleTouchDownTimestamp ?? ProcessInfo.processInfo.systemUptime
            lastSingleTouchDownTimestamp = nil
            let anchor = indirectDragAnchor.consumeOrFallback(
                currentX: Double(loc.x),
                currentY: Double(loc.y),
                fallbackTimestamp: fallbackTs
            )
            let anchorPt = normalizedPoint(for: CGPoint(x: anchor.x, y: anchor.y)) ?? curPt
            session.sendInput(.mouseDown(button: 0, x: Float(anchorPt.x), y: Float(anchorPt.y), clickCount: 1), occurredAt: anchor.timestamp)
            if hypot(curPt.x - anchorPt.x, curPt.y - anchorPt.y) > 0.0005 {
                session.sendInput(.mouseMove(x: Float(curPt.x), y: Float(curPt.y), seq: session.nextMouseSequence()))
            }
        case .changed:
            guard isIndirectDragging else { return }
            session.sendInput(.mouseMove(x: Float(curPt.x), y: Float(curPt.y), seq: session.nextMouseSequence()))
        case .ended, .cancelled, .failed:
            if isIndirectDragging {
                isIndirectDragging = false
                session.sendInput(.mouseUp(button: 0, x: Float(curPt.x), y: Float(curPt.y)))
            }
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

    // MARK: - Hardware External Keyboard Overrides (delegated to RemoteHardwareKeyboard.swift)

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleHardwarePressesBegan(presses, eventTimestamp: event?.timestamp) {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleHardwarePressRelease(presses) {
            super.pressesEnded(presses, with: event)
        }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleHardwarePressRelease(presses) {
            super.pressesCancelled(presses, with: event)
        }
    }

    // MARK: - Helpers

    private func normalizedPoint(for point: CGPoint) -> CGPoint? {
        session?.transformState.normalizedMacPoint(from: point, in: bounds)
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}
