import Foundation

public struct ReassemblyResult: Sendable {
    public struct Completed: Sendable {
        public let frame: EncodedVideoFrame
        /// From its first packet until it could be decoded.
        public let reassemblyMs: Double
    }

    /// In the order in which they have to be decoded.
    public internal(set) var completed: [Completed] = []
    /// To be sent again by the Mac.
    public internal(set) var missing: [MissingShards] = []
    public internal(set) var shouldRequestKeyframe = false
    /// Frames that will never be decoded, because they or a frame they refer to got lost for good.
    public internal(set) var abandonedFrameIDs: [UInt32] = []
}

/// Puts frames together again and hands them on in order, because each one refers to the one before.
///
/// A single lost packet per group is replaced with the help of its parity packet. Whatever else is missing is asked for
/// again, which takes one round trip, while newer frames wait. Only when that does not help either, everything up to
/// the next keyframe is given up.
public final class FrameReassembler {
    /// Smoothed, in seconds. Decides how long the answer to a repair request may take.
    public var roundTrip: TimeInterval = 0.05

    public private(set) var totalFramesDropped = 0
    public private(set) var totalFECRecoveries = 0
    public private(set) var totalFramesRepaired = 0

    private var frames: [UInt32: FrameBuffer] = [:]
    /// The newest frame that was handed on or given up. Packets of older ones come too late.
    private var newestFinished: UInt32?
    /// The newest frame of which a packet arrived.
    private var newestSeen: UInt32 = 0
    /// The Mac has sent every packet of the frames up to this one.
    private var newestAnnounced: UInt32 = 0
    /// At the beginning, and when a frame is lost for good.
    private var needsKeyframe = true
    private var lastPacketAt: TimeInterval = 0
    /// Hardly moves while nothing arrives at all. So the packets that a phone held back are late, but not lost.
    private var clock: TimeInterval = 0
    /// What became of the packets of the last second.
    private var deliveries: [(time: TimeInterval, packets: Int, lost: Int)] = []
    /// Of the last frame that arrived. Stands in for frames of which nothing is known.
    private var usualPacketCount = 1

    /// Pings alone make a packet arrive every 0.1 s.
    private static let longestUsualSilence: TimeInterval = 0.1
    /// Longer than the longest stall that was measured on a phone hotspot (1.4 s).
    private static let longestWait: TimeInterval = 2.5
    /// More frames than this are never on their way at once.
    private static let longestGap: UInt32 = 64

    public init() {}

    public func reset() {
        frames.removeAll()
        newestFinished = nil
        newestSeen = 0
        newestAnnounced = 0
        needsKeyframe = true
        lastPacketAt = 0
        deliveries.removeAll()
        usualPacketCount = 1
    }

    // MARK: - What arrives

    public func ingest(_ shard: VideoShardPacket, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        advanceClock(to: now)
        guard shard.frameID > newestFinished ?? 0 else { return ReassemblyResult() }
        newestSeen = max(newestSeen, shard.frameID)
        // Taken out while it changes, so that its packets are not copied.
        var frame = frames.removeValue(forKey: shard.frameID) ?? newBuffer(for: shard.frameID, at: now)
        if frame.add(shard, clock: clock) { totalFECRecoveries += 1 }
        frames[shard.frameID] = frame
        return takeStock(at: now)
    }

    /// The Mac says which frame it sent last. That reveals a loss which no later frame would show.
    public func hostAnnounced(latestFrameID: UInt32, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        newestAnnounced = max(newestAnnounced, latestFrameID)
        return somethingElseArrived(now: now)
    }

    /// Call for every other packet of the Mac.
    public func somethingElseArrived(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        advanceClock(to: now)
        return takeStock(at: now)
    }

    /// Call from time to time.
    public func poll(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        takeStock(at: now)
    }

    /// The decoder could not use a frame, so it cannot use the ones after it either.
    public func markAwaitingKeyframe() {
        needsKeyframe = true
    }

    /// Nothing more can be shown until a keyframe arrives.
    public var isAwaitingKeyframe: Bool { needsKeyframe && newestFinished != nil }

    public var isReceivingKeyframe: Bool { frames.values.contains(where: \.isKeyframe) }

    /// Share of the packets of the last second that did not arrive the first time, and how many there were.
    public func recentLossStats(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (lossRate: Double, sampleCount: Int) {
        deliveries.removeAll { $0.time < now - 1 }
        let packets = deliveries.reduce(0) { $0 + $1.packets }
        guard packets > 0 else { return (0, 0) }
        return (Double(deliveries.reduce(0) { $0 + $1.lost }) / Double(packets), packets)
    }

    private func advanceClock(to now: TimeInterval) {
        clock += min(max(0, now - lastPacketAt), Self.longestUsualSilence)
        lastPacketAt = max(lastPacketAt, now)
    }

    private func newBuffer(for id: UInt32, at now: TimeInterval) -> FrameBuffer {
        FrameBuffer(id: id, noticedAt: now, clock: clock)
    }

    // MARK: - Taking stock

    private func takeStock(at now: TimeInterval) -> ReassemblyResult {
        var result = ReassemblyResult()
        if needsKeyframe { dropFramesBeforeKeyframe(&result, at: now) }
        noticeMissingFrames(at: now)
        handOnCompleteFrames(&result, at: now)
        giveUpLostFrames(&result, at: now)
        result.missing = askForMissingPackets()
        return result
    }

    private var newestSent: UInt32 { max(newestSeen, newestAnnounced) }

    /// Nothing refers to what came before a keyframe.
    private func dropFramesBeforeKeyframe(_ result: inout ReassemblyResult, at now: TimeInterval) {
        if let keyframe = frames.values.filter(\.isKeyframe).map(\.id).max() {
            abandonFrames(upTo: keyframe - 1, &result, at: now)
        } else if newestSent > newestFinished ?? 0 {
            abandonFrames(upTo: newestSent, &result, at: now)
            result.shouldRequestKeyframe = true
        }
    }

    /// Makes an entry for every frame of which nothing arrived although newer ones were sent.
    private func noticeMissingFrames(at now: TimeInterval) {
        guard let oldest = needsKeyframe ? frames.keys.min() : newestFinished.map({ $0 + 1 }), oldest <= newestSent else { return }
        for id in max(oldest, newestSent - min(newestSent, Self.longestGap))...newestSent where frames[id] == nil {
            frames[id] = newBuffer(for: id, at: now)
        }
    }

    private func handOnCompleteFrames(_ result: inout ReassemblyResult, at now: TimeInterval) {
        while let id = nextToDecode, let frame = frames[id], let picture = frame.assembled() {
            // Only a keyframe leaves something behind.
            abandonFrames(upTo: id - 1, &result, at: now)
            frames.removeValue(forKey: id)
            newestFinished = id
            needsKeyframe = false
            if frame.wasAskedFor { totalFramesRepaired += 1 }
            deliveries.append((now, frame.packetCount, frame.lostCount))
            if !frame.isKeyframe { usualPacketCount = frame.packetCount }
            result.completed.append(.init(frame: picture, reassemblyMs: max(0, now - frame.noticedAt) * 1_000))
        }
    }

    private var nextToDecode: UInt32? {
        if !needsKeyframe, let next = newestFinished.map({ $0 + 1 }), frames[next]?.isComplete == true { return next }
        return frames.values.filter { $0.isKeyframe && $0.isComplete }.map(\.id).max()
    }

    private func giveUpLostFrames(_ result: inout ReassemblyResult, at now: TimeInterval) {
        // Long enough to ask twice.
        let patience = max(StreamLimits.shardInactivityTimeoutSeconds, 2.5 * roundTrip + 0.03)
        let lost = frames.values.filter {
            !$0.isComplete && (clock - $0.lastProgressAt > patience || now - $0.noticedAt > Self.longestWait)
        }
        guard let newestLost = lost.map(\.id).max() else { return }
        needsKeyframe = true
        abandonFrames(upTo: newestLost, &result, at: now)
        dropFramesBeforeKeyframe(&result, at: now)
        if !isReceivingKeyframe { result.shouldRequestKeyframe = true }
    }

    private func abandonFrames(upTo newest: UInt32, _ result: inout ReassemblyResult, at now: TimeInterval) {
        guard newest > newestFinished ?? 0 else { return }
        for frame in frames.values where frame.id <= newest {
            frames.removeValue(forKey: frame.id)
            result.abandonedFrameIDs.append(frame.id)
            if !frame.isComplete {
                totalFramesDropped += 1
                let packets = frame.packetCount > 0 ? frame.packetCount : usualPacketCount
                deliveries.append((now, packets, frame.packetCount > 0 ? frame.lostCount : packets))
            }
        }
        result.abandonedFrameIDs.sort()
        newestFinished = newest
    }

    private func askForMissingPackets() -> [MissingShards] {
        let answerTakes = 1.25 * roundTrip + 0.01
        return frames.keys.sorted().compactMap { id in
            let wasSentCompletely = id < newestSeen || id <= newestAnnounced
            return frames[id]?.askForMissing(everything: wasSentCompletely, clock: clock, repeatAfter: answerTakes)
        }
    }
}

/// What has arrived of one frame, which may be nothing.
private struct FrameBuffer {
    let id: UInt32
    let noticedAt: TimeInterval
    /// On the clock of the reassembler, like all other times here.
    private(set) var lastProgressAt: TimeInterval
    /// When each data packet was asked for last. `everything` stands for the whole frame.
    private var askedAt: [Int: TimeInterval] = [:]
    private static let everything = -1

    /// Any packet of the frame, because each one describes it.
    private var sample: VideoShardPacket?
    private var data: [Data?] = []
    private var parity: [Int: Data] = [:]
    private var arrivedCount = 0
    private var newestGroup = 0
    /// Data packets that did not arrive the first time, whatever became of them.
    private var lost: Set<Int> = []

    init(id: UInt32, noticedAt: TimeInterval, clock: TimeInterval) {
        self.id = id
        self.noticedAt = noticedAt
        lastProgressAt = clock
    }

    var isKeyframe: Bool { sample?.isKeyframe ?? false }
    var isComplete: Bool { sample != nil && arrivedCount == data.count }
    var wasAskedFor: Bool { !askedAt.isEmpty }
    /// 0 while nothing has arrived.
    var packetCount: Int { data.count }
    var lostCount: Int {
        askedAt[Self.everything] == nil ? data.indices.filter { data[$0] == nil || lost.contains($0) }.count : data.count
    }

    /// Returns true when a lost packet could be replaced with the help of this one.
    mutating func add(_ shard: VideoShardPacket, clock: TimeInterval) -> Bool {
        lastProgressAt = clock
        if sample == nil {
            sample = shard
            data = Array(repeating: nil, count: Int(shard.totalDataShards))
        }
        newestGroup = max(newestGroup, shard.group)
        if shard.isParity {
            parity[shard.group] = shard.payload
        } else if data.indices.contains(Int(shard.index)), data[Int(shard.index)] == nil {
            data[Int(shard.index)] = shard.payload
            arrivedCount += 1
        }
        return replaceLostPacket(ofGroup: shard.group)
    }

    private mutating func replaceLostPacket(ofGroup group: Int) -> Bool {
        guard let parity = parity[group], let size = (sample?.groupSize).map(Int.init) else { return false }
        let range = min(group * size, data.count)..<min((group + 1) * size, data.count)
        let missing = range.filter { data[$0] == nil }
        guard missing.count == 1, let replacement = XORParity.recover(from: parity, others: range.compactMap { data[$0] }) else { return false }
        data[missing[0]] = replacement
        lost.insert(missing[0])
        arrivedCount += 1
        return true
    }

    func assembled() -> EncodedVideoFrame? {
        guard isComplete, let sample else { return nil }
        return EncodedVideoFrame(
            frameID: sample.frameID,
            timestampUs: sample.timestampUs,
            codec: sample.codec,
            isKeyframe: sample.isKeyframe,
            width: sample.width,
            height: sample.height,
            ackedInputID: sample.ackedInputID,
            encodeTimeUs: sample.encodeTimeUs,
            payload: data.reduce(into: Data(capacity: data.count * FrameChunker.maxShardPayloadBytes)) { $0.append($1 ?? Data()) }
        )
    }

    /// - Parameter everything: the Mac has sent the whole frame. Otherwise only groups that are over count, because their
    ///   parity packet comes last and may still replace a lost one.
    mutating func askForMissing(everything: Bool, clock: TimeInterval, repeatAfter: TimeInterval) -> MissingShards? {
        func isDue(_ key: Int) -> Bool {
            guard let last = [askedAt[key], askedAt[Self.everything]].compactMap({ $0 }).max() else { return true }
            return clock - last >= repeatAfter
        }
        guard let sample else {
            guard everything, isDue(Self.everything) else { return nil }
            askedAt[Self.everything] = clock
            return MissingShards(frameID: id)
        }
        let missing = data.indices.filter {
            let group = $0 / Int(sample.groupSize)
            return data[$0] == nil && (everything || group < newestGroup || parity[group] != nil) && isDue($0)
        }.prefix(Int(UInt8.max))
        guard !missing.isEmpty else { return nil }
        missing.forEach { askedAt[$0] = clock }
        lost.formUnion(missing)
        return MissingShards(frameID: id, dataIndexes: missing.map { UInt16($0) })
    }
}
