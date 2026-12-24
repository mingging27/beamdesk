import SwiftUI
import UIKit
import BeamCore

/// Takes what the person does with fingers, a mouse and a keyboard and sends it to the Mac.
public struct RemoteInputView: UIViewRepresentable {
    @ObservedObject var session: ClientSession
    let inputMode: InputControlMode
    let naturalScrolling: Bool
    let trackpadSensitivity: Double
    let pinchZoomEnabled: Bool
    let hapticsEnabled: Bool
    /// Another view on top is using the keyboard.
    let isKeyboardLent: Bool
    @Binding var activeModifiers: BeamModifiers
    @Binding var showSoftKeyboard: Bool
    @Binding var zoomLevel: CGFloat

    public func makeUIView(context: Context) -> RemoteInputSurfaceView {
        let view = RemoteInputSurfaceView()
        // SwiftUI may be updating its views right now and must not be changed until it is done.
        view.onModifiersConsumed = {
            DispatchQueue.main.async { activeModifiers = [] }
        }
        view.onZoomChanged = { scale in
            DispatchQueue.main.async { zoomLevel = scale }
        }
        view.onSoftKeyboardDismissed = {
            DispatchQueue.main.async { showSoftKeyboard = false }
        }
        updateUIView(view, context: context)
        return view
    }

    public func updateUIView(_ uiView: RemoteInputSurfaceView, context: Context) {
        uiView.attach(to: session)
        uiView.inputMode = inputMode
        uiView.naturalScrolling = naturalScrolling
        uiView.trackpadSensitivity = trackpadSensitivity
        uiView.isPinchZoomEnabled = pinchZoomEnabled
        uiView.hapticsEnabled = hapticsEnabled
        uiView.stickyModifiers = activeModifiers
        uiView.isKeyboardLent = isKeyboardLent
        uiView.setSoftKeyboardVisible(showSoftKeyboard)
    }
}

/// A place on the Mac's display, from 0 to 1 in both directions.
struct MacPoint {
    let x: Float
    let y: Float

    /// Wherever the Mac's pointer is.
    static let pointer = MacPoint(x: -1, y: -1)
}

/// Lies over the picture. What each kind of input does is in `RemoteFingers.swift`, `RemoteMouse.swift`,
/// `RemoteHardwareKeyboard.swift` and `RemoteSoftKeyboard.swift`.
public final class RemoteInputSurfaceView: UIView, UIGestureRecognizerDelegate {
    weak var session: ClientSession?
    var onModifiersConsumed: (() -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?
    var onSoftKeyboardDismissed: (() -> Void)?

    var inputMode: InputControlMode = .directTouch {
        didSet { if inputMode != oldValue { clickResolver.reset() } }
    }
    var naturalScrolling = true
    var trackpadSensitivity = 1.4
    var hapticsEnabled = true
    var isPinchZoomEnabled: Bool {
        get { pinch.isEnabled }
        set {
            guard newValue != pinch.isEnabled else { return }
            pinch.isEnabled = newValue
            if !newValue { resetZoom() }
        }
    }
    /// Those of the buttons ⌘⌥⌃⇧ on the screen.
    var stickyModifiers: BeamModifiers = []
    var isKeyboardLent = false {
        didSet {
            guard oldValue, !isKeyboardLent else { return }
            // By then the view that used the keyboard is gone.
            DispatchQueue.main.async { [weak self] in self?.takeKeyboard() }
        }
    }

    var clickResolver = MultiClickResolver()
    /// Until then a flicked scroll is still running out on the Mac.
    var momentumEndsAt: TimeInterval = 0
    let pinch = UIPinchGestureRecognizer()
    var fingers = FingerState()
    var mouseButtons = MouseButtons()

    var shortcutDeduplicator = KeyboardShortcutDeduplicator()
    var languageKeyTap = LoneKeyTap(macKeyCode: KeyCodeMap.macKeyRightCommand)
    var keyKeepAliveTimer: Timer?
    lazy var codingPriorityKeyCommands: [UIKeyCommand] = buildCodingKeyCommands()

    var imeProcessor = SoftKeyboardIMEProcessor()
    let imeTextField = BeamIMETextField(frame: CGRect(x: -100, y: -100, width: 10, height: 10))
    let imeSentinel = SoftKeyboardIMEProcessor.sentinel
    var isResettingIMEField = false
    var isApplyingIMEAction = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        setupIMEProxy()
        addFingerGestures()
        addMouseGestures()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        keyKeepAliveTimer?.invalidate()
    }

    func attach(to session: ClientSession) {
        self.session = session
        session.onBeforeNonTextInput = { [weak self] in
            self?.commitAndResetIME()
        }
        session.onResetLocalInputState = { [weak self] in
            self?.resetLocalInputState()
        }
    }

    /// The Mac has let go of everything, so nothing may be sent any more as if it were still held.
    private func resetLocalInputState() {
        stopKeyKeepAliveTimer()
        shortcutDeduplicator = KeyboardShortcutDeduplicator()
        languageKeyTap = LoneKeyTap(macKeyCode: KeyCodeMap.macKeyRightCommand)
        clickResolver.reset()
        momentumEndsAt = 0
        fingers = FingerState()
    }

    // MARK: - Events from iPadOS

    public override var canBecomeFirstResponder: Bool { true }

    public override var keyCommands: [UIKeyCommand]? { codingPriorityKeyCommands }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        languageKeyTap.somethingElseHappened()
        if mouseChanged(touches, buttons: event?.buttonMask ?? .primary) {
            // The Mac stops its page on a click by itself.
            momentumEndsAt = 0
        } else {
            fingersBegan(touches, with: event)
        }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        mouseChanged(touches, buttons: event?.buttonMask ?? .primary)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        mouseChanged(touches, buttons: [])
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        mouseChanged(touches, buttons: [])
    }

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

    /// Two fingers may enlarge the picture and move it at the same time.
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (gestureRecognizer is UIPinchGestureRecognizer && other is UIPanGestureRecognizer)
            || (gestureRecognizer is UIPanGestureRecognizer && other is UIPinchGestureRecognizer)
    }

    // MARK: - Used by every kind of input

    func takeKeyboard() {
        if !isKeyboardLent, !imeTextField.isFirstResponder { becomeFirstResponder() }
    }

    /// The buttons ⌘⌥⌃⇧ on the screen are good for one key.
    func useUpStickyModifiers() {
        guard !stickyModifiers.isEmpty else { return }
        stickyModifiers = []
        onModifiersConsumed?()
    }

    func macPoint(for location: CGPoint) -> MacPoint? {
        session?.transformState.normalizedMacPoint(from: location, in: bounds).map { MacPoint(x: Float($0.x), y: Float($0.y)) }
    }

    /// How far the Mac scrolls for one point of movement when nothing has to stay under a finger.
    static let freeScrollGain: CGFloat = 2.2

    /// - Parameter anchor: where on the Mac, or nil for where its pointer is.
    func scrollMac(dx: CGFloat, dy: CGFloat, gain: CGFloat, at anchor: MacPoint?) {
        languageKeyTap.somethingElseHappened()
        let gain = naturalScrolling ? gain : -gain, point = anchor ?? .pointer
        session?.sendInput(.scroll(dx: Float(dx * gain), dy: Float(dy * gain), isPrecise: true, x: point.x, y: point.y))
    }

    func letScrollRunOut(velocity: CGPoint, gain: CGFloat) {
        let gain = naturalScrolling ? gain : -gain
        let vx = velocity.x * gain, vy = velocity.y * gain
        guard let momentum = ScrollMomentum(vx: Double(vx), vy: Double(vy)) else { return }
        momentumEndsAt = ProcessInfo.processInfo.systemUptime + momentum.remainingTime
        session?.sendInput(.scrollEnd(vx: Float(vx), vy: Float(vy)))
    }

    private func resetZoom() {
        session?.transformState.resetZoom()
        session?.metalRenderer?.requestRedraw()
        onZoomChanged?(1)
    }
}
