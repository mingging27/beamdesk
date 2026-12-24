import Foundation

/// Resolves finger touch-down timestamps (`UITouch.timestamp`) safely onto the `systemUptime` clock
/// so click-to-display latency starts from initial touch-down rather than post-gesture-recognition.
public enum TouchTimestampResolver {
    public static func resolve(
        touchTimestamp: TimeInterval?,
        fallbackNow now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        maxLookbackSeconds: TimeInterval = 5.0
    ) -> TimeInterval {
        guard let ts = touchTimestamp, ts > 0, ts <= now, (now - ts) <= maxLookbackSeconds else {
            return now
        }
        return ts
    }
}
