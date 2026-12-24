import Foundation

/// Single ordered UDP video shard transmission queue shared between `HostServer` and automated tests.
/// Guarantees:
/// - Strict FIFO frame & shard order: no shard of frame N+1 is ever sent before the final shard of frame N.
/// - Keyframes are paced cleanly in micro-batches without blocking control/ACK/latest-frame notices (which bypass this queue).
/// - Exposes `isSendingKeyframe(at:)` so the capture pipeline defers new frames into the waiting slot while a keyframe is being sent
///   and never triggers a second overlapping keyframe.
public final class OrderedVideoSendQueue: @unchecked Sendable {
    public struct ScheduledShard: Sendable {
        public let frameID: UInt32
        public let isKeyframe: Bool
        public let isLastShardOfFrame: Bool
        public let packet: OuterPacket
        public let sizeBytes: Int
        public let sendAt: TimeInterval

        public init(
            frameID: UInt32,
            isKeyframe: Bool,
            isLastShardOfFrame: Bool,
            packet: OuterPacket,
            sizeBytes: Int,
            sendAt: TimeInterval
        ) {
            self.frameID = frameID
            self.isKeyframe = isKeyframe
            self.isLastShardOfFrame = isLastShardOfFrame
            self.packet = packet
            self.sizeBytes = sizeBytes
            self.sendAt = sendAt
        }
    }

    public struct PopResult: Sendable {
        public let shards: [ScheduledShard]
        public let completedKeyframeFrameIDs: [UInt32]
        public let nextDueTime: TimeInterval?

        public init(shards: [ScheduledShard], completedKeyframeFrameIDs: [UInt32], nextDueTime: TimeInterval?) {
            self.shards = shards
            self.completedKeyframeFrameIDs = completedKeyframeFrameIDs
            self.nextDueTime = nextDueTime
        }
    }

    private let lock = NSLock()
    private var queue: [ScheduledShard] = []
    private var headIndex: Int = 0
    private var tailSendTime: TimeInterval = 0
    private var activeKeyframeCount: Int = 0
    private var pendingKeyframeReservations: Int = 0

    public init() {}

    public func reset() {
        lock.withLock {
            queue.removeAll(keepingCapacity: false)
            headIndex = 0
            tailSendTime = 0
            activeKeyframeCount = 0
            pendingKeyframeReservations = 0
        }
    }

    public var pendingShardCount: Int {
        lock.withLock { queue.count - headIndex }
    }

    /// Synchronously marks an encoded keyframe as pending enqueue BEFORE dispatching asynchronously to `mediaSendQueue`,
    /// closing the race window where a newly captured P-frame could otherwise sneak in before `enqueueFrame`.
    public func reservePendingKeyframe() {
        lock.withLock {
            pendingKeyframeReservations += 1
        }
    }

    public func releasePendingKeyframe() {
        lock.withLock {
            pendingKeyframeReservations = max(0, pendingKeyframeReservations - 1)
        }
    }

    /// True while any keyframe is reserved for enqueue OR still has unsent shards in the ordered transmit queue.
    public func isSendingKeyframe(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            _ = now
            return (activeKeyframeCount + pendingKeyframeReservations) > 0
        }
    }

    /// Enqueues all encrypted UDP shards of a frame behind any previously queued frame's tail shard.
    /// Returns the earliest next due time for the pump timer.
    @discardableResult
    public func enqueueFrame(
        frameID: UInt32,
        isKeyframe: Bool,
        packets: [(packet: OuterPacket, sizeBytes: Int)],
        bandwidthBytesPerSec: Double,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval? {
        guard !packets.isEmpty else { return nextDueTime() }
        let offsets = PacketPacer.planSendOffsets(
            shardSizes: packets.map(\.sizeBytes),
            isKeyframe: isKeyframe,
            bandwidthBytesPerSec: bandwidthBytesPerSec
        )
        let effectiveRate = max(250_000.0, bandwidthBytesPerSec * 1.15)

        return lock.withLock {
            // Strict ordering: never start frame N+1 before frame N's last shard finishes transmitting!
            let baseStart = max(now, tailSendTime)
            if isKeyframe {
                activeKeyframeCount += 1
            }

            var lastSendAt = baseStart
            var lastSize = 0
            for idx in 0..<packets.count {
                let sendAt = baseStart + offsets[idx]
                let isLast = (idx == packets.count - 1)
                queue.append(
                    ScheduledShard(
                        frameID: frameID,
                        isKeyframe: isKeyframe,
                        isLastShardOfFrame: isLast,
                        packet: packets[idx].packet,
                        sizeBytes: packets[idx].sizeBytes,
                        sendAt: sendAt
                    )
                )
                lastSendAt = sendAt
                lastSize = packets[idx].sizeBytes
            }

            // Advance tail past the last shard's pacing slot so subsequent frames always start strictly after
            tailSendTime = lastSendAt + (Double(max(1, lastSize)) / effectiveRate)
            return queue[headIndex].sendAt
        }
    }

    /// Pops all shards due at or before `now` in exact FIFO order.
    public func popDueShards(upTo now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PopResult {
        lock.withLock {
            var ready: [ScheduledShard] = []
            var completedKeyframes: [UInt32] = []

            while headIndex < queue.count && queue[headIndex].sendAt <= now + 0.0002 {
                let item = queue[headIndex]
                headIndex += 1
                ready.append(item)
                if item.isKeyframe && item.isLastShardOfFrame {
                    activeKeyframeCount = max(0, activeKeyframeCount - 1)
                    completedKeyframes.append(item.frameID)
                }
            }

            // Compact prefix periodically to keep memory bounded
            if headIndex >= queue.count {
                queue.removeAll(keepingCapacity: true)
                headIndex = 0
            } else if headIndex >= 256 {
                queue.removeFirst(headIndex)
                headIndex = 0
            }

            let nextDue = (headIndex < queue.count) ? queue[headIndex].sendAt : nil
            return PopResult(
                shards: ready,
                completedKeyframeFrameIDs: completedKeyframes,
                nextDueTime: nextDue
            )
        }
    }

    public func nextDueTime() -> TimeInterval? {
        lock.withLock {
            headIndex < queue.count ? queue[headIndex].sendAt : nil
        }
    }
}
