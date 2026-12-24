import Foundation

/// Resolves click counts (1, 2, 3) immediately on every tap/click without waiting for a double-tap failure timer.
/// Shared identically across direct touch taps, virtual trackpad taps, and hardware mouse/trackpad clicks.
public final class MultiClickResolver: @unchecked Sendable {
    private let lock = NSLock()
    public let maxIntervalSeconds: TimeInterval
    public let maxDistancePoints: Double
    public let maxClickCount: UInt8

    private var lastButton: UInt8? = nil
    private var lastTime: TimeInterval? = nil
    private var lastX: Double = 0
    private var lastY: Double = 0
    private var lastWasRelative: Bool = false
    private var relativeMoveAccumX: Double = 0
    private var relativeMoveAccumY: Double = 0
    private var currentCount: UInt8 = 0

    public init(
        maxIntervalSeconds: TimeInterval = 0.32,
        maxDistancePoints: Double = 32.0,
        maxClickCount: UInt8 = 3
    ) {
        self.maxIntervalSeconds = max(0.05, maxIntervalSeconds)
        self.maxDistancePoints = max(1.0, maxDistancePoints)
        self.maxClickCount = max(2, maxClickCount)
    }

    public func reset() {
        lock.withLock {
            lastButton = nil
            lastTime = nil
            currentCount = 0
            relativeMoveAccumX = 0
            relativeMoveAccumY = 0
        }
    }

    /// Call on trackpad relative pointer movement so moving away between taps starts a fresh single click.
    public func noteRelativePointerMove(dx: Double, dy: Double) {
        lock.withLock {
            relativeMoveAccumX += dx
            relativeMoveAccumY += dy
        }
    }

    /// Registers a click IMMEDIATELY and returns its resolved `clickCount` (`1`, `2`, or `3`).
    public func registerClick(
        button: UInt8,
        x: Double,
        y: Double,
        isRelativeMode: Bool = false,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> UInt8 {
        lock.withLock {
            let isChained: Bool = {
                guard let prevBtn = lastButton,
                      let prevTime = lastTime,
                      prevBtn == button,
                      lastWasRelative == isRelativeMode,
                      now >= prevTime,
                      (now - prevTime) <= maxIntervalSeconds else {
                    return false
                }
                if isRelativeMode {
                    return hypot(relativeMoveAccumX, relativeMoveAccumY) <= maxDistancePoints
                } else {
                    return hypot(x - lastX, y - lastY) <= maxDistancePoints
                }
            }()

            if isChained {
                currentCount = (currentCount >= maxClickCount) ? 1 : (currentCount + 1)
            } else {
                currentCount = 1
            }

            lastButton = button
            lastTime = now
            lastX = x
            lastY = y
            lastWasRelative = isRelativeMode
            relativeMoveAccumX = 0
            relativeMoveAccumY = 0
            return currentCount
        }
    }
}
