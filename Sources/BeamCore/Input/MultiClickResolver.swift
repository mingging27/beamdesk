import Foundation

/// Finds out which clicks belong together. Each one goes out at once with its number, so that a single click never waits
/// for a second one. The rule is the same for fingers, trackpad mode and a mouse.
public struct MultiClickResolver {
    private struct Click {
        let button: UInt8
        let x: Double
        let y: Double
        let isRelative: Bool
        let at: TimeInterval
        let count: UInt8
    }

    private let maxIntervalSeconds: TimeInterval
    private let maxDistancePoints: Double
    private let maxClickCount: UInt8

    private var last: Click?
    /// How far the pointer has gone since then in trackpad mode.
    private var moved = (x: 0.0, y: 0.0)

    public init(maxIntervalSeconds: TimeInterval = 0.32, maxDistancePoints: Double = 32, maxClickCount: UInt8 = 3) {
        self.maxIntervalSeconds = maxIntervalSeconds
        self.maxDistancePoints = maxDistancePoints
        self.maxClickCount = maxClickCount
    }

    public mutating func reset() {
        last = nil
        moved = (0, 0)
    }

    public mutating func noteRelativePointerMove(dx: Double, dy: Double) {
        moved.x += dx
        moved.y += dy
    }

    /// Returns 1 for a click, 2 for a double-click and 3 for a triple-click. After that it starts again.
    public mutating func registerClick(button: UInt8, x: Double, y: Double, isRelativeMode: Bool = false, at now: TimeInterval) -> UInt8 {
        var count: UInt8 = 1
        if let last, last.button == button, last.isRelative == isRelativeMode, (0...maxIntervalSeconds).contains(now - last.at) {
            let distance = isRelativeMode ? hypot(moved.x, moved.y) : hypot(x - last.x, y - last.y)
            if distance <= maxDistancePoints { count = last.count % maxClickCount + 1 }
        }
        last = Click(button: button, x: x, y: y, isRelative: isRelativeMode, at: now, count: count)
        moved = (0, 0)
        return count
    }
}
