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

/// One UDP piece of a frame: a 32-byte header (with a 16-bit `groupIndex` for large keyframes) and its payload.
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
