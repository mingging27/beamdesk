import Foundation

/// Watches the pings of a connection from outside and decides when it has become steady enough for full quality.
///
/// Right after a phone hotspot wakes up, the measured link stalled for 0.3–1.4 s at a time for about nine seconds and
/// went through a relay (220–380 ms per round trip). After that it was a steady 52 ms.
public struct LinkSettling: Equatable, Sendable {
    private static let minimumAge: TimeInterval = 10
    private static let quietTime: TimeInterval = 3
    private static let longestGap: TimeInterval = 0.3
    private static let longestRTT: TimeInterval = 0.2

    /// Stays true. Trouble after that is the business of `CodingQualityController`.
    public private(set) var isSettled = false
    private let startedAt: TimeInterval
    private var lastPingAt: TimeInterval
    private var quietSince: TimeInterval

    public init(startedAt now: TimeInterval) {
        startedAt = now
        lastPingAt = now
        quietSince = now
    }

    public mutating func pingArrived(at now: TimeInterval, rtt: TimeInterval) {
        if now - lastPingAt >= Self.longestGap || rtt > Self.longestRTT { quietSince = now }
        lastPingAt = now
        if now - startedAt >= Self.minimumAge, now - quietSince >= Self.quietTime { isSettled = true }
    }
}
