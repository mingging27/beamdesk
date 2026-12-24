import Foundation

/// Tracks all mouse buttons and keyboard keys currently held on Mac so disconnect / backgrounding
/// emits genuine `mouseUp` and `keyUp` release events instead of merely clearing local boolean flags.
public final class PressedInputTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var pressedButtons: Set<UInt8> = []
    private var pressedKeys: [UInt16: UInt32] = [:]

    public init() {}

    public var hasHeldInputs: Bool {
        lock.withLock { !pressedButtons.isEmpty || !pressedKeys.isEmpty }
    }

    public func isMouseButtonHeld(_ button: UInt8) -> Bool {
        lock.withLock { pressedButtons.contains(button) }
    }

    public func recordMouseDown(button: UInt8) {
        lock.withLock { _ = pressedButtons.insert(button) }
    }

    public func recordMouseUp(button: UInt8) {
        lock.withLock { _ = pressedButtons.remove(button) }
    }

    public func recordKeyDown(macKeyCode: UInt16, modifiers: UInt32) {
        lock.withLock { pressedKeys[macKeyCode] = modifiers }
    }

    public func recordKeyUp(macKeyCode: UInt16) {
        lock.withLock { _ = pressedKeys.removeValue(forKey: macKeyCode) }
    }

    /// Consumes all currently held buttons and keys and returns the exact release `InputEvent`s to inject on Mac.
    public func drainReleaseEvents(cursorX: Float = -1, cursorY: Float = -1) -> [InputEvent] {
        lock.withLock {
            var events: [InputEvent] = []
            for btn in pressedButtons.sorted() {
                events.append(.mouseUp(button: btn, x: cursorX, y: cursorY))
            }
            for code in pressedKeys.keys.sorted() {
                let mods = pressedKeys[code] ?? 0
                events.append(.keyUp(macKeyCode: code, modifiers: mods))
            }
            pressedButtons.removeAll()
            pressedKeys.removeAll()
            return events
        }
    }
}
