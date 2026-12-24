import Foundation

/// How long to wait before trying again: not at all the first time, then longer while it keeps failing.
public struct RetryBackoff: Equatable, Sendable {
    /// Failures further apart than this have nothing to do with each other.
    private static let forgetAfter: TimeInterval = 30

    public private(set) var recentFailures = 0
    private var lastFailureAt: TimeInterval = -.infinity

    public init() {}

    public mutating func nextDelay(at now: TimeInterval) -> TimeInterval {
        if now - lastFailureAt > Self.forgetAfter { recentFailures = 0 }
        lastFailureAt = now
        recentFailures += 1
        let delays: [TimeInterval] = [0, 1, 2, 4, 5]
        return delays[min(recentFailures, delays.count) - 1]
    }
}
