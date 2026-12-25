import Foundation

/// How long the iPad waits between two packets of which only the newest counts.
///
/// A phone with a weak signal passes on a third of what the iPad sends while it is used, and keeps the rest in one line:
/// on a hotspot a click once waited 14 s behind old movements and pings. The line gets shorter only when less is sent. So
/// the iPad reads from the answers to its pings how long its packets wait, and leaves larger gaps while they do.
struct UplinkBacklog {
    /// Waits like these are ordinary on a hotspot, and over by themselves.
    static let ordinaryWait: TimeInterval = 0.15
    /// Without any answer it may be an outage, which sending less does not shorten.
    static let ordinarySilence: TimeInterval = 0.5
    static let pauseInSilence: TimeInterval = 0.1
    static let longestPause: TimeInterval = 0.5
    /// Pings are never closer together than this anyway.
    private static let shortestPause: TimeInterval = 0.025
    /// The gaps get this much smaller with every ping that did not wait. At once, and the line would be back.
    private static let shrinkingFactor = 0.9
    private static let periodLength: TimeInterval = 10

    /// How long a ping takes.
    private struct Trip {
        /// With the difference between the two clocks, which changes when one of the devices sleeps.
        var toMac = TimeInterval.infinity
        var thereAndBack = TimeInterval.infinity

        func quicker(than other: Trip) -> Trip {
            Trip(toMac: min(toMac, other.toMac), thereAndBack: min(thereAndBack, other.thereAndBack))
        }
    }

    private var unansweredPings: [TimeInterval] = []
    private var pause: TimeInterval = 0
    /// The least that it took in this period and in the one before. Older ones are forgotten, because the packets may go
    /// another way by now.
    private var quickest = (now: Trip(), before: Trip())
    private var periodStartedAt: TimeInterval = -.infinity

    mutating func pingSent(at now: TimeInterval) {
        unansweredPings.append(now)
    }

    /// - Parameter reachedMacAt: by the Mac's clock.
    mutating func pingAnswered(sentAt: TimeInterval, reachedMacAt: TimeInterval, at now: TimeInterval) {
        // The iPad's clock counts microseconds in the packet.
        unansweredPings.removeAll { $0 <= sentAt + 0.000_001 }

        let trip = Trip(toMac: reachedMacAt - sentAt, thereAndBack: now - sentAt)
        if now - periodStartedAt >= Self.periodLength {
            quickest = (now: Trip(), before: quickest.now)
            periodStartedAt = now
        }
        quickest.now = trip.quicker(than: quickest.now)
        let usual = quickest.now.quicker(than: quickest.before)
        // Video may keep the way back busy, which only the first notices. Only the second notices that a clock stood still.
        let waited = min(trip.toMac - usual.toMac, trip.thereAndBack - usual.thereAndBack)

        if waited > Self.ordinaryWait {
            pause = min(waited, Self.longestPause)
        } else {
            pause *= Self.shrinkingFactor
            if pause < Self.shortestPause { pause = 0 }
        }
    }

    /// 0 unless packets wait in line.
    func pause(at now: TimeInterval) -> TimeInterval {
        guard let oldest = unansweredPings.first, now - oldest > Self.ordinarySilence else { return pause }
        return max(pause, Self.pauseInSilence)
    }
}
