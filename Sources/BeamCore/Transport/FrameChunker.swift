import Foundation

/// Encoded video frame ready to be chunked into MTU-safe UDP shards with optional 0ms XOR-FEC.
public struct EncodedVideoFrame: Sendable, Equatable {
    public let frameID: UInt32
    public let timestampUs: UInt64
    public let codec: VideoCodec
    public let isKeyframe: Bool
    public let width: UInt16
    public let height: UInt16
    /// Input ID processed on Mac immediately before this frame was captured (`0` if none).
    public let ackedInputID: UInt32
    /// Mac VideoToolbox encode duration in microseconds.
    public let encodeTimeUs: UInt32
    /// Parameter-set-prefixed AVCC/HVCC bitstream ready for VideoToolbox decoding.
    public let payload: Data

    public init(
        frameID: UInt32,
        timestampUs: UInt64,
        codec: VideoCodec,
        isKeyframe: Bool,
        width: UInt16,
        height: UInt16,
        ackedInputID: UInt32 = 0,
        encodeTimeUs: UInt32 = 0,
        payload: Data
    ) {
        self.frameID = frameID
        self.timestampUs = timestampUs
        self.codec = codec
        self.isKeyframe = isKeyframe
        self.width = width
        self.height = height
        self.ackedInputID = ackedInputID
        self.encodeTimeUs = encodeTimeUs
        self.payload = payload
    }
}

/// Wire shard header (32 bytes, protocolVersion 3, with 16-bit `groupIndex` for large keyframes).
public struct VideoShardPacket: Sendable, Equatable {
    public let frameID: UInt32
    public let timestampUs: UInt64
    public let codec: VideoCodec
    public let isKeyframe: Bool
    public let isParity: Bool
    public let groupIndex: UInt16
    public let shardIndexInGroup: UInt8
    public let groupDataCount: UInt8
    public let totalDataShards: UInt16
    public let width: UInt16
    public let height: UInt16
    public let ackedInputID: UInt32
    public let encodeTimeUs: UInt32
    public let payload: Data

    public static let headerSize = 32

    public func encodeInner() -> Data {
        var out = Data(capacity: Self.headerSize + payload.count)
        out.append(InnerPayloadType.videoShard.rawValue)
        out.appendBigEndian(frameID)
        out.appendBigEndian(timestampUs)
        var flags: UInt8 = 0
        if isKeyframe { flags |= 1 << 0 }
        if codec == .hevc { flags |= 1 << 1 }
        if isParity { flags |= 1 << 2 }
        out.append(flags)
        out.appendBigEndian(groupIndex)
        out.append(shardIndexInGroup)
        out.append(groupDataCount)
        out.appendBigEndian(totalDataShards)
        out.appendBigEndian(width)
        out.appendBigEndian(height)
        out.appendBigEndian(ackedInputID)
        out.appendBigEndian(encodeTimeUs)
        out.append(payload)
        return out
    }

    public static func decodeInner(_ data: Data) -> VideoShardPacket? {
        guard data.count >= Self.headerSize else { return nil }
        let s = data.startIndex
        guard data[s] == InnerPayloadType.videoShard.rawValue,
              let frameID = data.readBigEndianUInt32(at: 1),
              let timestampUs = data.readBigEndianUInt64(at: 5),
              let groupIndex = data.readBigEndianUInt16(at: 14),
              let totalDataShards = data.readBigEndianUInt16(at: 18),
              let width = data.readBigEndianUInt16(at: 20),
              let height = data.readBigEndianUInt16(at: 22),
              let ackedInputID = data.readBigEndianUInt32(at: 24),
              let encodeTimeUs = data.readBigEndianUInt32(at: 28) else {
            return nil
        }
        let flags = data[s + 13]
        let isKeyframe = (flags & (1 << 0)) != 0
        let codec: VideoCodec = (flags & (1 << 1)) != 0 ? .hevc : .h264
        let isParity = (flags & (1 << 2)) != 0
        let shardIndexInGroup = data[s + 16]
        let groupDataCount = data[s + 17]
        let payload = data.subdata(in: (s + Self.headerSize)..<data.endIndex)
        return VideoShardPacket(
            frameID: frameID,
            timestampUs: timestampUs,
            codec: codec,
            isKeyframe: isKeyframe,
            isParity: isParity,
            groupIndex: groupIndex,
            shardIndexInGroup: shardIndexInGroup,
            groupDataCount: groupDataCount,
            totalDataShards: totalDataShards,
            width: width,
            height: height,
            ackedInputID: ackedInputID,
            encodeTimeUs: encodeTimeUs,
            payload: payload
        )
    }
}

/// Splits an encoded video frame into MTU-safe UDP shards and optionally generates 0ms XOR-FEC parity shards.
public enum FrameChunker {
    public static let maxShardPayloadBytes = 1072

    public static func chunk(
        frame: EncodedVideoFrame,
        fecEnabled: Bool,
        fecGroupSize: Int = 8
    ) -> [VideoShardPacket] {
        let clampedGroupSize = max(2, min(16, fecGroupSize))
        let totalBytes = frame.payload.count
        guard totalBytes > 0 else { return [] }

        var dataShards: [Data] = []
        var offset = 0
        while offset < totalBytes {
            let end = min(offset + maxShardPayloadBytes, totalBytes)
            let start = frame.payload.startIndex + offset
            let slice = frame.payload.subdata(in: start..<(frame.payload.startIndex + end))
            dataShards.append(slice)
            offset = end
        }

        let totalDataShards = UInt16(min(dataShards.count, Int(UInt16.max)))
        var packets: [VideoShardPacket] = []
        packets.reserveCapacity(dataShards.count + (fecEnabled ? (dataShards.count / clampedGroupSize + 1) : 0))

        var groupIdx: UInt16 = 0
        var i = 0
        while i < dataShards.count {
            let groupEnd = min(i + clampedGroupSize, dataShards.count)
            let groupSlice = Array(dataShards[i..<groupEnd])
            let groupCount = UInt8(groupSlice.count)

            for (localIdx, shardData) in groupSlice.enumerated() {
                packets.append(
                    VideoShardPacket(
                        frameID: frame.frameID,
                        timestampUs: frame.timestampUs,
                        codec: frame.codec,
                        isKeyframe: frame.isKeyframe,
                        isParity: false,
                        groupIndex: groupIdx,
                        shardIndexInGroup: UInt8(localIdx),
                        groupDataCount: groupCount,
                        totalDataShards: totalDataShards,
                        width: frame.width,
                        height: frame.height,
                        ackedInputID: frame.ackedInputID,
                        encodeTimeUs: frame.encodeTimeUs,
                        payload: shardData
                    )
                )
            }

            if fecEnabled && groupSlice.count >= 1 {
                let parityPayload = computeXORParity(for: groupSlice)
                packets.append(
                    VideoShardPacket(
                        frameID: frame.frameID,
                        timestampUs: frame.timestampUs,
                        codec: frame.codec,
                        isKeyframe: frame.isKeyframe,
                        isParity: true,
                        groupIndex: groupIdx,
                        shardIndexInGroup: groupCount,
                        groupDataCount: groupCount,
                        totalDataShards: totalDataShards,
                        width: frame.width,
                        height: frame.height,
                        ackedInputID: frame.ackedInputID,
                        encodeTimeUs: frame.encodeTimeUs,
                        payload: parityPayload
                    )
                )
            }

            i = groupEnd
            groupIdx &+= 1
        }
        return packets
    }

    private static func computeXORParity(for shards: [Data]) -> Data {
        let maxLen = shards.map(\.count).max() ?? 0
        var xorLength: UInt16 = 0
        var xorBytes = [UInt8](repeating: 0, count: maxLen)

        for shard in shards {
            xorLength ^= UInt16(shard.count)
            shard.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for idx in 0..<shard.count {
                    xorBytes[idx] ^= base[idx]
                }
            }
        }

        var out = Data(capacity: 2 + maxLen)
        out.appendBigEndian(xorLength)
        out.append(contentsOf: xorBytes)
        return out
    }
}

public struct ReassemblyResult: Sendable {
    public let completedFrame: EncodedVideoFrame?
    public let shouldRequestKeyframe: Bool
    public let recoveredViaFEC: Bool
    public let reassemblyMs: Double
    /// Frame IDs abandoned/expired due to missing shards or host-notice gap.
    public let droppedFrameIDs: [UInt32]
    /// Completed P-frame ID suppressed because a prior reference frame was lost (`awaitingKeyframe == true`).
    public let suppressedFrameID: UInt32?

    public var allAbandonedFrameIDs: [UInt32] {
        if let sup = suppressedFrameID {
            return droppedFrameIDs + [sup]
        }
        return droppedFrameIDs
    }

    public init(
        completedFrame: EncodedVideoFrame?,
        shouldRequestKeyframe: Bool,
        recoveredViaFEC: Bool = false,
        reassemblyMs: Double = 0,
        droppedFrameIDs: [UInt32] = [],
        suppressedFrameID: UInt32? = nil
    ) {
        self.completedFrame = completedFrame
        self.shouldRequestKeyframe = shouldRequestKeyframe
        self.recoveredViaFEC = recoveredViaFEC
        self.reassemblyMs = reassemblyMs
        self.droppedFrameIDs = droppedFrameIDs
        self.suppressedFrameID = suppressedFrameID
    }
}

/// Low-latency frame reassembler with:
/// - 0ms XOR-FEC single-loss recovery (`UInt16` group indices for 300KB+ keyframes)
/// - Last-shard inactivity timeout (allows 150KB/300KB keyframes to complete at 5 Mbps with 0% loss)
/// - Reference-loss P-frame suppression (keeps last clean image until a fresh keyframe arrives)
/// - Recent 1-second sliding loss rate (detects total loss within 1s even after 10 minutes of clean frames)
/// - Last-frame loss detection via host `LatestFrameNoticePacket` reconciliation + stalled-frame polling
public final class FrameReassembler {
    private struct GroupBuffer {
        let expectedDataCount: Int
        var dataShards: [UInt8: Data] = [:]
        var parityShard: Data?
        var recovered = false

        var isComplete: Bool {
            dataShards.count == expectedDataCount
        }

        mutating func tryRecoverMissingShard() -> Bool {
            guard !isComplete,
                  dataShards.count == expectedDataCount - 1,
                  let parity = parityShard,
                  parity.count >= 2,
                  let parityLenXOR = parity.readBigEndianUInt16(at: 0) else {
                return false
            }

            var missingIndex: UInt8?
            for idx in 0..<UInt8(expectedDataCount) {
                if dataShards[idx] == nil {
                    missingIndex = idx
                    break
                }
            }
            guard let missing = missingIndex else { return false }

            var recoveredLength = parityLenXOR
            for (_, shard) in dataShards {
                recoveredLength ^= UInt16(shard.count)
            }
            let targetLen = Int(recoveredLength)
            guard targetLen <= parity.count - 2 else { return false }

            var recoveredBytes = [UInt8](repeating: 0, count: targetLen)
            let pStart = parity.startIndex + 2
            for b in 0..<targetLen {
                recoveredBytes[b] = parity[pStart + b]
            }
            for (_, shard) in dataShards {
                let limit = min(targetLen, shard.count)
                shard.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for b in 0..<limit {
                        recoveredBytes[b] ^= base[b]
                    }
                }
            }

            dataShards[missing] = Data(recoveredBytes)
            recovered = true
            return true
        }
    }

    private struct FrameBuffer {
        let frameID: UInt32
        let timestampUs: UInt64
        let codec: VideoCodec
        let isKeyframe: Bool
        let totalDataShards: Int
        let width: UInt16
        let height: UInt16
        let ackedInputID: UInt32
        let encodeTimeUs: UInt32
        let createdAt: TimeInterval
        var lastShardReceivedAt: TimeInterval
        var groups: [UInt16: GroupBuffer] = [:]
        var usedFEC = false

        var receivedDataCount: Int {
            groups.values.reduce(0) { $0 + $1.dataShards.count }
        }

        func assembleIfComplete() -> EncodedVideoFrame? {
            guard receivedDataCount == totalDataShards else { return nil }
            let sortedGroupKeys = groups.keys.sorted()
            var assembled = Data()
            for gKey in sortedGroupKeys {
                guard let group = groups[gKey], group.isComplete else { return nil }
                for idx in 0..<UInt8(group.expectedDataCount) {
                    guard let shard = group.dataShards[idx] else { return nil }
                    assembled.append(shard)
                }
            }
            return EncodedVideoFrame(
                frameID: frameID,
                timestampUs: timestampUs,
                codec: codec,
                isKeyframe: isKeyframe,
                width: width,
                height: height,
                ackedInputID: ackedInputID,
                encodeTimeUs: encodeTimeUs,
                payload: assembled
            )
        }
    }

    private var activeFrames: [UInt32: FrameBuffer] = [:]
    private var lastCompletedFrameID: UInt32 = 0
    private var hasCompletedAnyFrame = false
    private var awaitingKeyframe: Bool = false

    /// Scales with the sender's in-flight frame limit (up to 14 frames at 200ms/60fps + jitter margin).
    public var maxBufferedFrames: Int = 20
    /// Inactivity timeout measured ONLY when OTHER packets are still arriving while this frame has no progress
    /// (prevents discarding in-progress partial frames during whole-link cellular hotspot stalls).
    public var maxShardInactivitySeconds: TimeInterval = StreamLimits.shardInactivityTimeoutSeconds
    /// Absolute age safety ceiling (above maximum 1.4s hotspot stall).
    public var maxAbsoluteFrameAgeSeconds: TimeInterval = 2.5
    /// Grace delay before declaring a missing host-announced latest frame lost.
    public var missingFrameGraceSeconds: TimeInterval = StreamLimits.shardInactivityTimeoutSeconds

    // Recent 1-second sliding window of frame delivery outcomes
    private var recentOutcomes: [(time: TimeInterval, dropped: Bool)] = []
    private var lastClockTime: TimeInterval = 0
    /// Most recent time ANY packet (video shard or LatestFrameNotice) arrived over UDP.
    private var lastAnyPacketReceivedAt: TimeInterval = 0

    // Tracks host's announced latest frame when we haven't completed it yet
    private var pendingGapTargetFrameID: UInt32 = 0
    private var pendingGapFirstSeenAt: TimeInterval? = nil

    public private(set) var totalShardsReceived: Int = 0
    public private(set) var totalFramesCompleted: Int = 0
    public private(set) var totalFramesDropped: Int = 0
    public private(set) var totalFECRecoveries: Int = 0

    public var isAwaitingKeyframe: Bool { awaitingKeyframe }

    public init(maxBufferedFrames: Int = 20) {
        self.maxBufferedFrames = max(4, maxBufferedFrames)
    }

    public func updateMaxBufferedFrames(forInFlightLimit limit: Int) {
        self.maxBufferedFrames = max(16, limit + 4)
    }

    public func reset() {
        activeFrames.removeAll()
        lastCompletedFrameID = 0
        hasCompletedAnyFrame = false
        awaitingKeyframe = false
        recentOutcomes.removeAll()
        lastAnyPacketReceivedAt = 0
        pendingGapTargetFrameID = 0
        pendingGapFirstSeenAt = nil
    }

    /// True if a keyframe is currently being assembled and has received a shard recently.
    public func isReceivingKeyframe(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let activityRef = max(lastAnyPacketReceivedAt, now)
        for buf in activeFrames.values where buf.isKeyframe {
            // Either shards are actively arriving, or the whole link is paused (< maxAbsoluteFrameAgeSeconds)
            let progressGap = max(0, lastAnyPacketReceivedAt - buf.lastShardReceivedAt)
            if progressGap <= maxShardInactivitySeconds && (activityRef - buf.createdAt) <= maxAbsoluteFrameAgeSeconds {
                return true
            }
        }
        return false
    }

    /// Forces reference-loss gating (e.g. after client decode error) so subsequent P-frames wait for a keyframe.
    public func markAwaitingKeyframe() {
        awaitingKeyframe = true
    }

    public func ingest(_ shard: VideoShardPacket, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        totalShardsReceived += 1
        lastClockTime = max(lastClockTime, now)
        lastAnyPacketReceivedAt = max(lastAnyPacketReceivedAt, now)

        if hasCompletedAnyFrame && shard.frameID <= lastCompletedFrameID {
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }

        var droppedIDs = pruneExpiredFrames(currentFrameID: shard.frameID, now: now)
        var droppedAny = !droppedIDs.isEmpty
        if droppedAny {
            awaitingKeyframe = true
        }

        // Remove from dictionary before mutating to avoid Copy-on-Write dictionary copies on every shard.
        var frame = activeFrames.removeValue(forKey: shard.frameID) ?? FrameBuffer(
            frameID: shard.frameID,
            timestampUs: shard.timestampUs,
            codec: shard.codec,
            isKeyframe: shard.isKeyframe,
            totalDataShards: Int(shard.totalDataShards),
            width: shard.width,
            height: shard.height,
            ackedInputID: shard.ackedInputID,
            encodeTimeUs: shard.encodeTimeUs,
            createdAt: now,
            lastShardReceivedAt: now
        )
        frame.lastShardReceivedAt = now

        var group = frame.groups.removeValue(forKey: shard.groupIndex) ?? GroupBuffer(expectedDataCount: Int(shard.groupDataCount))
        if shard.isParity {
            group.parityShard = shard.payload
        } else {
            group.dataShards[shard.shardIndexInGroup] = shard.payload
        }

        if group.tryRecoverMissingShard() {
            frame.usedFEC = true
            totalFECRecoveries += 1
        }
        frame.groups[shard.groupIndex] = group

        if let completed = frame.assembleIfComplete() {
            let usedFEC = frame.usedFEC
            let reassemblyMs = max(0, (now - frame.createdAt) * 1_000.0)

            let olderIDs = activeFrames.keys.filter { $0 < shard.frameID }.sorted()
            if !olderIDs.isEmpty {
                totalFramesDropped += olderIDs.count
                droppedAny = true
                droppedIDs.append(contentsOf: olderIDs)
                for oldID in olderIDs {
                    activeFrames.removeValue(forKey: oldID)
                    recordOutcome(dropped: true, at: now)
                }
            }

            // Detect completely lost intermediate frames (zero shards received) between lastCompletedFrameID and completed.frameID
            if hasCompletedAnyFrame && completed.frameID > lastCompletedFrameID + 1 {
                let alreadyAccounted = Set(droppedIDs)
                let missingStart = lastCompletedFrameID + 1
                let missingEnd = completed.frameID - 1
                if missingStart <= missingEnd {
                    let missingCount = min(64, Int(missingEnd - missingStart + 1))
                    var hadUnaccountedGap = false
                    for offset in 0..<missingCount {
                        let mid = missingStart + UInt32(offset)
                        if !alreadyAccounted.contains(mid) {
                            totalFramesDropped += 1
                            recordOutcome(dropped: true, at: now)
                            hadUnaccountedGap = true
                        }
                    }
                    if hadUnaccountedGap {
                        droppedAny = true
                    }
                }
            }

            lastCompletedFrameID = completed.frameID
            hasCompletedAnyFrame = true
            totalFramesCompleted += 1
            recordOutcome(dropped: false, at: now)

            if completed.frameID >= pendingGapTargetFrameID {
                pendingGapTargetFrameID = 0
                pendingGapFirstSeenAt = nil
            }

            if completed.isKeyframe {
                awaitingKeyframe = false
                return ReassemblyResult(
                    completedFrame: completed,
                    shouldRequestKeyframe: false,
                    recoveredViaFEC: usedFEC,
                    reassemblyMs: reassemblyMs,
                    droppedFrameIDs: droppedIDs
                )
            }

            // Reference frame was lost (or already waiting for keyframe):
            // Suppress P-frame decoding and preserve the last clean displayed image until a keyframe arrives!
            if droppedAny || awaitingKeyframe {
                awaitingKeyframe = true
                return ReassemblyResult(
                    completedFrame: nil,
                    shouldRequestKeyframe: true,
                    recoveredViaFEC: usedFEC,
                    reassemblyMs: reassemblyMs,
                    droppedFrameIDs: droppedIDs,
                    suppressedFrameID: completed.frameID
                )
            }

            return ReassemblyResult(
                completedFrame: completed,
                shouldRequestKeyframe: false,
                recoveredViaFEC: usedFEC,
                reassemblyMs: reassemblyMs,
                droppedFrameIDs: droppedIDs
            )
        }

        activeFrames[shard.frameID] = frame
        return ReassemblyResult(
            completedFrame: nil,
            shouldRequestKeyframe: droppedAny,
            droppedFrameIDs: droppedIDs
        )
    }

    /// Expires partial frames ONLY when OTHER packets have continued arriving for `> maxShardInactivitySeconds`
    /// while that frame made no progress (never discards an in-progress frame during a whole-link hotspot stall).
    public func pollStalledFrames(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        lastClockTime = max(lastClockTime, now)
        let expired = activeFrames.filter { _, buf in
            let otherTrafficMovedOn = (lastAnyPacketReceivedAt - buf.lastShardReceivedAt) > maxShardInactivitySeconds
            let absoluteAgeExceeded = (now - buf.createdAt) > maxAbsoluteFrameAgeSeconds
            return otherTrafficMovedOn || absoluteAgeExceeded
        }.map(\.key).sorted()

        guard !expired.isEmpty else {
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }
        for id in expired {
            activeFrames.removeValue(forKey: id)
            totalFramesDropped += 1
            recordOutcome(dropped: true, at: now)
        }
        awaitingKeyframe = true
        return ReassemblyResult(
            completedFrame: nil,
            shouldRequestKeyframe: true,
            droppedFrameIDs: expired
        )
    }

    /// Reconciles host's periodically announced latest `frameID` against iPad's reassembler state.
    /// Detects last-frame loss (even when ALL shards of the final frame vanished before screen froze) well within 1s.
    public func reconcileLatestHostFrame(
        hostLatestFrameID: UInt32,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ReassemblyResult {
        lastClockTime = max(lastClockTime, now)
        lastAnyPacketReceivedAt = max(lastAnyPacketReceivedAt, now)
        guard hostLatestFrameID != 0 else {
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }

        if hasCompletedAnyFrame && hostLatestFrameID <= lastCompletedFrameID {
            pendingGapTargetFrameID = 0
            pendingGapFirstSeenAt = nil
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }

        // If shards for the target frame are actively trickling in, do not declare loss prematurely
        if let active = activeFrames[hostLatestFrameID],
           (lastAnyPacketReceivedAt - active.lastShardReceivedAt) <= maxShardInactivitySeconds {
            pendingGapTargetFrameID = hostLatestFrameID
            pendingGapFirstSeenAt = nil
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }

        // Track grace period when we haven't received shards of `hostLatestFrameID` yet
        if pendingGapTargetFrameID != hostLatestFrameID {
            pendingGapTargetFrameID = hostLatestFrameID
            pendingGapFirstSeenAt = now
            // If a partial frame already fell > 0.16s behind arriving notices, expire immediately!
            let alreadyStalled = activeFrames[hostLatestFrameID].map { (lastAnyPacketReceivedAt - $0.lastShardReceivedAt) > maxShardInactivitySeconds } ?? false
            if !alreadyStalled {
                return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
            }
        }

        let firstSeen = pendingGapFirstSeenAt ?? now
        let stalledPartial = activeFrames[hostLatestFrameID].map { (lastAnyPacketReceivedAt - $0.lastShardReceivedAt) > maxShardInactivitySeconds } ?? false
        guard stalledPartial || (now - firstSeen) >= missingFrameGraceSeconds else {
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }

        // Confirmed missing/stalled latest frame -> abandon up to hostLatestFrameID and request keyframe!
        var dropped: [UInt32] = []
        let staleActive = activeFrames.keys.filter { $0 <= hostLatestFrameID }.sorted()
        for id in staleActive {
            activeFrames.removeValue(forKey: id)
            totalFramesDropped += 1
            recordOutcome(dropped: true, at: now)
            dropped.append(id)
        }

        let missingStart = hasCompletedAnyFrame ? (lastCompletedFrameID + 1) : hostLatestFrameID
        if missingStart <= hostLatestFrameID {
            let droppedSet = Set(dropped)
            let span = min(64, Int(hostLatestFrameID - missingStart + 1))
            for i in 0..<span {
                let fid = missingStart + UInt32(i)
                if !droppedSet.contains(fid) {
                    totalFramesDropped += 1
                    recordOutcome(dropped: true, at: now)
                    dropped.append(fid)
                }
            }
        }
        dropped.sort()

        awaitingKeyframe = true
        lastCompletedFrameID = max(lastCompletedFrameID, hostLatestFrameID)
        hasCompletedAnyFrame = true
        pendingGapTargetFrameID = 0
        pendingGapFirstSeenAt = nil

        return ReassemblyResult(
            completedFrame: nil,
            shouldRequestKeyframe: true,
            droppedFrameIDs: dropped
        )
    }

    private func pruneExpiredFrames(currentFrameID: UInt32, now: TimeInterval) -> [UInt32] {
        let expired = activeFrames.filter { id, buf in
            // Only expire by shard inactivity when OTHER packets (different frameID) are arriving while this frame stalls
            let otherFrameArriving = (id != currentFrameID)
            let shardInactivityExceeded = otherFrameArriving && ((lastAnyPacketReceivedAt - buf.lastShardReceivedAt) > maxShardInactivitySeconds)
            let absoluteAgeExceeded = (now - buf.createdAt) > maxAbsoluteFrameAgeSeconds
            let windowExceeded = (currentFrameID > id + UInt32(maxBufferedFrames))
            return shardInactivityExceeded || absoluteAgeExceeded || windowExceeded
        }.map(\.key).sorted()

        for id in expired {
            activeFrames.removeValue(forKey: id)
            totalFramesDropped += 1
            recordOutcome(dropped: true, at: now)
        }
        return expired
    }

    private func recordOutcome(dropped: Bool, at now: TimeInterval) {
        recentOutcomes.append((time: now, dropped: dropped))
        pruneRecentOutcomes(now: now)
    }

    private func pruneRecentOutcomes(now: TimeInterval) {
        let cutoff = now - 1.0
        if let firstValid = recentOutcomes.firstIndex(where: { $0.time >= cutoff }) {
            if firstValid > 0 {
                recentOutcomes.removeFirst(firstValid)
            }
        } else if !recentOutcomes.isEmpty {
            recentOutcomes.removeAll(keepingCapacity: true)
        }
    }

    /// Recent 1-second sliding frame loss rate (`[0.0, 1.0]`) along with sample count in the 1s window.
    public func recentLossStats(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (lossRate: Double, sampleCount: Int) {
        let evalTime = max(now, lastClockTime)
        pruneRecentOutcomes(now: evalTime)
        guard !recentOutcomes.isEmpty else { return (0, 0) }
        let dropped = recentOutcomes.reduce(0) { $0 + ($1.dropped ? 1 : 0) }
        return (Double(dropped) / Double(recentOutcomes.count), recentOutcomes.count)
    }

    /// Recent 1-second sliding frame loss rate (`[0.0, 1.0]`).
    public func recentLossRate(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        recentLossStats(now: now).lossRate
    }

    /// Recent 1-second loss rate evaluated at the most recent activity timestamp.
    public var estimatedLossRate: Double {
        recentLossRate(now: lastClockTime)
    }
}
