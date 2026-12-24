import Foundation

/// Client-side cumulative ACK state tracker.
/// Guarantees monotonically increasing `latestProcessedFrameID` across presentation, reassembly drops,
/// decode queue flushes, decode errors, and superseded draw frames, plus 0.1s retransmission of the latest ACK.
public final class ClientAckAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var highestProcessedFrameID: UInt32 = 0
    private var activeFrameIDs: Set<UInt32> = []
    private var lastAckPacket: FrameAckPacket? = nil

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

    public var latestProcessedFrameID: UInt32 {
        lock.withLock { highestProcessedFrameID }
    }

    /// Marks `frameID` (and implicitly all older frames) as completed or abandoned.
    /// Returns a `FrameAckPacket` to send over UDP whenever the cumulative high-water mark advances.
    public func markProcessed(
        frameID: UInt32,
        hostTimestampUs: UInt64 = 0,
        flags: FrameAckFlags = [],
        decodeQueueDepth: UInt8 = 0
    ) -> FrameAckPacket? {
        guard frameID != 0 else { return nil }
        return lock.withLock {
            activeFrameIDs = activeFrameIDs.filter { $0 > frameID }
            guard frameID > highestProcessedFrameID else { return nil }
            highestProcessedFrameID = frameID
            let pkt = FrameAckPacket(
                latestProcessedFrameID: frameID,
                echoedHostTimestampUs: hostTimestampUs,
                flags: flags,
                decodeQueueDepth: decodeQueueDepth
            )
            lastAckPacket = pkt
            return pkt
        }
    }

    /// Returns the most recent cumulative ACK tagged with `.retransmit` for periodic 0.1s re-sending,
    /// so a lost final ACK recovers in 0.1s instead of waiting for the 1s host ACK-stall timer.
    public func latestAckForRetransmit(decodeQueueDepth: UInt8 = 0) -> FrameAckPacket? {
        lock.withLock {
            guard let last = lastAckPacket, last.latestProcessedFrameID != 0 else { return nil }
            return FrameAckPacket(
                latestProcessedFrameID: last.latestProcessedFrameID,
                echoedHostTimestampUs: last.echoedHostTimestampUs,
                flags: last.flags.union(.retransmit),
                decodeQueueDepth: decodeQueueDepth
            )
        }
    }
}
