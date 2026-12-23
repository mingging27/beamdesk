import Foundation
import CoreGraphics
import AppKit
import BeamCore

/// Low-latency macOS CGEvent input injector supporting multi-monitor coordinate mapping,
/// drag/scroll/modifiers, Korean Unicode text input, and macOS Space/Mission Control shortcuts.
public final class InputInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var activeDisplayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var lastMouseSeq: UInt32 = 0
    private var isLeftDragging: Bool = false
    private var isRightDragging: Bool = false
    private var lastCursorPosition: CGPoint = .zero
    private let eventSource: CGEventSource?

    public init() {
        self.eventSource = CGEventSource(stateID: .hidSystemState)
        if let loc = CGEvent(source: nil)?.location {
            self.lastCursorPosition = loc
        }
    }

    public func updateDisplay(displayID: UInt32) {
        let bounds = CGDisplayBounds(CGDirectDisplayID(displayID))
        guard bounds.width > 0 && bounds.height > 0 else { return }
        lock.withLock {
            activeDisplayBounds = bounds
        }
    }

    public func resetSequence() {
        lock.withLock {
            lastMouseSeq = 0
            isLeftDragging = false
            isRightDragging = false
        }
    }

    public func handle(_ event: InputEvent) {
        switch event {
        case let .mouseMove(x, y, seq):
            handleMouseMove(normX: x, normY: y, seq: seq)
        case let .mouseMoveDelta(dx, dy, seq):
            handleMouseMoveDelta(dx: dx, dy: dy, seq: seq)
        case let .mouseDown(button, x, y, clickCount):
            handleMouseDown(button: button, normX: x, normY: y, clickCount: Int64(max(1, clickCount)))
        case let .mouseUp(button, x, y):
            handleMouseUp(button: button, normX: x, normY: y)
        case let .scroll(dx, dy, isPrecise):
            handleScroll(dx: dx, dy: dy, isPrecise: isPrecise)
        case let .keyDown(macKeyCode, modifiers):
            handleKey(macKeyCode: macKeyCode, modifiers: modifiers, isDown: true)
        case let .keyUp(macKeyCode, modifiers):
            handleKey(macKeyCode: macKeyCode, modifiers: modifiers, isDown: false)
        case let .unicodeText(text):
            handleUnicodeText(text)
        case let .magnify(delta):
            handleMagnify(delta: delta)
        case let .systemShortcut(action):
            handleSystemShortcut(action)
        }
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
        let (leftDrag, rightDrag) = lock.withLock {
            lastCursorPosition = point
            return (isLeftDragging, isRightDragging)
        }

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
        let (point, leftDrag, rightDrag) = lock.withLock { () -> (CGPoint, Bool, Bool) in
            let current = CGEvent(source: nil)?.location ?? lastCursorPosition
            let bounds = activeDisplayBounds
            let nextX = max(bounds.minX, min(bounds.maxX - 1, current.x + CGFloat(dx)))
            let nextY = max(bounds.minY, min(bounds.maxY - 1, current.y + CGFloat(dy)))
            let next = CGPoint(x: nextX, y: nextY)
            lastCursorPosition = next
            return (next, isLeftDragging, isRightDragging)
        }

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

        lock.withLock {
            lastCursorPosition = point
            if button == 0 { isLeftDragging = true }
            if button == 1 { isRightDragging = true }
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

        let (eventType, cgButton): (CGEventType, CGMouseButton) = {
            switch button {
            case 1: return (.rightMouseUp, .right)
            case 2: return (.otherMouseUp, .center)
            default: return (.leftMouseUp, .left)
            }
        }()

        lock.withLock {
            lastCursorPosition = point
            if button == 0 { isLeftDragging = false }
            if button == 1 { isRightDragging = false }
        }

        if let cgEvent = CGEvent(mouseEventSource: eventSource, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgButton) {
            cgEvent.post(tap: .cghidEventTap)
        }
    }

    private func handleScroll(dx: Float, dy: Float, isPrecise: Bool) {
        let units: CGScrollEventUnit = isPrecise ? .pixel : .line
        let wheel1 = Int32(dy.rounded())
        let wheel2 = Int32(dx.rounded())
        if let cgEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: units,
            wheelCount: 2,
            wheel1: wheel1,
            wheel2: wheel2,
            wheel3: 0
        ) {
            cgEvent.post(tap: .cghidEventTap)
        }
    }

    private func handleKey(macKeyCode: UInt16, modifiers: UInt32, isDown: Bool) {
        guard let cgEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(macKeyCode), keyDown: isDown) else {
            return
        }
        cgEvent.flags = cgEventFlags(from: BeamModifiers(rawValue: modifiers))
        cgEvent.post(tap: .cghidEventTap)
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

    private func handleMagnify(delta: Float) {
        // Map pinch zoom cleanly to Cmd + '=' or Cmd + '-'
        let keyCode: CGKeyCode = delta >= 0 ? 0x18 : 0x1B
        postKeyCombo(keyCode: keyCode, flags: .maskCommand)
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
        case .showDesktop:
            postKeyCombo(keyCode: 0x67, flags: []) // F11
        case .lockScreen:
            postKeyCombo(keyCode: CGKeyCode(KeyCodeMap.macKeyQ), flags: [.maskControl, .maskCommand])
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
