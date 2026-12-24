import Foundation

/// iPad local-unlock policy protecting the Keychain-stored 256-bit key against lost-device access (Spec 8.8):
/// - Fresh app launch: requires Touch ID / iPad passcode.
/// - Backgrounded >= 10 minutes (600s): locks and requires Touch ID / passcode again on return.
/// - Short network disconnect auto-reconnect (or < 10 min background): stays unlocked without re-prompting.
public final class BiometricUnlockPolicy: @unchecked Sendable {
    public enum ClockSource: Equatable, Sendable {
        /// Swift ContinuousClock (advances monotonically even while iPad sleeps).
        case continuousClock
        /// Custom injected clock closure for deterministic tests.
        case injected
    }

    public static let defaultReauthBackgroundSeconds: TimeInterval = 600.0 // 10 minutes
    private static let continuousEpoch = ContinuousClock.now

    public static func defaultContinuousTime() -> TimeInterval {
        let elapsed = continuousEpoch.duration(to: ContinuousClock.now)
        return TimeInterval(elapsed.components.seconds) + TimeInterval(elapsed.components.attoseconds) / 1e18
    }

    private let lock = NSLock()
    public let reauthAfterBackgroundSeconds: TimeInterval
    public let clockSource: ClockSource
    private let nowProvider: @Sendable () -> TimeInterval
    private var unlocked: Bool = false
    private var backgroundedAt: TimeInterval? = nil

    public init(
        reauthAfterBackgroundSeconds: TimeInterval = BiometricUnlockPolicy.defaultReauthBackgroundSeconds,
        nowProvider: (@Sendable () -> TimeInterval)? = nil
    ) {
        self.reauthAfterBackgroundSeconds = max(10.0, reauthAfterBackgroundSeconds)
        if let nowProvider {
            self.clockSource = .injected
            self.nowProvider = nowProvider
        } else {
            self.clockSource = .continuousClock
            self.nowProvider = { BiometricUnlockPolicy.defaultContinuousTime() }
        }
    }

    public var isUnlocked: Bool {
        lock.withLock { unlocked }
    }

    public func requiresAuthentication(now: TimeInterval? = nil) -> Bool {
        let t = now ?? nowProvider()
        return lock.withLock {
            if !unlocked { return true }
            if let bgAt = backgroundedAt, (t - bgAt) >= reauthAfterBackgroundSeconds {
                unlocked = false
                backgroundedAt = nil
                return true
            }
            return false
        }
    }

    public func markUnlocked() {
        lock.withLock {
            unlocked = true
            backgroundedAt = nil
        }
    }

    public func lockNow() {
        lock.withLock {
            unlocked = false
            backgroundedAt = nil
        }
    }

    public func didEnterBackground(at now: TimeInterval? = nil) {
        let t = now ?? nowProvider()
        lock.withLock {
            if backgroundedAt == nil {
                backgroundedAt = t
            }
        }
    }

    /// Called when app returns to foreground. Returns `true` if the absence exceeded 10 minutes and keys were locked/wiped.
    @discardableResult
    public func didReturnToForeground(at now: TimeInterval? = nil) -> Bool {
        let t = now ?? nowProvider()
        return lock.withLock {
            guard let bgAt = backgroundedAt else { return false }
            backgroundedAt = nil
            if (t - bgAt) >= reauthAfterBackgroundSeconds {
                unlocked = false
                return true
            }
            return false
        }
    }
}

/// Tracks Mac-side idle time and triggers automatic disconnect after configurable inactivity (default 30 minutes, Spec 8.12).
public final class IdleDisconnectTracker: @unchecked Sendable {
    public static let defaultTimeoutMinutes: Int = 30

    private let lock = NSLock()
    private var enabled: Bool
    private var timeoutMinutes: Int
    private var isConnected: Bool = false
    private var lastActivityAt: TimeInterval = 0

    public init(enabled: Bool = true, timeoutMinutes: Int = IdleDisconnectTracker.defaultTimeoutMinutes) {
        self.enabled = enabled
        self.timeoutMinutes = max(1, timeoutMinutes)
    }

    public func updatePolicy(enabled: Bool, timeoutMinutes: Int) {
        lock.withLock {
            self.enabled = enabled
            self.timeoutMinutes = max(1, timeoutMinutes)
        }
    }

    public var currentPolicy: (enabled: Bool, timeoutMinutes: Int) {
        lock.withLock { (enabled, timeoutMinutes) }
    }

    public func onSessionConnected(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            isConnected = true
            lastActivityAt = now
        }
    }

    public func onUserInput(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if isConnected {
                lastActivityAt = max(lastActivityAt, now)
            }
        }
    }

    public func onSessionDisconnected() {
        lock.withLock {
            isConnected = false
            lastActivityAt = 0
        }
    }

    public func shouldDisconnect(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            guard enabled, isConnected else { return false }
            return (now - lastActivityAt) >= TimeInterval(timeoutMinutes * 60)
        }
    }
}
