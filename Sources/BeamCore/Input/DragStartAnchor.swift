import Foundation

/// Where a finger first touched the glass. iPadOS only calls it a drag some points later, but a selection has to start
/// at the first letter.
public struct DragStartAnchor {
    public struct Point: Equatable {
        public let x: Double
        public let y: Double
        public let timestamp: TimeInterval
    }

    private var touchDown: Point?

    public init() {}

    public mutating func recordTouchDown(x: Double, y: Double, timestamp: TimeInterval) {
        touchDown = Point(x: x, y: y, timestamp: timestamp)
    }

    public mutating func consumeOrFallback(currentX: Double, currentY: Double, fallbackTimestamp: TimeInterval) -> Point {
        defer { touchDown = nil }
        return touchDown ?? Point(x: currentX, y: currentY, timestamp: fallbackTimestamp)
    }

    public mutating func clear() {
        touchDown = nil
    }
}
