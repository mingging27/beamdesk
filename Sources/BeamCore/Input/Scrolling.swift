import Foundation

/// Lets a scroll run out after the fingers have left the glass, the way iPadOS does. It runs on the Mac, so an uneven
/// connection cannot make it jerky.
public struct ScrollMomentum: Equatable, Sendable {
    /// `UIScrollView`'s normal rate: the speed shrinks by 0.2 % every millisecond.
    private static let decayPerSecond = 1_000 * log(0.998)
    /// Points per second.
    private static let slowestStart = 80.0
    private static let slowestStep = 15.0
    private static let fastestStart = 12_000.0

    private var vx: Double
    private var vy: Double

    /// `nil` when the fingers were almost at rest.
    public init?(vx: Double, vy: Double) {
        let speed = (vx * vx + vy * vy).squareRoot()
        guard speed.isFinite, speed >= Self.slowestStart else { return nil }
        let scale = min(1, Self.fastestStart / speed)
        self.vx = vx * scale
        self.vy = vy * scale
    }

    private var speed: Double { (vx * vx + vy * vy).squareRoot() }

    public var remainingTime: TimeInterval {
        max(0, log(Self.slowestStep / speed) / Self.decayPerSecond)
    }

    /// The distance covered in the next `seconds`, or `nil` once it has come to rest.
    public mutating func advance(by seconds: TimeInterval) -> (dx: Double, dy: Double)? {
        guard speed >= Self.slowestStep else { return nil }
        let left = exp(Self.decayPerSecond * seconds)
        let effectiveSeconds = (left - 1) / Self.decayPerSecond
        defer {
            vx *= left
            vy *= left
        }
        return (vx * effectiveSeconds, vy * effectiveSeconds)
    }
}

/// macOS scroll events move by whole pixels; this carries the fractions over to the next event.
public struct PixelRemainder: Equatable, Sendable {
    private var x = 0.0
    private var y = 0.0

    public init() {}

    public mutating func take(dx: Double, dy: Double) -> (dx: Int32, dy: Int32) {
        (Self.take(dx, from: &x), Self.take(dy, from: &y))
    }

    private static func take(_ delta: Double, from remainder: inout Double) -> Int32 {
        guard delta.isFinite else { return 0 }
        let total = max(-10_000, min(10_000, delta + remainder))
        let whole = total.rounded(.towardZero)
        remainder = total - whole
        return Int32(whole)
    }
}
