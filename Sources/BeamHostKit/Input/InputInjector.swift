import Foundation
import ApplicationServices
import AppKit
import BeamCore

/// Where `HostServer` sends the iPad's input. Tests plug in a recorder so they never move the real pointer or type.
public protocol RemoteInputInjecting: AnyObject, Sendable {
    func updateDisplay(displayID: UInt32)
    func handle(_ event: InputEvent)
    /// Inserts `text` in one piece at the cursor and then presses Return if asked to. Returns what went wrong, or `nil`.
    /// A repeated `id` is the same request again, whose answer got lost.
    @MainActor
    func paste(id: UUID, text: String, pressReturn: Bool) async -> String?
    /// Releases every held mouse button and key.
    func releaseAllAndReset()
}

/// Low-latency macOS CGEvent input injector supporting:
/// - Multi-monitor coordinate mapping & ordered drag/scroll/modifiers
/// - Mac-side hardware key repeat with 0.3s keepalive dead-man cutoff (`MacKeyRepeatController`)
/// - Complete pressed button/key tracking (`PressedInputTracker`) releasing all real mouse/key states on disconnect or backgrounding
/// - Korean Hangul Unicode text input and macOS Space/Mission Control shortcuts
public final class InputInjector: RemoteInputInjecting, @unchecked Sendable {
    private let lock = NSLock()
    private let repeatQueue = DispatchQueue(label: "com.beamdesk.host.input.repeat", qos: .userInteractive)
    private let pressedTracker = PressedInputTracker()
    private let repeatController = MacKeyRepeatController(
        initialDelaySeconds: 0.40,
        repeatIntervalSeconds: 0.035,
        keepAliveTimeoutSeconds: 0.30
    )

    private var activeDisplayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var lastMouseSeq: UInt32 = 0
    private var lastCursorPosition: CGPoint = .zero
    private var repeatTimer: DispatchSourceTimer?
    private var scrollRemainder = PixelRemainder()
    private var momentum: ScrollMomentum?
    private var momentumTimer: DispatchSourceTimer?
    private let eventSource: CGEventSource?
    @MainActor private lazy var textPaster = TextPaster(pasteboard: SystemPasteboard()) { [weak self] macKeyCode, modifiers in
        self?.postKeyCombo(keyCode: CGKeyCode(macKeyCode), flags: self?.cgEventFlags(from: modifiers) ?? [])
    }

    public init() {
        self.eventSource = CGEventSource(stateID: .hidSystemState)
        if let loc = CGEvent(source: nil)?.location {
            self.lastCursorPosition = loc
        }
    }

    deinit {
        releaseAllAndReset()
    }

    public func updateDisplay(displayID: UInt32) {
        let bounds = CGDisplayBounds(CGDirectDisplayID(displayID))
        guard bounds.width > 0 && bounds.height > 0 else { return }
        lock.withLock {
            activeDisplayBounds = bounds
        }
    }

    /// Releases EVERY currently held mouse button and keyboard key via real `CGEvent`s, stops key repeat immediately,
    /// and resets sequence state. Call on client disconnect, app backgrounding, or session reset.
    public func releaseAllAndReset() {
        stopRepeatTimer()
        stopMomentum()
        let repeatReleases = repeatController.releaseAll()
        let trackerReleases = pressedTracker.drainReleaseEvents()
        let currentPos = lock.withLock { () -> CGPoint in
            lastMouseSeq = 0
            return CGEvent(source: nil)?.location ?? lastCursorPosition
        }

        var releasedKeyCodes: Set<UInt16> = []
        for event in trackerReleases {
            switch event {
            case let .mouseUp(button, _, _):
                postMouseUpEvent(button: button, at: currentPos)
            case let .keyUp(code, mods):
                if releasedKeyCodes.insert(code).inserted {
                    postKeyEvent(macKeyCode: code, modifiers: mods, isDown: false, isAutoRepeat: false)
                }
            default:
                break
            }
        }
        for action in repeatReleases {
            if case let .releaseKey(code, mods) = action, releasedKeyCodes.insert(code).inserted {
                postKeyEvent(macKeyCode: code, modifiers: mods, isDown: false, isAutoRepeat: false)
            }
        }
    }

    public func handle(_ event: InputEvent) {
        switch event {
        case .scroll, .scrollEnd, .mouseDown, .keyDown, .unicodeText, .systemShortcut:
            stopMomentum()
        case .mouseMove, .mouseMoveDelta, .mouseUp, .keyUp, .keyHoldKeepAlive:
            break
        }
        switch event {
        case let .mouseMove(x, y, seq):
            handleMouseMove(normX: x, normY: y, seq: seq)
        case let .mouseMoveDelta(dx, dy, seq):
            handleMouseMoveDelta(dx: dx, dy: dy, seq: seq)
        case let .mouseDown(button, x, y, clickCount):
            handleMouseDown(button: button, normX: x, normY: y, clickCount: Int64(max(1, clickCount)))
        case let .mouseUp(button, x, y):
            handleMouseUp(button: button, normX: x, normY: y)
        case let .scroll(dx, dy, isPrecise, x, y):
            if x >= 0, y >= 0 { movePointerForScroll(to: mapNormalizedPoint(normX: x, normY: y)) }
            postScroll(dx: Double(dx), dy: Double(dy), units: isPrecise ? .pixel : .line)
        case let .scrollEnd(vx, vy):
            startMomentum(vx: Double(vx), vy: Double(vy))
        case let .keyDown(macKeyCode, modifiers):
            handleKeyDown(macKeyCode: macKeyCode, modifiers: modifiers)
        case let .keyUp(macKeyCode, modifiers):
            handleKeyUp(macKeyCode: macKeyCode, modifiers: modifiers)
        case let .keyHoldKeepAlive(macKeyCode, modifiers):
            repeatController.onKeepAlive(macKeyCode: macKeyCode, modifiers: modifiers, now: ProcessInfo.processInfo.systemUptime)
        case let .unicodeText(text):
            handleUnicodeText(text)
        case let .systemShortcut(action):
            handleSystemShortcut(action)
        }
    }

    @MainActor
    public func paste(id: UUID, text: String, pressReturn: Bool) async -> String? {
        guard AXIsProcessTrusted() else { return "맥에서 BeamDesk의 '손쉬운 사용' 권한이 꺼져 있어 글을 넣을 수 없습니다." }
        stopMomentum()
        return await textPaster.paste(id: id, text: text, pressReturn: pressReturn)
    }

    private func mapNormalizedPoint(normX: Float, normY: Float) -> CGPoint {
        let bounds = lock.withLock { activeDisplayBounds }
        let clampedX = CGFloat(max(0, min(1, normX)))
        let clampedY = CGFloat(max(0, min(1, normY)))
        return CGPoint(
            x: bounds.origin.x + clampedX * bounds.width,
            y: bounds.origin.y + clampedY * bounds.height
        )
    }

    private func acceptSeq(_ seq: UInt32) -> Bool {
        lock.withLock {
            if seq != 0 && lastMouseSeq != 0 && seq <= lastMouseSeq && (lastMouseSeq - seq) < 10_000 {
                return false
            }
            lastMouseSeq = seq
            return true
        }
    }

    private func handleMouseMove(normX: Float, normY: Float, seq: UInt32) {
        guard acceptSeq(seq) else { return }
        let point = mapNormalizedPoint(normX: normX, normY: normY)
        lock.withLock {
            lastCursorPosition = point
        }
        let leftDrag = pressedTracker.isMouseButtonHeld(0)
        let rightDrag = pressedTracker.isMouseButtonHeld(1)

        let eventType: CGEventType
        let mouseButton: CGMouseButton
        if leftDrag {
            eventType = .leftMouseDragged
            mouseButton = .left
        } else if rightDrag {
            eventType = .rightMouseDragged
            mouseButton = .right
        } else {
            eventType = .mouseMoved
            mouseButton = .left
        }

        if let cgEvent = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: point, mouseButton: mouseButton) {
            cgEvent.post(tap: .cghidEventTap)
        }
    }

    private func handleMouseMoveDelta(dx: Float, dy: Float, seq: UInt32) {
        guard acceptSeq(seq) else { return }
        let point = lock.withLock { () -> CGPoint in
            let current = CGEvent(source: nil)?.location ?? lastCursorPosition
            let bounds = activeDisplayBounds
            let nextX = max(bounds.minX, min(bounds.maxX - 1, current.x + CGFloat(dx)))
            let nextY = max(bounds.minY, min(bounds.maxY - 1, current.y + CGFloat(dy)))
            let next = CGPoint(x: nextX, y: nextY)
            lastCursorPosition = next
            return next
        }
        let leftDrag = pressedTracker.isMouseButtonHeld(0)
        let rightDrag = pressedTracker.isMouseButtonHeld(1)

        let eventType: CGEventType = leftDrag ? .leftMouseDragged : (rightDrag ? .rightMouseDragged : .mouseMoved)
        let mouseButton: CGMouseButton = rightDrag ? .right : .left
        if let cgEvent = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: point, mouseButton: mouseButton) {
            cgEvent.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            cgEvent.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            cgEvent.post(tap: .cghidEventTap)
        }
    }

    private func handleMouseDown(button: UInt8, normX: Float, normY: Float, clickCount: Int64) {
        let point: CGPoint
        if normX < 0 || normY < 0 {
            point = lock.withLock { CGEvent(source: nil)?.location ?? lastCursorPosition }
        } else {
            point = mapNormalizedPoint(normX: normX, normY: normY)
        }

        let (eventType, cgButton): (CGEventType, CGMouseButton) = {
            switch button {
            case 1: return (.rightMouseDown, .right)
            case 2: return (.otherMouseDown, .center)
            default: return (.leftMouseDown, .left)
            }
        }()

        pressedTracker.recordMouseDown(button: button)
        lock.withLock {
            lastCursorPosition = point
        }

        if let cgEvent = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgButton) {
            cgEvent.setIntegerValueField(.mouseEventClickState, value: clickCount)
            cgEvent.post(tap: .cghidEventTap)
        }
    }

    private func handleMouseUp(button: UInt8, normX: Float, normY: Float) {
        let point: CGPoint
        if normX < 0 || normY < 0 {
            point = lock.withLock { CGEvent(source: nil)?.location ?? lastCursorPosition }
        } else {
            point = mapNormalizedPoint(normX: normX, normY: normY)
        }

        pressedTracker.recordMouseUp(button: button)
        lock.withLock {
            lastCursorPosition = point
        }

        postMouseUpEvent(button: button, at: point)
    }

    private func postMouseUpEvent(button: UInt8, at point: CGPoint) {
        let (eventType, cgButton): (CGEventType, CGMouseButton) = {
            switch button {
            case 1: return (.rightMouseUp, .right)
            case 2: return (.otherMouseUp, .center)
            default: return (.leftMouseUp, .left)
            }
        }()
        if let cgEvent = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgButton) {
            cgEvent.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Scrolling

    /// macOS scrolls whatever is under the pointer, so with direct touch the pointer has to be under the fingers.
    private func movePointerForScroll(to point: CGPoint) {
        guard !pressedTracker.isMouseButtonHeld(0), !pressedTracker.isMouseButtonHeld(1) else { return }
        let isThere = lock.withLock { () -> Bool in
            let current = CGEvent(source: nil)?.location ?? lastCursorPosition
            lastCursorPosition = point
            return hypot(current.x - point.x, current.y - point.y) < 2
        }
        guard !isThere else { return }
        CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    private func postScroll(dx: Double, dy: Double, units: CGScrollEventUnit) {
        let whole = lock.withLock { scrollRemainder.take(dx: dx, dy: dy) }
        guard whole.dx != 0 || whole.dy != 0 else { return }
        CGEvent(scrollWheelEvent2Source: eventSource, units: units, wheelCount: 2, wheel1: whole.dy, wheel2: whole.dx, wheel3: 0)?
            .post(tap: .cghidEventTap)
    }

    private func startMomentum(vx: Double, vy: Double) {
        guard let started = ScrollMomentum(vx: vx, vy: vy) else { return }
        let interval = 0.008
        let timer = DispatchSource.makeTimerSource(queue: repeatQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if let step = self.lock.withLock({ self.momentum?.advance(by: interval) }) {
                self.postScroll(dx: step.dx, dy: step.dy, units: .pixel)
            } else {
                self.stopMomentum()
            }
        }
        lock.withLock {
            momentum = started
            momentumTimer = timer
        }
        timer.resume()
    }

    private func stopMomentum() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            defer {
                momentum = nil
                momentumTimer = nil
            }
            return momentumTimer
        }
        timer?.cancel()
    }

    private func handleKeyDown(macKeyCode: UInt16, modifiers: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        pressedTracker.recordKeyDown(macKeyCode: macKeyCode, modifiers: modifiers)
        repeatController.onKeyDown(macKeyCode: macKeyCode, modifiers: modifiers, now: now)
        ensureRepeatTimerRunning()
        postKeyEvent(macKeyCode: macKeyCode, modifiers: modifiers, isDown: true, isAutoRepeat: false)
    }

    private func handleKeyUp(macKeyCode: UInt16, modifiers: UInt32) {
        pressedTracker.recordKeyUp(macKeyCode: macKeyCode)
        repeatController.onKeyUp(macKeyCode: macKeyCode)
        if !repeatController.hasHeldKeys {
            stopRepeatTimer()
        }
        postKeyEvent(macKeyCode: macKeyCode, modifiers: modifiers, isDown: false, isAutoRepeat: false)
    }

    private func postKeyEvent(macKeyCode: UInt16, modifiers: UInt32, isDown: Bool, isAutoRepeat: Bool) {
        guard let cgEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(macKeyCode), keyDown: isDown) else {
            return
        }
        cgEvent.flags = cgEventFlags(from: BeamModifiers(rawValue: modifiers))
        if isDown && isAutoRepeat {
            cgEvent.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        }
        cgEvent.post(tap: .cghidEventTap)
    }

    private func ensureRepeatTimerRunning() {
        lock.withLock {
            guard repeatTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: repeatQueue)
            timer.schedule(deadline: .now() + 0.015, repeating: 0.015, leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in
                self?.processRepeatTick()
            }
            repeatTimer = timer
            timer.resume()
        }
    }

    private func stopRepeatTimer() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            let prev = repeatTimer
            repeatTimer = nil
            return prev
        }
        timer?.cancel()
    }

    private func processRepeatTick() {
        let actions = repeatController.tick(now: ProcessInfo.processInfo.systemUptime)
        for action in actions {
            switch action {
            case let .repeatKeyDown(code, mods):
                postKeyEvent(macKeyCode: code, modifiers: mods, isDown: true, isAutoRepeat: true)
            case let .releaseKey(code, mods):
                pressedTracker.recordKeyUp(macKeyCode: code)
                postKeyEvent(macKeyCode: code, modifiers: mods, isDown: false, isAutoRepeat: false)
            }
        }
        if !repeatController.hasHeldKeys {
            stopRepeatTimer()
        }
    }

    /// Injects arbitrary composed Unicode strings (e.g., Korean Hangul / Emoji typed from iPad on-screen keyboard).
    private func handleUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        let utf16 = Array(text.utf16)
        // macOS keyboardSetUnicodeString handles up to ~20 UTF-16 code units cleanly per event; chunk safely.
        let chunkSize = 16
        var offset = 0
        while offset < utf16.count {
            let end = min(offset + chunkSize, utf16.count)
            var slice = Array(utf16[offset..<end])
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            offset = end
        }
    }

    private func handleSystemShortcut(_ action: SystemShortcutAction) {
        switch action {
        case .missionControl:
            postKeyCombo(keyCode: CGKeyCode(KeyCodeMap.macKeyUpArrow), flags: .maskControl)
        case .spaceLeft:
            postKeyCombo(keyCode: CGKeyCode(KeyCodeMap.macKeyLeftArrow), flags: .maskControl)
        case .spaceRight:
            postKeyCombo(keyCode: CGKeyCode(KeyCodeMap.macKeyRightArrow), flags: .maskControl)
        case .spotlight:
            postKeyCombo(keyCode: CGKeyCode(KeyCodeMap.macKeySpace), flags: .maskCommand)
        case .switchInputSource:
            // macOS standard Input Source switch (Ctrl + Space)
            postKeyCombo(keyCode: CGKeyCode(KeyCodeMap.macKeySpace), flags: .maskControl)
        }
    }

    private func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func cgEventFlags(from mods: BeamModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if mods.contains(.shift) { flags.insert(.maskShift) }
        if mods.contains(.control) { flags.insert(.maskControl) }
        if mods.contains(.option) { flags.insert(.maskAlternate) }
        if mods.contains(.command) { flags.insert(.maskCommand) }
        if mods.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        if mods.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }
}
