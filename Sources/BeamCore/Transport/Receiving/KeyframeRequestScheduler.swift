import Foundation

/// Client-side 0.25s keyframe request scheduler that never silently drops throttled requests
/// and retries every 0.25s while awaiting a keyframe (unless a keyframe is already being received).
public final class KeyframeRequestScheduler: @unchecked Sendable {
    private let lock = NSLock()
    public let minIntervalSeconds: TimeInterval
    private var lastRequestSentAt: TimeInterval = -.infinity
    private var pendingRetry: Bool = false

    public init(minIntervalSeconds: TimeInterval = 0.25) {
        self.minIntervalSeconds = max(0.05, minIntervalSeconds)
    }

    public func reset() {
        lock.withLock {
            lastRequestSentAt = -.infinity
            pendingRetry = false
        }
    }

    /// Attempts an immediate keyframe request; if throttled, arms `pendingRetry` instead of dropping it.
    public func requestNow(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            if (now - lastRequestSentAt) >= minIntervalSeconds {
                lastRequestSentAt = now
                pendingRetry = false
                return true
            }
            pendingRetry = true
            return false
        }
    }

    /// Periodic poll (e.g. every 0.1s): sends a retry request every 0.25s while awaiting a keyframe and not currently receiving one.
    public func pollRetry(
        isAwaitingKeyframe: Bool,
        isReceivingKeyframe: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        lock.withLock {
            if isReceivingKeyframe {
                pendingRetry = false
                return false
            }
            guard isAwaitingKeyframe || pendingRetry else {
                return false
            }
            if (now - lastRequestSentAt) >= minIntervalSeconds {
                lastRequestSentAt = now
                pendingRetry = false
                return true
            }
            return false
        }
    }
}
