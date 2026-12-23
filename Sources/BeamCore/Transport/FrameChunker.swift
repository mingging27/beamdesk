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

public struct VideoShardPacket: Sendable, Equatable {
    public let frameID: UInt32
    public let timestampUs: UInt64
    public let codec: VideoCodec
    public let isKeyframe: Bool
    public let isParity: Bool
    public let groupIndex: UInt8
    public let shardIndexInGroup: UInt8
    public let groupDataCount: UInt8
    public let totalDataShards: UInt16
    public let width: UInt16
    public let height: UInt16
    public let ackedInputID: UInt32
    public let encodeTimeUs: UInt32
    public let payload: Data

    public static let headerSize = 31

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
        out.append(groupIndex)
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
              let totalDataShards = data.readBigEndianUInt16(at: 17),
              let width = data.readBigEndianUInt16(at: 19),
              let height = data.readBigEndianUInt16(at: 21),
              let ackedInputID = data.readBigEndianUInt32(at: 23),
              let encodeTimeUs = data.readBigEndianUInt32(at: 27) else {
            return nil
        }
        let flags = data[s + 13]
        let isKeyframe = (flags & (1 << 0)) != 0
        let codec: VideoCodec = (flags & (1 << 1)) != 0 ? .hevc : .h264
        let isParity = (flags & (1 << 2)) != 0
        let groupIndex = data[s + 14]
        let shardIndexInGroup = data[s + 15]
        let groupDataCount = data[s + 16]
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

        var groupIdx: UInt8 = 0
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
    /// Frame IDs abandoned/expired during this ingest so the client can advance cumulative UDP ACK without stalling the sender.
    public let droppedFrameIDs: [UInt32]

    public init(
        completedFrame: EncodedVideoFrame?,
        shouldRequestKeyframe: Bool,
        recoveredViaFEC: Bool = false,
        reassemblyMs: Double = 0,
        droppedFrameIDs: [UInt32] = []
    ) {
        self.completedFrame = completedFrame
        self.shouldRequestKeyframe = shouldRequestKeyframe
        self.recoveredViaFEC = recoveredViaFEC
        self.reassemblyMs = reassemblyMs
        self.droppedFrameIDs = droppedFrameIDs
    }
}

/// Low-latency frame reassembler with 0ms XOR-FEC single-loss recovery.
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
        var groups: [UInt8: GroupBuffer] = [:]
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
    /// Scales with the sender's in-flight frame limit (up to 14 frames at 200ms/60fps + jitter margin).
    public var maxBufferedFrames: Int = 20
    private let maxFrameAgeSeconds: TimeInterval = 0.12

    public private(set) var totalShardsReceived: Int = 0
    public private(set) var totalFramesCompleted: Int = 0
    public private(set) var totalFramesDropped: Int = 0
    public private(set) var totalFECRecoveries: Int = 0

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
    }

    public func ingest(_ shard: VideoShardPacket, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReassemblyResult {
        totalShardsReceived += 1

        if hasCompletedAnyFrame && shard.frameID <= lastCompletedFrameID {
            return ReassemblyResult(completedFrame: nil, shouldRequestKeyframe: false)
        }

        var droppedIDs = pruneExpiredFrames(currentFrameID: shard.frameID, now: now)
        var droppedAny = !droppedIDs.isEmpty

        var frame = activeFrames[shard.frameID] ?? FrameBuffer(
            frameID: shard.frameID,
            timestampUs: shard.timestampUs,
            codec: shard.codec,
            isKeyframe: shard.isKeyframe,
            totalDataShards: Int(shard.totalDataShards),
            width: shard.width,
            height: shard.height,
            ackedInputID: shard.ackedInputID,
            encodeTimeUs: shard.encodeTimeUs,
            createdAt: now
        )

        var group = frame.groups[shard.groupIndex] ?? GroupBuffer(expectedDataCount: Int(shard.groupDataCount))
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
                for oldID in olderIDs { activeFrames.removeValue(forKey: oldID) }
            }
            activeFrames.removeValue(forKey: shard.frameID)
            lastCompletedFrameID = shard.frameID
            hasCompletedAnyFrame = true
            totalFramesCompleted += 1
            return ReassemblyResult(
                completedFrame: completed,
                shouldRequestKeyframe: droppedAny && !completed.isKeyframe,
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

    private func pruneExpiredFrames(currentFrameID: UInt32, now: TimeInterval) -> [UInt32] {
        let expired = activeFrames.filter { id, buf in
            (now - buf.createdAt) > maxFrameAgeSeconds || (currentFrameID > id + UInt32(maxBufferedFrames))
        }.map(\.key).sorted()

        for id in expired {
            activeFrames.removeValue(forKey: id)
            totalFramesDropped += 1
        }
        return expired
    }

    public var estimatedLossRate: Double {
        let total = totalFramesCompleted + totalFramesDropped
        guard total > 0 else { return 0 }
        return Double(totalFramesDropped) / Double(total)
    }
}
