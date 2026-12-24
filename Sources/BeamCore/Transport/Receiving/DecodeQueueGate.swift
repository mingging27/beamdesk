import Foundation

/// Bounded FIFO decode queue gate for iPad `VideoDecoder`.
/// When pending frames exceed `maxPendingFrames` (3):
/// - If the queue contains a keyframe at index > 0, drops only frames before the most recent keyframe
///   and keeps that keyframe plus all trailing frames (avoiding an unnecessary keyframe request).
/// - Otherwise flushes the entire queue and signals a keyframe request.
public final class DecodeQueueGate<Item>: @unchecked Sendable {
    public struct Entry {
        public let frameID: UInt32
        public let hostTimestampUs: UInt64
        public let isKeyframe: Bool
        public let item: Item

        public init(frameID: UInt32, hostTimestampUs: UInt64, isKeyframe: Bool = false, item: Item) {
            self.frameID = frameID
            self.hostTimestampUs = hostTimestampUs
            self.isKeyframe = isKeyframe
            self.item = item
        }
    }

    public struct EnqueueOutcome {
        public let flushedFrameIDs: [UInt32]
        public let shouldRequestKeyframe: Bool
        public let shouldScheduleDrain: Bool
        public let queueDepth: Int

        public init(
            flushedFrameIDs: [UInt32],
            shouldRequestKeyframe: Bool,
            shouldScheduleDrain: Bool,
            queueDepth: Int
        ) {
            self.flushedFrameIDs = flushedFrameIDs
            self.shouldRequestKeyframe = shouldRequestKeyframe
            self.shouldScheduleDrain = shouldScheduleDrain
            self.queueDepth = queueDepth
        }
    }

    private let lock = NSLock()
    public let maxPendingFrames: Int
    private var queue: [Entry] = []
    private var drainScheduled: Bool = false
    private var awaitingKeyframe: Bool = false

    public init(maxPendingFrames: Int = 3) {
        self.maxPendingFrames = max(1, maxPendingFrames)
    }

    public var pendingCount: Int {
        lock.withLock { queue.count }
    }

    public var isAwaitingKeyframe: Bool {
        lock.withLock { awaitingKeyframe }
    }

    public func enqueue(
        frameID: UInt32,
        hostTimestampUs: UInt64,
        isKeyframe: Bool = false,
        item: Item
    ) -> EnqueueOutcome {
        lock.withLock {
            // After queue flush or decode error, suppress P-frames until a fresh keyframe arrives
            if awaitingKeyframe {
                if isKeyframe {
                    awaitingKeyframe = false
                } else {
                    return EnqueueOutcome(
                        flushedFrameIDs: [frameID],
                        shouldRequestKeyframe: true,
                        shouldScheduleDrain: false,
                        queueDepth: queue.count
                    )
                }
            }

            queue.append(Entry(frameID: frameID, hostTimestampUs: hostTimestampUs, isKeyframe: isKeyframe, item: item))
            if queue.count > maxPendingFrames {
                // Keep the most recent keyframe and all frames after it if doing so reduces queue to <= maxPendingFrames
                if let latestKeyIdx = queue.lastIndex(where: { $0.isKeyframe }), latestKeyIdx > 0 {
                    let flushed = queue[0..<latestKeyIdx].map(\.frameID)
                    queue.removeFirst(latestKeyIdx)
                    let schedule = !drainScheduled
                    drainScheduled = true
                    return EnqueueOutcome(
                        flushedFrameIDs: flushed,
                        shouldRequestKeyframe: false,
                        shouldScheduleDrain: schedule,
                        queueDepth: queue.count
                    )
                }

                let flushed = queue.map(\.frameID)
                queue.removeAll(keepingCapacity: true)
                awaitingKeyframe = true
                return EnqueueOutcome(
                    flushedFrameIDs: flushed,
                    shouldRequestKeyframe: true,
                    shouldScheduleDrain: false,
                    queueDepth: 0
                )
            }
            let schedule = !drainScheduled
            drainScheduled = true
            return EnqueueOutcome(
                flushedFrameIDs: [],
                shouldRequestKeyframe: false,
                shouldScheduleDrain: schedule,
                queueDepth: queue.count
            )
        }
    }

    /// Called when hardware decoder fails on a frame.
    /// Drops any queued P-frames before the next keyframe; if no keyframe is queued, gates out future P-frames until a keyframe arrives.
    @discardableResult
    public func markDecodeError() -> (droppedFrameIDs: [UInt32], shouldRequestKeyframe: Bool) {
        lock.withLock {
            if let keyIdx = queue.lastIndex(where: { $0.isKeyframe }) {
                let dropped = queue[0..<keyIdx].map(\.frameID)
                if keyIdx > 0 {
                    queue.removeFirst(keyIdx)
                }
                awaitingKeyframe = false
                return (dropped, false)
            }
            let dropped = queue.map(\.frameID)
            queue.removeAll(keepingCapacity: true)
            awaitingKeyframe = true
            return (dropped, true)
        }
    }

    /// Pops the next queued frame for decoding, or marks drain idle when empty.
    public func popNext() -> Entry? {
        lock.withLock {
            if queue.isEmpty {
                drainScheduled = false
                return nil
            }
            return queue.removeFirst()
        }
    }

    /// Clears all pending items (e.g. on disconnect) and returns flushed frame IDs.
    @discardableResult
    public func clear() -> [UInt32] {
        lock.withLock {
            let ids = queue.map(\.frameID)
            queue.removeAll(keepingCapacity: false)
            drainScheduled = false
            awaitingKeyframe = false
            return ids
        }
    }
}
