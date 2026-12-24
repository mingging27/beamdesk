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

/// One UDP piece of a frame: a 31-byte header and its payload.
public struct VideoShardPacket: Sendable, Equatable {
    public let frameID: UInt32
    public let timestampUs: UInt64
    public let codec: VideoCodec
    public let isKeyframe: Bool
    public let isParity: Bool
    /// Of a data packet, its position in the frame. Of a parity packet, the group that it can repair.
    public let index: UInt16
    /// How many data packets share a parity packet. The last group of a frame may be smaller.
    public let groupSize: UInt8
    public let totalDataShards: UInt16
    public let width: UInt16
    public let height: UInt16
    public let ackedInputID: UInt32
    public let encodeTimeUs: UInt32
    public let payload: Data

    public static let headerSize = 31

    public init(
        of frame: EncodedVideoFrame,
        index: UInt16,
        isParity: Bool,
        groupSize: UInt8,
        totalDataShards: UInt16,
        payload: Data
    ) {
        frameID = frame.frameID
        timestampUs = frame.timestampUs
        codec = frame.codec
        isKeyframe = frame.isKeyframe
        self.isParity = isParity
        self.index = index
        self.groupSize = groupSize
        self.totalDataShards = totalDataShards
        width = frame.width
        height = frame.height
        ackedInputID = frame.ackedInputID
        encodeTimeUs = frame.encodeTimeUs
        self.payload = payload
    }

    /// The group that this packet belongs to.
    public var group: Int {
        isParity ? Int(index) : Int(index) / Int(groupSize)
    }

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
        out.appendBigEndian(index)
        out.append(groupSize)
        out.appendBigEndian(totalDataShards)
        out.appendBigEndian(width)
        out.appendBigEndian(height)
        out.appendBigEndian(ackedInputID)
        out.appendBigEndian(encodeTimeUs)
        out.append(payload)
        return out
    }

    public static func decodeInner(_ data: Data) -> VideoShardPacket? {
        guard data.count >= headerSize else { return nil }
        let s = data.startIndex
        guard data[s] == InnerPayloadType.videoShard.rawValue,
              let frameID = data.readBigEndianUInt32(at: 1),
              let timestampUs = data.readBigEndianUInt64(at: 5),
              let index = data.readBigEndianUInt16(at: 14),
              let totalDataShards = data.readBigEndianUInt16(at: 17),
              let width = data.readBigEndianUInt16(at: 19),
              let height = data.readBigEndianUInt16(at: 21),
              let ackedInputID = data.readBigEndianUInt32(at: 23),
              let encodeTimeUs = data.readBigEndianUInt32(at: 27) else {
            return nil
        }
        let flags = data[s + 13]
        let groupSize = data[s + 16]
        guard groupSize > 0, index < totalDataShards else { return nil }
        return VideoShardPacket(
            of: EncodedVideoFrame(
                frameID: frameID,
                timestampUs: timestampUs,
                codec: (flags & (1 << 1)) != 0 ? .hevc : .h264,
                isKeyframe: (flags & (1 << 0)) != 0,
                width: width,
                height: height,
                ackedInputID: ackedInputID,
                encodeTimeUs: encodeTimeUs,
                payload: Data()
            ),
            index: index,
            isParity: (flags & (1 << 2)) != 0,
            groupSize: groupSize,
            totalDataShards: totalDataShards,
            payload: data.subdata(in: (s + headerSize)..<data.endIndex)
        )
    }
}
