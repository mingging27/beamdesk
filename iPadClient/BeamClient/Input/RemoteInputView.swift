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

/// Hidden UITextField proxy that forwards coding `UIKeyCommand`s to `RemoteInputSurfaceView` even while soft keyboard is open.
private final class BeamIMETextField: UITextField {
    weak var shortcutDelegateView: RemoteInputSurfaceView?

    override var keyCommands: [UIKeyCommand]? {
        shortcutDelegateView?.codingPriorityKeyCommands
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

    // Step 4 shared BeamCore interaction controllers
    private let clickResolver = MultiClickResolver(maxIntervalSeconds: 0.32, maxDistancePoints: 32.0, maxClickCount: 3)
    private let directDragAnchor = DragStartAnchor()
    private let indirectDragAnchor = DragStartAnchor()
    private let imeProcessor = SoftKeyboardIMEProcessor()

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

    // Hardware external keyboard hold & shortcut deduplication ([A]#8, [A]#9, [B]#5)
    private let shortcutDeduplicator = KeyboardShortcutDeduplicator()
    private var keyKeepAliveTimer: Timer?
    private var lifecycleObservers: [NSObjectProtocol] = []

    // Hidden UITextField proxy for Korean Hangul & Emoji iPadOS soft keyboard IME composition
    private let imeTextField = BeamIMETextField(frame: CGRect(x: -100, y: -100, width: 10, height: 10))
    private let imeSentinel = SoftKeyboardIMEProcessor.sentinel
    private var isResettingIMEField = false
    private var isApplyingIMEAction = false

    fileprivate lazy var codingPriorityKeyCommands: [UIKeyCommand] = buildCodingKeyCommands()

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

    func setSoftKeyboardVisible(_ visible: Bool) {
        if visible {
            if !imeTextField.isFirstResponder {
                resetIMESentinel()
                imeTextField.becomeFirstResponder()
            }
        } else {
            if imeTextField.isFirstResponder {
                flushPendingIMEText()
                imeTextField.resignFirstResponder()
                becomeFirstResponder()
            }
        }
    }

    private func setupIMEProxy() {
        imeTextField.shortcutDelegateView = self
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
        isResettingIMEField = true
        imeTextField.text = imeSentinel
        imeProcessor.reset()
        isResettingIMEField = false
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

    // MARK: - Coding Shortcut Priority (Spec Section 7)

    private func buildCodingKeyCommands() -> [UIKeyCommand] {
        var commands: [UIKeyCommand] = []
        for (idx, spec) in CodingShortcutCatalog.all.enumerated() {
            let input: String
            switch spec.uiKeyInput {
            case "UIKeyInputLeftArrow": input = UIKeyCommand.inputLeftArrow
            case "UIKeyInputRightArrow": input = UIKeyCommand.inputRightArrow
            case "UIKeyInputUpArrow": input = UIKeyCommand.inputUpArrow
            case "UIKeyInputDownArrow": input = UIKeyCommand.inputDownArrow
            case "UIKeyInputEscape": input = UIKeyCommand.inputEscape
            default: input = spec.uiKeyInput
            }

            let cmd = UIKeyCommand(
                title: spec.label,
                image: nil,
                action: #selector(handleCodingKeyCommand(_:)),
                input: input,
                modifierFlags: uiModifierFlags(from: spec.modifiers),
                propertyList: idx
            )
            cmd.wantsPriorityOverSystemBehavior = true
            cmd.discoverabilityTitle = spec.label
            commands.append(cmd)
        }
        return commands
    }

    @objc private func handleCodingKeyCommand(_ command: UIKeyCommand) {
        guard let idx = command.propertyList as? Int,
              idx >= 0 && idx < CodingShortcutCatalog.all.count else {
            return
        }
        let spec = CodingShortcutCatalog.all[idx]
        let now = ProcessInfo.processInfo.systemUptime
        let combinedMods = KeyboardShortcutDeduplicator.normalizedModifiers(spec.modifiers.union(stickyModifiers))

        // [A]#8: Deduplicate strictly against currently held keys (no 60ms timer, ignores repeat UIKeyCommands, ignores Caps Lock)
        guard shortcutDeduplicator.onUIKeyCommand(macKeyCode: spec.macKeyCode, modifiers: combinedMods) else {
            return
        }

        if let sysAction = spec.systemShortcutFallback {
            session?.sendInput(.systemShortcut(sysAction), occurredAt: now)
            _ = shortcutDeduplicator.finishCommandDispatchTurn()
        } else {
            session?.sendInput(.keyDown(macKeyCode: spec.macKeyCode, modifiers: combinedMods.rawValue), occurredAt: now)
            // If `pressesBegan` does not claim this press within the current event turn (OS-only UIKeyCommand),
            // emit matching `.keyUp` on the next runloop turn so subsequent presses work cleanly.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for released in self.shortcutDeduplicator.finishCommandDispatchTurn() {
                    self.session?.sendInput(.keyUp(macKeyCode: released.macKeyCode, modifiers: released.modifiers.rawValue))
                }
            }
        }
        if !stickyModifiers.isEmpty {
            stickyModifiers = []
            onModifiersConsumed?()
        }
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

    // MARK: - Hardware External Keyboard (0.1s Keepalive in .common RunLoop + Held-Key Deduplication + pressesCancelled)

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: Int(key.keyCode.rawValue)) {
                let mods = KeyboardShortcutDeduplicator.normalizedModifiers(mapModifiers(key.modifierFlags).union(stickyModifiers))
                if shortcutDeduplicator.onPressesBegan(macKeyCode: macCode, modifiers: mods) {
                    session?.sendInput(.keyDown(macKeyCode: macCode, modifiers: mods.rawValue), occurredAt: event?.timestamp)
                }
                ensureKeyKeepAliveTimerRunning()
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleHardwarePressRelease(presses) {
            super.pressesEnded(presses, with: event)
        }
    }

    /// [B]#4: Treat `pressesCancelled` identically to `pressesEnded` so keys never remain stuck down on Mac.
    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handleHardwarePressRelease(presses) {
            super.pressesCancelled(presses, with: event)
        }
    }

    private func handleHardwarePressRelease(_ presses: Set<UIPress>) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: Int(key.keyCode.rawValue)) {
                let fallbackMods = KeyboardShortcutDeduplicator.normalizedModifiers(mapModifiers(key.modifierFlags).union(stickyModifiers))
                if let mods = shortcutDeduplicator.onPressesEndedOrCancelled(macKeyCode: macCode, fallbackModifiers: fallbackMods) {
                    session?.sendInput(.keyUp(macKeyCode: macCode, modifiers: mods.rawValue))
                }
                if !stickyModifiers.isEmpty {
                    stickyModifiers = []
                    onModifiersConsumed?()
                }
                handled = true
            }
        }
        if shortcutDeduplicator.heldKeys.isEmpty {
            keyKeepAliveTimer?.invalidate()
            keyKeepAliveTimer = nil
        }
        return handled
    }

    /// [B]#5 & [A]#9: Send 0.1s `keyHoldKeepAlive` heartbeats on `.common` RunLoop mode so scrolling/tracking never stalls keepalive.
    private func ensureKeyKeepAliveTimerRunning() {
        guard keyKeepAliveTimer == nil else { return }
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            guard let self else { return }
            let held = self.shortcutDeduplicator.heldKeys
            if held.isEmpty {
                self.keyKeepAliveTimer?.invalidate()
                self.keyKeepAliveTimer = nil
                return
            }
            for (code, mods) in held {
                self.session?.sendInput(.keyHoldKeepAlive(macKeyCode: code, modifiers: mods.rawValue))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        keyKeepAliveTimer = timer
    }

    // MARK: - Soft Keyboard / Korean Hangul IME Proxy (Diff + Committed Prefix + Pre-Action Commit)

    /// [A]#4: Commits any pending Korean syllable and resets both the hidden field and `SoftKeyboardIMEProcessor`
    /// BEFORE clicks, drags, arrow keys, shortcuts, or virtual bar buttons so subsequent Hangul input never emits Backspaces.
    private func commitAndResetSoftKeyboardIME() {
        guard !isApplyingIMEAction else { return }
        let currentText = imeTextField.text ?? ""
        let hasPending = (currentText != imeSentinel) || (imeTextField.markedTextRange != nil) || imeProcessor.hasPendingCommittedBuffer
        guard hasPending else { return }

        isApplyingIMEAction = true
        defer { isApplyingIMEAction = false }
        imeTextField.unmarkText()
        let action = imeProcessor.commitAndReset(fullText: imeTextField.text ?? currentText)
        applyIMEAction(action)
    }

    @objc private func imeEditingChanged() {
        guard !isResettingIMEField else { return }
        let fullText = imeTextField.text ?? ""
        let markedStartOffset: Int? = imeTextField.markedTextRange.map { range in
            imeTextField.offset(from: imeTextField.beginningOfDocument, to: range.start)
        }

        isApplyingIMEAction = true
        defer { isApplyingIMEAction = false }
        let action = imeProcessor.processUpdate(fullText: fullText, markedStartUTF16Offset: markedStartOffset)
        applyIMEAction(action)
    }

    private func flushPendingIMEText() {
        commitAndResetSoftKeyboardIME()
    }

    private func applyIMEAction(_ action: SoftKeyboardIMEProcessor.Action) {
        if action.backspaceCount > 0 {
            for _ in 0..<action.backspaceCount {
                session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
                session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyDelete, modifiers: stickyModifiers.rawValue))
            }
        }

        if !action.textToCommit.isEmpty {
            if !stickyModifiers.isEmpty, action.textToCommit.count == 1,
               let asciiKey = asciiToMacKeyCode(action.textToCommit.lowercased()) {
                session?.sendInput(.keyDown(macKeyCode: asciiKey, modifiers: stickyModifiers.rawValue))
                session?.sendInput(.keyUp(macKeyCode: asciiKey, modifiers: stickyModifiers.rawValue))
                stickyModifiers = []
                onModifiersConsumed?()
            } else {
                session?.sendInput(.unicodeText(action.textToCommit))
            }
        }

        if action.shouldResetFieldToSentinel {
            isResettingIMEField = true
            imeTextField.text = imeSentinel
            isResettingIMEField = false
        }
    }

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        // Flush any uncommitted marked Korean syllable BEFORE sending Return so the final syllable isn't lost!
        flushPendingIMEText()
        session?.sendInput(.keyDown(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        session?.sendInput(.keyUp(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: stickyModifiers.rawValue))
        return false
    }

    public func textFieldDidEndEditing(_ textField: UITextField) {
        flushPendingIMEText()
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

    private func uiModifierFlags(from mods: BeamModifiers) -> UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if mods.contains(.shift) { flags.insert(.shift) }
        if mods.contains(.control) { flags.insert(.control) }
        if mods.contains(.option) { flags.insert(.alternate) }
        if mods.contains(.command) { flags.insert(.command) }
        if mods.contains(.capsLock) { flags.insert(.alphaShift) }
        return flags
    }

    private func asciiToMacKeyCode(_ char: String) -> UInt16? {
        let map: [String: UInt16] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
            "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
            "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15,
            "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C,
            "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23,
            "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, ",": 0x2B, "/": 0x2C,
            "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32, " ": 0x31
        ]
        return map[char]
    }
}
