import Foundation

/// Repeats a key on the Mac for as long as the iPad says that it is held.
///
/// The iPad says so every 0.1 s. When it stops, because the connection stalled or was lost, the key is let go: otherwise
/// a held Backspace would go on deleting.
public struct MacKeyRepeatController {
    public enum Action: Equatable, Sendable {
        case repeatKeyDown(macKeyCode: UInt16)
        case releaseKey(macKeyCode: UInt16)
    }

    private let initialDelaySeconds: TimeInterval
    private let repeatIntervalSeconds: TimeInterval
    private let keepAliveTimeoutSeconds: TimeInterval

    /// When the iPad last said so.
    private var heldKeys: [UInt16: TimeInterval] = [:]
    private var repeating: (macKeyCode: UInt16, nextAt: TimeInterval)?

    public init(
        initialDelaySeconds: TimeInterval = 0.40,
        repeatIntervalSeconds: TimeInterval = 0.035,
        keepAliveTimeoutSeconds: TimeInterval = 0.30
    ) {
        self.initialDelaySeconds = initialDelaySeconds
        self.repeatIntervalSeconds = repeatIntervalSeconds
        self.keepAliveTimeoutSeconds = keepAliveTimeoutSeconds
    }

    public var hasHeldKeys: Bool { !heldKeys.isEmpty }

    public mutating func onKeyDown(macKeyCode: UInt16, now: TimeInterval) {
        heldKeys[macKeyCode] = now
        if KeyCodeMap.modifier(of: macKeyCode) == nil {
            repeating = (macKeyCode, nextAt: now + initialDelaySeconds)
        }
    }

    /// Returns false when the key is not held any more. It stays that way.
    public mutating func onKeepAlive(macKeyCode: UInt16, now: TimeInterval) -> Bool {
        guard let last = heldKeys[macKeyCode] else { return false }
        heldKeys[macKeyCode] = max(last, now)
        return true
    }

    public mutating func onKeyUp(macKeyCode: UInt16) {
        heldKeys[macKeyCode] = nil
        if repeating?.macKeyCode == macKeyCode { repeating = nil }
    }

    /// Call every few hundredths of a second while a key is held.
    public mutating func tick(now: TimeInterval) -> [Action] {
        let silent = heldKeys.filter { now - $0.value >= keepAliveTimeoutSeconds }.keys.sorted()
        silent.forEach { onKeyUp(macKeyCode: $0) }
        var actions = silent.map(Action.releaseKey)
        if let key = repeating?.macKeyCode, let nextAt = repeating?.nextAt, now >= nextAt {
            actions.append(.repeatKeyDown(macKeyCode: key))
            repeating?.nextAt = now + repeatIntervalSeconds
        }
        return actions
    }

    /// Lets go of every key.
    public mutating func releaseAll() -> [Action] {
        defer {
            heldKeys.removeAll()
            repeating = nil
        }
        return heldKeys.keys.sorted().map(Action.releaseKey)
    }
}
