import Foundation

/// Client-side cumulative ACK state tracker.
/// Guarantees monotonically increasing `latestProcessedFrameID` across presentation, reassembly drops,
/// decode queue flushes, decode errors, and superseded draw frames, plus 0.1s retransmission of the latest ACK.
public final class ClientAckAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var highestProcessedFrameID: UInt32 = 0
    private var activeFrameIDs: Set<UInt32> = []
    private var lastAckPacket: FrameAckPacket?
    private var lastSentAt: TimeInterval = -.infinity

    public init() {}

    public func reset() {
        lock.withLock {
            highestProcessedFrameID = 0
            activeFrameIDs.removeAll()
            lastAckPacket = nil
        }
    }

    public func noteFrameObserved(_ frameID: UInt32) {
        guard frameID != 0 else { return }
        lock.withLock {
            if frameID > highestProcessedFrameID {
                activeFrameIDs.insert(frameID)
            }
        }
    }

    public var localPendingCount: Int {
        lock.withLock { activeFrameIDs.count }
    }

    /// Marks `frameID` (and implicitly all older frames) as completed or abandoned.
    /// Returns a `FrameAckPacket` to send over UDP whenever the cumulative high-water mark advances.
    public func markProcessed(
        frameID: UInt32,
        flags: FrameAckFlags = [],
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> FrameAckPacket? {
        guard frameID != 0 else { return nil }
        return lock.withLock {
            activeFrameIDs = activeFrameIDs.filter { $0 > frameID }
            guard frameID > highestProcessedFrameID else { return nil }
            highestProcessedFrameID = frameID
            let pkt = FrameAckPacket(latestProcessedFrameID: frameID, flags: flags)
            lastAckPacket = pkt
            lastSentAt = now
            return pkt
        }
    }

    /// Returns the most recent cumulative ACK tagged with `.retransmit` for periodic 0.1s re-sending,
    /// so a lost final ACK recovers in 0.1s instead of waiting for the 1s host ACK-stall timer.
    /// - Parameter pause: what `UplinkBacklog` asks for. Until the last ACK was sent that long ago, there is none.
    public func latestAckForRetransmit(
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        pause: TimeInterval = 0
    ) -> FrameAckPacket? {
        lock.withLock {
            guard let last = lastAckPacket, now - lastSentAt >= pause else { return nil }
            lastSentAt = now
            return FrameAckPacket(latestProcessedFrameID: last.latestProcessedFrameID, flags: last.flags.union(.retransmit))
        }
    }
}
