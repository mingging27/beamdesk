import Foundation

/// Splits an encoded video frame into MTU-safe UDP packets and adds one parity packet per group, which replaces any one
/// lost packet of that group.
public enum FrameChunker {
    public static let maxShardPayloadBytes = 1072

    public static func chunk(
        frame: EncodedVideoFrame,
        fecEnabled: Bool,
        fecGroupSize: Int = 8
    ) -> [VideoShardPacket] {
        let groupSize = max(2, min(16, fecGroupSize))
        let pieces = stride(from: frame.payload.startIndex, to: frame.payload.endIndex, by: maxShardPayloadBytes).map {
            frame.payload.subdata(in: $0..<min($0 + maxShardPayloadBytes, frame.payload.endIndex))
        }
        func packet(_ index: Int, isParity: Bool, _ payload: Data) -> VideoShardPacket {
            VideoShardPacket(
                of: frame,
                index: UInt16(index),
                isParity: isParity,
                groupSize: UInt8(groupSize),
                totalDataShards: UInt16(pieces.count),
                payload: payload
            )
        }

        var packets: [VideoShardPacket] = []
        packets.reserveCapacity(pieces.count + pieces.count / groupSize + 1)
        for start in stride(from: 0, to: pieces.count, by: groupSize) {
            let group = start..<min(start + groupSize, pieces.count)
            packets += group.map { packet($0, isParity: false, pieces[$0]) }
            if fecEnabled {
                packets.append(packet(start / groupSize, isParity: true, XORParity.of(pieces[group])))
            }
        }
        return packets
    }
}

/// Layout: `[XOR of all lengths:2][XOR of all payloads, padded with zeros]`.
enum XORParity {
    static func of(_ shards: ArraySlice<Data>) -> Data {
        var length: UInt16 = 0
        var bytes = [UInt8](repeating: 0, count: shards.map(\.count).max() ?? 0)
        for shard in shards {
            length ^= UInt16(shard.count)
            combine(shard, into: &bytes)
        }
        var out = Data(capacity: 2 + bytes.count)
        out.appendBigEndian(length)
        out.append(contentsOf: bytes)
        return out
    }

    /// Returns the one packet of the group that is not among `others`, or nil when the parity does not fit to them.
    static func recover(from parity: Data, others: [Data]) -> Data? {
        guard var length = parity.readBigEndianUInt16(at: 0) else { return nil }
        for shard in others { length ^= UInt16(shard.count) }
        guard Int(length) <= parity.count - 2 else { return nil }
        var bytes = [UInt8](parity.dropFirst(2).prefix(Int(length)))
        for shard in others { combine(shard, into: &bytes) }
        return Data(bytes)
    }

    private static func combine(_ shard: Data, into bytes: inout [UInt8]) {
        shard.withUnsafeBytes { raw in
            for (index, byte) in raw.prefix(bytes.count).enumerated() { bytes[index] ^= byte }
        }
    }
}
