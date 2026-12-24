import Foundation

/// Generates macOS-style hardware key repeat on the Mac host while iPad sends 0.1s `keyHoldKeepAlive` heartbeats.
/// - Repeats non-modifier keys (arrows, backspace, characters, etc.) after `initialDelaySeconds` (0.40s) at `repeatIntervalSeconds` (0.035s).
/// - If NO keepalive arrives for `keepAliveTimeoutSeconds` (0.30s), IMMEDIATELY stops repeating and releases the stuck key.
/// - On disconnect / `releaseAll()`, IMMEDIATELY stops all repeat generation and returns release actions for every held key.
public final class MacKeyRepeatController: @unchecked Sendable {
    public enum Action: Equatable, Sendable {
        case repeatKeyDown(macKeyCode: UInt16, modifiers: UInt32)
        case releaseKey(macKeyCode: UInt16, modifiers: UInt32)
    }

    private struct HeldKeyState {
        var modifiers: UInt32
        var lastKeepAliveAt: TimeInterval
    }

    private let lock = NSLock()
    public let initialDelaySeconds: TimeInterval
    public let repeatIntervalSeconds: TimeInterval
    public let keepAliveTimeoutSeconds: TimeInterval

    private var heldKeys: [UInt16: HeldKeyState] = [:]
    private var repeatingKeyCode: UInt16? = nil
    private var nextRepeatAt: TimeInterval = .infinity

    public init(
        initialDelaySeconds: TimeInterval = 0.40,
        repeatIntervalSeconds: TimeInterval = 0.035,
        keepAliveTimeoutSeconds: TimeInterval = 0.30
    ) {
        self.initialDelaySeconds = max(0.10, initialDelaySeconds)
        self.repeatIntervalSeconds = max(0.015, repeatIntervalSeconds)
        self.keepAliveTimeoutSeconds = max(0.10, keepAliveTimeoutSeconds)
    }

    public var hasHeldKeys: Bool {
        lock.withLock { !heldKeys.isEmpty }
    }

    public func onKeyDown(
        macKeyCode: UInt16,
        modifiers: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            heldKeys[macKeyCode] = HeldKeyState(modifiers: modifiers, lastKeepAliveAt: now)
            if !KeyCodeMap.modifierKeyCodes.contains(macKeyCode) {
                repeatingKeyCode = macKeyCode
                nextRepeatAt = now + initialDelaySeconds
            }
        }
    }

    /// Refreshes the dead-man timer for a key already held down (never resurrects a released key).
    public func onKeepAlive(
        macKeyCode: UInt16,
        modifiers: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            guard var state = heldKeys[macKeyCode] else { return }
            state.modifiers = modifiers
            state.lastKeepAliveAt = max(state.lastKeepAliveAt, now)
            heldKeys[macKeyCode] = state
        }
    }

    public func onKeyUp(macKeyCode: UInt16) {
        lock.withLock {
            heldKeys.removeValue(forKey: macKeyCode)
            if repeatingKeyCode == macKeyCode {
                repeatingKeyCode = nil
                nextRepeatAt = .infinity
            }
        }
    }

    /// Evaluates dead-man 0.3s timeouts and due key repeat ticks at `now`.
    public func tick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Action] {
        lock.withLock {
            var actions: [Action] = []

            // 1. Dead-man 0.3s keepalive cutoff FIRST: release any key that missed keepalive for >= 0.30s
            let expiredCodes = heldKeys.compactMap { code, state -> (UInt16, UInt32)? in
                (now - state.lastKeepAliveAt) >= keepAliveTimeoutSeconds ? (code, state.modifiers) : nil
            }.sorted { $0.0 < $1.0 }

            for (code, mods) in expiredCodes {
                heldKeys.removeValue(forKey: code)
                if repeatingKeyCode == code {
                    repeatingKeyCode = nil
                    nextRepeatAt = .infinity
                }
                actions.append(.releaseKey(macKeyCode: code, modifiers: mods))
            }

            // 2. Emit macOS-style autorepeat for active non-modifier key while keepalive is fresh
            if let activeCode = repeatingKeyCode,
               let state = heldKeys[activeCode],
               now >= nextRepeatAt {
                actions.append(.repeatKeyDown(macKeyCode: activeCode, modifiers: state.modifiers))
                nextRepeatAt = now + repeatIntervalSeconds
            }

            return actions
        }
    }

    /// Immediately stops all repeating and returns `.releaseKey` for every currently held key (call on disconnect / background).
    public func releaseAll() -> [Action] {
        lock.withLock {
            let releases = heldKeys.keys.sorted().compactMap { code -> Action? in
                guard let st = heldKeys[code] else { return nil }
                return .releaseKey(macKeyCode: code, modifiers: st.modifiers)
            }
            heldKeys.removeAll()
            repeatingKeyCode = nil
            nextRepeatAt = .infinity
            return releases
        }
    }
}
