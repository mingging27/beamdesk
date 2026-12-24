import Foundation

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
