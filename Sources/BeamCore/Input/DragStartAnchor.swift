import Foundation

/// Captures the exact initial finger/pointer touch-down coordinates so drags (e.g. text selection in VS Code)
/// always start where the finger first touched down rather than after UIPanGestureRecognizer's movement threshold.
public final class DragStartAnchor: @unchecked Sendable {
    public struct AnchorPoint: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let timestamp: TimeInterval

        public init(x: Double, y: Double, timestamp: TimeInterval) {
            self.x = x
            self.y = y
            self.timestamp = timestamp
        }
    }

    private let lock = NSLock()
    private var pendingPoint: AnchorPoint? = nil

    public init() {}

    public func recordTouchDown(x: Double, y: Double, timestamp: TimeInterval) {
        lock.withLock {
            pendingPoint = AnchorPoint(x: x, y: y, timestamp: timestamp)
        }
    }

    public func consumeOrFallback(currentX: Double, currentY: Double, fallbackTimestamp: TimeInterval) -> AnchorPoint {
        lock.withLock {
            if let p = pendingPoint {
                pendingPoint = nil
                return p
            }
            return AnchorPoint(x: currentX, y: currentY, timestamp: fallbackTimestamp)
        }
    }

    public func clear() {
        lock.withLock {
            pendingPoint = nil
        }
    }
}
