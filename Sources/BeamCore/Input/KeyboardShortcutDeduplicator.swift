/// Makes one key press out of what iPadOS reports about a hardware keyboard.
///
/// For a shortcut such as ⌘P it calls `pressesBegan`, or the action of the `UIKeyCommand`, or both in either order, and
/// it repeats the action while the keys are held. The Mac must get the press once, and it repeats held keys by itself.
public struct KeyboardShortcutDeduplicator {
    /// Those for which the iPad has to tell the Mac that they are still held.
    public private(set) var heldKeys: Set<UInt16> = []
    /// Sent because of a `UIKeyCommand`. If iPadOS never mentions the press itself, it will not tell when it ends either.
    private var commandOnlyKeys: Set<UInt16> = []

    public init() {}

    /// Returns whether the press has to be sent.
    public mutating func onPressesBegan(macKeyCode: UInt16) -> Bool {
        let wasSent = commandOnlyKeys.remove(macKeyCode) != nil
        return heldKeys.insert(macKeyCode).inserted && !wasSent
    }

    /// Returns whether the press has to be sent. If so, call `finishCommandDispatchTurn()` soon.
    public mutating func onUIKeyCommand(macKeyCode: UInt16) -> Bool {
        !heldKeys.contains(macKeyCode) && commandOnlyKeys.insert(macKeyCode).inserted
    }

    /// Returns the keys that only a `UIKeyCommand` mentioned. They have to be let go now.
    public mutating func finishCommandDispatchTurn() -> [UInt16] {
        defer { commandOnlyKeys.removeAll() }
        return commandOnlyKeys.sorted()
    }

    /// Returns whether the release has to be sent.
    public mutating func onPressesEndedOrCancelled(macKeyCode: UInt16) -> Bool {
        let wasCommand = commandOnlyKeys.remove(macKeyCode) != nil
        return heldKeys.remove(macKeyCode) != nil || wasCommand
    }

    /// iPadOS may keep the end of a press to itself, for example after a shortcut of its own. The next press tells which
    /// modifiers are really down. Returns the keys that have to be let go.
    public mutating func releaseModifiers(notIn current: BeamModifiers) -> [UInt16] {
        let forgotten = heldKeys.filter { key in KeyCodeMap.modifier(of: key).map { !current.contains($0) } ?? false }
        heldKeys.subtract(forgotten)
        return forgotten.sorted()
    }
}
