/// The mouse buttons and keys that are down on the Mac because of the iPad, so that every one of them can be let go when
/// the connection ends.
public struct PressedInputTracker {
    private var pressedButtons: Set<UInt8> = []
    private var pressedKeys: Set<UInt16> = []

    public init() {}

    public var hasHeldInputs: Bool {
        !pressedButtons.isEmpty || !pressedKeys.isEmpty
    }

    /// Those whose keys are down, for a ⌘-click and the like.
    public var heldModifiers: BeamModifiers {
        BeamModifiers(pressedKeys.compactMap(KeyCodeMap.modifier(of:)))
    }

    public func isMouseButtonHeld(_ button: UInt8) -> Bool {
        pressedButtons.contains(button)
    }

    public mutating func recordMouseDown(button: UInt8) {
        pressedButtons.insert(button)
    }

    public mutating func recordMouseUp(button: UInt8) {
        pressedButtons.remove(button)
    }

    public mutating func recordKeyDown(macKeyCode: UInt16) {
        pressedKeys.insert(macKeyCode)
    }

    public mutating func recordKeyUp(macKeyCode: UInt16) {
        pressedKeys.remove(macKeyCode)
    }

    /// Forgets everything that is down and returns the events that let go of it.
    public mutating func drainReleaseEvents(cursorX: Float = -1, cursorY: Float = -1) -> [InputEvent] {
        defer { self = PressedInputTracker() }
        return pressedButtons.sorted().map { .mouseUp(button: $0, x: cursorX, y: cursorY) }
            + pressedKeys.sorted().map { .keyUp(macKeyCode: $0) }
    }
}
