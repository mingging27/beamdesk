import Foundation
import ApplicationServices
import AppKit
import BeamCore

/// Where `HostServer` sends the iPad's input. Tests plug in a recorder so they never move the real pointer or type.
public protocol RemoteInputInjecting: AnyObject, Sendable {
    /// Called with a text for the person when the Mac's settings keep something from working.
    var onProblem: (@Sendable (String) -> Void)? { get set }

    func updateDisplay(displayID: UInt32)
    func handle(_ event: InputEvent)
    /// What a packet to the Mac and its answer take right now.
    func roundTripMeasured(_ roundTrip: TimeInterval)
    /// Inserts `text` in one piece at the cursor and then presses Return if asked to. Returns what went wrong, or `nil`.
    /// A repeated `id` is the same request again, whose answer got lost.
    @MainActor
    func paste(id: UUID, text: String, pressReturn: Bool) async -> String?
    /// Releases every held mouse button and key. They are up when this returns.
    func releaseAllAndReset()
}

/// Moves the Mac's pointer, clicks, scrolls and types for the iPad.
///
/// Everything happens on one queue. So macOS gets the events in the order in which the iPad sent them, and whatever
/// follows a shortcut waits until the shortcut has been pressed.
public final class InputInjector: RemoteInputInjecting, @unchecked Sendable {
    public var onProblem: (@Sendable (String) -> Void)?

    private let queue = DispatchQueue(label: "com.beamdesk.host.input", qos: .userInteractive)
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let hotKeySettings: () -> [String: Any]
    private let windows: any WindowLookup
    private let post: (CGEvent) -> Void
    @MainActor private lazy var textPaster = TextPaster(pasteboard: SystemPasteboard()) { [weak self] macKeyCode, modifiers in
        guard let self else { return }
        self.queue.async { self.press(SystemHotKey(macKeyCode: macKeyCode, modifiers: modifiers)) }
    }

    // Only touched on `queue` from here on.
    private var heldInputs = PressedInputTracker()
    /// Of the latest click with each button. macOS expects the same number when the button comes up.
    private var clickCounts: [UInt8: Int64] = [:]
    /// When each button last went down or came up.
    private var buttonChangedAt: [UInt8: TimeInterval] = [:]
    private let closedWindowFilter = ClosedWindowFilter()
    /// Held on the iPad, but not on the Mac.
    private var ignoredButtons: Set<UInt8> = []
    private var roundTrip: TimeInterval = 0
    private var keyRepeat = MacKeyRepeatController()
    private var repeatTimer: DispatchSourceTimer?
    private var displayBounds = CGDisplayBounds(CGMainDisplayID())
    private var lastPointerPosition = CGEvent(source: nil)?.location ?? .zero
    private var lastMouseSeq: UInt32 = 0
    private var scrollRemainder = PixelRemainder()
    private var momentum: ScrollMomentum?
    private var momentumTimer: DispatchSourceTimer?

    public convenience init() {
        self.init(
            hotKeySettings: { UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys") ?? [:] },
            windows: SystemWindows(),
            post: { $0.post(tap: .cghidEventTap) }
        )
    }

    init(hotKeySettings: @escaping () -> [String: Any], windows: any WindowLookup, post: @escaping (CGEvent) -> Void) {
        self.hotKeySettings = hotKeySettings
        self.windows = windows
        self.post = post
    }

    deinit {
        releaseEverything()
    }

    public func updateDisplay(displayID: UInt32) {
        queue.async {
            let bounds = CGDisplayBounds(CGDirectDisplayID(displayID))
            if bounds.width > 0, bounds.height > 0 { self.displayBounds = bounds }
        }
    }

    public func handle(_ event: InputEvent) {
        queue.async { self.inject(event) }
    }

    public func roundTripMeasured(_ roundTrip: TimeInterval) {
        queue.async { self.roundTrip = roundTrip }
    }

    @MainActor
    public func paste(id: UUID, text: String, pressReturn: Bool) async -> String? {
        guard AXIsProcessTrusted() else { return "맥에서 BeamDesk의 '손쉬운 사용' 권한이 꺼져 있어 글을 넣을 수 없습니다." }
        queue.async { self.stopMomentum() }
        return await textPaster.paste(id: id, text: text, pressReturn: pressReturn)
    }

    public func releaseAllAndReset() {
        queue.sync { releaseEverything() }
    }

    private func releaseEverything() {
        stopRepeatTimer()
        stopMomentum()
        lastMouseSeq = 0
        closedWindowFilter.reset()
        ignoredButtons.removeAll()

        _ = keyRepeat.releaseAll()
        for event in heldInputs.drainReleaseEvents() {
            switch event {
            case let .mouseUp(button, _, _): postMouseUp(button, at: pointerPosition)
            case let .keyUp(macKeyCode): postKey(macKeyCode, modifiers: [], isDown: false)
            default: break
            }
        }
    }

    private func inject(_ event: InputEvent) {
        switch event {
        case .scroll, .scrollEnd, .mouseDown, .keyDown, .unicodeText, .systemShortcut:
            stopMomentum()
        case .mouseMove, .mouseMoveDelta, .mouseUp, .keyUp, .keyHoldKeepAlive:
            break
        }
        switch event {
        case let .mouseMove(x, y, seq):
            movePointer(to: position(x, y), seq: seq)
        case let .mouseMoveDelta(dx, dy, seq):
            movePointer(byX: dx, y: dy, seq: seq)
        case let .mouseDown(button, x, y, clickCount):
            mouseDown(button, at: position(x, y), clickCount: Int64(max(1, clickCount)))
        case let .mouseUp(button, x, y):
            mouseUp(button, at: position(x, y))
        case let .scroll(dx, dy, isPrecise, x, y):
            if x >= 0, y >= 0 { movePointerForScroll(to: position(x, y)) }
            postScroll(dx: Double(dx), dy: Double(dy), units: isPrecise ? .pixel : .line)
        case let .scrollEnd(vx, vy):
            startMomentum(vx: Double(vx), vy: Double(vy))
        case let .keyDown(macKeyCode, modifiers):
            keyDown(macKeyCode, modifiers: modifiers)
        case let .keyUp(macKeyCode):
            keyUp(macKeyCode)
        case let .keyHoldKeepAlive(macKeyCode):
            keepHolding(macKeyCode)
        case let .unicodeText(text):
            type(text)
        case let .systemShortcut(action):
            press(action)
        }
    }

    // MARK: - Pointer

    private var pointerPosition: CGPoint {
        CGEvent(source: nil)?.location ?? lastPointerPosition
    }

    /// `x` and `y` go from 0 to 1 across the display. Negative ones mean wherever the pointer is.
    private func position(_ x: Float, _ y: Float) -> CGPoint {
        guard x >= 0, y >= 0 else { return pointerPosition }
        return CGPoint(
            x: displayBounds.minX + CGFloat(min(1, x)) * displayBounds.width,
            y: displayBounds.minY + CGFloat(min(1, y)) * displayBounds.height
        )
    }

    /// Movements travel over UDP, so an old one may arrive after a newer one.
    private func isNewest(_ seq: UInt32) -> Bool {
        if seq != 0 && lastMouseSeq != 0 && seq <= lastMouseSeq && (lastMouseSeq - seq) < 10_000 { return false }
        lastMouseSeq = seq
        return true
    }

    private func movePointer(to point: CGPoint, seq: UInt32) {
        guard isNewest(seq) else { return }
        postPointerEvent(makeMovement(to: point))
    }

    private func movePointer(byX dx: Float, y dy: Float, seq: UInt32) {
        guard isNewest(seq) else { return }
        // More than any display is wide. macOS takes the distance as a whole number.
        let dx = max(-10_000, min(10_000, dx)), dy = max(-10_000, min(10_000, dy))
        let current = pointerPosition
        let movement = makeMovement(to: CGPoint(
            x: max(displayBounds.minX, min(displayBounds.maxX - 1, current.x + CGFloat(dx))),
            y: max(displayBounds.minY, min(displayBounds.maxY - 1, current.y + CGFloat(dy)))
        ))
        movement?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        movement?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        postPointerEvent(movement)
    }

    /// macOS calls it a drag when a button is down.
    private func makeMovement(to point: CGPoint) -> CGEvent? {
        lastPointerPosition = point
        let (type, button): (CGEventType, CGMouseButton) = heldInputs.isMouseButtonHeld(0) ? (.leftMouseDragged, .left)
            : heldInputs.isMouseButtonHeld(1) ? (.rightMouseDragged, .right)
            : (.mouseMoved, .left)
        return CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    }

    /// A game looks once per frame whether a button is down. A press and its release arrive together after a stall or from
    /// the tap of a finger, and it would never see such a click.
    private func waitForOneFrame(sinceLastChangeOf button: UInt8) {
        let earliest = (buttonChangedAt[button] ?? 0) + 0.02
        let now = ProcessInfo.processInfo.systemUptime
        if now < earliest { Thread.sleep(forTimeInterval: earliest - now) }
        buttonChangedAt[button] = max(now, earliest)
    }

    private func mouseDown(_ button: UInt8, at point: CGPoint, clickCount: Int64) {
        waitForOneFrame(sinceLastChangeOf: button)
        // Only now, because the window may close while this waits.
        let isForClosedWindow = closedWindowFilter.ignores(button, at: point, at: ProcessInfo.processInfo.systemUptime, roundTrip: roundTrip) {
            windows.isWindow($0, at: point)
        }
        guard !isForClosedWindow else {
            ignoredButtons.insert(button)
            return
        }
        heldInputs.recordMouseDown(button: button)
        clickCounts[button] = clickCount
        lastPointerPosition = point
        let (type, cgButton): (CGEventType, CGMouseButton) = switch button {
        case 1: (.rightMouseDown, .right)
        case 2: (.otherMouseDown, .center)
        default: (.leftMouseDown, .left)
        }
        let event = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        event?.setIntegerValueField(.mouseEventClickState, value: clickCount)
        postPointerEvent(event)

        let click = closedWindowFilter.pressed(button, at: point)
        windows.findWindow(at: point) { [closedWindowFilter] in closedWindowFilter.click(click, wentTo: $0) }
    }

    private func mouseUp(_ button: UInt8, at point: CGPoint) {
        guard ignoredButtons.remove(button) == nil else { return }
        waitForOneFrame(sinceLastChangeOf: button)
        heldInputs.recordMouseUp(button: button)
        lastPointerPosition = point
        postMouseUp(button, at: point)
        closedWindowFilter.released(button, at: point, at: ProcessInfo.processInfo.systemUptime)
    }

    private func postMouseUp(_ button: UInt8, at point: CGPoint) {
        let (type, cgButton): (CGEventType, CGMouseButton) = switch button {
        case 1: (.rightMouseUp, .right)
        case 2: (.otherMouseUp, .center)
        default: (.leftMouseUp, .left)
        }
        let event = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        event?.setIntegerValueField(.mouseEventClickState, value: clickCounts[button] ?? 1)
        postPointerEvent(event)
    }

    /// With the modifiers that are held now, for a ⌘-click. By itself macOS would take those of the latest event.
    private func postPointerEvent(_ event: CGEvent?) {
        guard let event else { return }
        event.flags.subtract(Self.flags(for: [.shift, .control, .option, .command, .function]))
        event.flags.formUnion(Self.flags(for: heldInputs.heldModifiers))
        post(event)
    }

    // MARK: - Scrolling

    /// macOS scrolls whatever is under the pointer, so with direct touch the pointer has to be under the fingers.
    private func movePointerForScroll(to point: CGPoint) {
        guard !heldInputs.isMouseButtonHeld(0), !heldInputs.isMouseButtonHeld(1) else { return }
        let current = pointerPosition
        lastPointerPosition = point
        guard hypot(current.x - point.x, current.y - point.y) >= 2 else { return }
        postPointerEvent(CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
    }

    private func postScroll(dx: Double, dy: Double, units: CGScrollEventUnit) {
        let whole = scrollRemainder.take(dx: dx, dy: dy)
        guard whole.dx != 0 || whole.dy != 0 else { return }
        postPointerEvent(CGEvent(scrollWheelEvent2Source: eventSource, units: units, wheelCount: 2, wheel1: whole.dy, wheel2: whole.dx, wheel3: 0))
    }

    private func startMomentum(vx: Double, vy: Double) {
        guard let started = ScrollMomentum(vx: vx, vy: vy) else { return }
        momentum = started
        let interval = 0.008
        momentumTimer = makeTimer(every: interval, leeway: .milliseconds(1)) { injector in
            if let step = injector.momentum?.advance(by: interval) {
                injector.postScroll(dx: step.dx, dy: step.dy, units: .pixel)
            } else {
                injector.stopMomentum()
            }
        }
    }

    private func stopMomentum() {
        momentum = nil
        momentumTimer?.cancel()
        momentumTimer = nil
    }

    // MARK: - Keyboard

    private func keyDown(_ macKeyCode: UInt16, modifiers: BeamModifiers) {
        heldInputs.recordKeyDown(macKeyCode: macKeyCode)
        keyRepeat.onKeyDown(macKeyCode: macKeyCode, now: ProcessInfo.processInfo.systemUptime)
        if repeatTimer == nil {
            repeatTimer = makeTimer(every: 0.015, leeway: .milliseconds(2)) { $0.repeatHeldKeys() }
        }
        postKey(macKeyCode, modifiers: modifiers.union(KeyCodeMap.modifier(of: macKeyCode) ?? []), isDown: true)
    }

    private func keyUp(_ macKeyCode: UInt16) {
        keyRepeat.onKeyUp(macKeyCode: macKeyCode)
        if !keyRepeat.hasHeldKeys { stopRepeatTimer() }
        heldInputs.recordKeyUp(macKeyCode: macKeyCode)
        postKey(macKeyCode, modifiers: heldInputs.heldModifiers, isDown: false)
    }

    /// While the connection stalls all keys are let go. A modifier is needed again afterwards, for a ⌘-click. Any other key
    /// would do its work a second time.
    private func keepHolding(_ macKeyCode: UInt16) {
        let isHeld = keyRepeat.onKeepAlive(macKeyCode: macKeyCode, now: ProcessInfo.processInfo.systemUptime)
        if !isHeld, KeyCodeMap.modifier(of: macKeyCode) != nil { keyDown(macKeyCode, modifiers: heldInputs.heldModifiers) }
    }

    private func repeatHeldKeys() {
        for action in keyRepeat.tick(now: ProcessInfo.processInfo.systemUptime) {
            switch action {
            case let .repeatKeyDown(macKeyCode):
                postKey(macKeyCode, modifiers: heldInputs.heldModifiers, isDown: true, isRepeat: true)
            case let .releaseKey(macKeyCode):
                heldInputs.recordKeyUp(macKeyCode: macKeyCode)
                postKey(macKeyCode, modifiers: heldInputs.heldModifiers, isDown: false)
            }
        }
        if !keyRepeat.hasHeldKeys { stopRepeatTimer() }
    }

    private func stopRepeatTimer() {
        repeatTimer?.cancel()
        repeatTimer = nil
    }

    private func postKey(_ macKeyCode: UInt16, modifiers: BeamModifiers, isDown: Bool, isRepeat: Bool = false) {
        guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(macKeyCode), keyDown: isDown) else { return }
        var flags = Self.flags(for: modifiers)
        // Not when the key comes up, because macOS keeps the flags of the latest event.
        if isDown, KeyCodeMap.isFunctionKey(macKeyCode) { flags.insert(.maskSecondaryFn) }
        if isDown, KeyCodeMap.isArrowKey(macKeyCode) { flags.insert(.maskNumericPad) }
        event.flags = flags
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        post(event)
    }

    /// Types text that the iPad has already put together, such as Hangul or emoji from its on-screen keyboard.
    private func type(_ text: String) {
        // macOS takes about 20 UTF-16 units in one event.
        for chunk in TypedTextChunks.split(text, maxUTF16Units: 16) {
            let units = Array(chunk.utf16)
            for isDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: isDown) else { continue }
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.flags = []
                post(event)
            }
        }
    }

    private func press(_ action: SystemShortcutAction) {
        if let hotKey = SystemHotKey.find(for: action, in: hotKeySettings()) {
            press(hotKey)
        } else {
            onProblem?(action.turnedOffMessage)
        }
    }

    /// Presses a shortcut like a person does. macOS 26 takes a switched input source back when the key and its modifier
    /// come up at the same moment, so the key is held for a moment and the modifiers a little longer.
    private func press(_ hotKey: SystemHotKey) {
        for stroke in hotKey.strokes {
            postKey(stroke.macKeyCode, modifiers: stroke.modifiers, isDown: stroke.isDown)
            if stroke.macKeyCode == hotKey.macKeyCode { Thread.sleep(forTimeInterval: 0.02) }
        }
    }

    private static func flags(for modifiers: BeamModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    private func makeTimer(every interval: TimeInterval, leeway: DispatchTimeInterval, _ handler: @escaping (InputInjector) -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            if let self { handler(self) }
        }
        timer.resume()
        return timer
    }
}

private extension SystemShortcutAction {
    var turnedOffMessage: String {
        let place = "맥의 시스템 설정 → 키보드 → 키보드 단축키"
        switch self {
        case .switchInputSource: return "맥의 한영 전환 단축키가 꺼져 있습니다. \(place) → 입력 소스에서 '이전 입력 소스 선택'을 켜 주세요."
        case .missionControl, .spaceLeft, .spaceRight: return "맥에서 이 단축키가 꺼져 있습니다. \(place) → Mission Control에서 켜 주세요."
        case .spotlight: return "맥에서 이 단축키가 꺼져 있습니다. \(place) → Spotlight에서 켜 주세요."
        }
    }
}
