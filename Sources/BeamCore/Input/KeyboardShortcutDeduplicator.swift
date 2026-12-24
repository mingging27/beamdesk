import Foundation

/// Deduplicates `pressesBegan` and `UIKeyCommand` strictly using the set of currently held hardware keys:
/// - Whichever of `pressesBegan` or `UIKeyCommand` arrives first dispatches the key press exactly ONCE.
/// - Repeated `UIKeyCommand` callbacks while a key is held down are always ignored (Mac generates repeat via keepalive).
/// - `.capsLock` is stripped from modifier state so Caps Lock never breaks shortcut matching or equality.
/// - If iPadOS delivers ONLY `UIKeyCommand` (bypassing both `pressesBegan` and `pressesEnded`), calling
///   `finishCommandDispatchTurn()` on the next run-loop turn emits the matching release so subsequent presses work cleanly.
public final class KeyboardShortcutDeduplicator: @unchecked Sendable {
    private let lock = NSLock()
    private var activeHeldKeys: [UInt16: BeamModifiers] = [:]
    private var pendingCommandOnlyKeys: [UInt16: BeamModifiers] = [:]

    public init() {}

    public static func normalizedModifiers(_ mods: BeamModifiers) -> BeamModifiers {
        mods.subtracting(.capsLock)
    }

    public var heldKeys: [UInt16: BeamModifiers] {
        lock.withLock { activeHeldKeys }
    }

    public func reset() {
        lock.withLock {
            activeHeldKeys.removeAll()
            pendingCommandOnlyKeys.removeAll()
        }
    }

    /// Returns `true` if `pressesBegan` should send `.keyDown` (first arrival for this press).
    /// Returns `false` if `UIKeyCommand` already sent it (promotes to `activeHeldKeys` without double-sending) or key is already held.
    public func onPressesBegan(macKeyCode: UInt16, modifiers: BeamModifiers) -> Bool {
        let norm = Self.normalizedModifiers(modifiers)
        return lock.withLock {
            if pendingCommandOnlyKeys.removeValue(forKey: macKeyCode) != nil {
                activeHeldKeys[macKeyCode] = norm
                return false
            }
            if activeHeldKeys[macKeyCode] != nil {
                return false
            }
            activeHeldKeys[macKeyCode] = norm
            return true
        }
    }

    /// Returns `true` if `UIKeyCommand` arrived first and should send `.keyDown` (caller should schedule `finishCommandDispatchTurn()`).
    /// Returns `false` if `pressesBegan` already sent this key or the key is still held down (suppressing repeat `UIKeyCommand`s).
    public func onUIKeyCommand(macKeyCode: UInt16, modifiers: BeamModifiers) -> Bool {
        let norm = Self.normalizedModifiers(modifiers)
        return lock.withLock {
            if activeHeldKeys[macKeyCode] != nil || pendingCommandOnlyKeys[macKeyCode] != nil {
                return false
            }
            pendingCommandOnlyKeys[macKeyCode] = norm
            return true
        }
    }

    /// Drains any `UIKeyCommand`-initiated keys that were NOT claimed by `pressesBegan` during the same dispatch turn,
    /// returning them so the caller sends `.keyUp` cleanly.
    public func finishCommandDispatchTurn() -> [(macKeyCode: UInt16, modifiers: BeamModifiers)] {
        lock.withLock {
            guard !pendingCommandOnlyKeys.isEmpty else { return [] }
            let drained = pendingCommandOnlyKeys
                .sorted { $0.key < $1.key }
                .map { (macKeyCode: $0.key, modifiers: $0.value) }
            pendingCommandOnlyKeys.removeAll()
            return drained
        }
    }

    /// Removes a key on `pressesEnded` / `pressesCancelled` and returns its normalized modifiers if `.keyUp` should be sent.
    public func onPressesEndedOrCancelled(macKeyCode: UInt16) -> BeamModifiers? {
        lock.withLock {
            if let mods = activeHeldKeys.removeValue(forKey: macKeyCode) {
                pendingCommandOnlyKeys.removeValue(forKey: macKeyCode)
                return mods
            }
            if let mods = pendingCommandOnlyKeys.removeValue(forKey: macKeyCode) {
                return mods
            }
            return nil
        }
    }
}
