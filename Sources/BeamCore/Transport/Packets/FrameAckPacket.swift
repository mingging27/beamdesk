import Foundation

/// Flags carried by per-frame cumulative UDP `FrameAckPacket`.
public struct FrameAckFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Frame was abandoned (e.g., reassembler drop, decode flush, or decode error) rather than presented.
    public static let abandoned = FrameAckFlags(rawValue: 1 << 0)
    /// Client decode queue exceeded 3 frames and was flushed.
    public static let decodeQueueOverflow = FrameAckFlags(rawValue: 1 << 1)
    /// Client hardware decoder reported an error on this frame.
    public static let decodeError = FrameAckFlags(rawValue: 1 << 2)
    /// Frame was superseded by a newer frame in the coalescing draw gate before drawing.
    public static let superseded = FrameAckFlags(rawValue: 1 << 3)
    /// Periodic 0.1s retransmission of the latest cumulative ACK (recovers lost final ACK quickly without skewing RTT/throughput).
    public static let retransmit = FrameAckFlags(rawValue: 1 << 4)
}

/// Compact 15-byte cumulative UDP acknowledgement sent per processed/abandoned frame (`InnerPayloadType.frameAck = 0x36`).
/// Layout: `[type:1][latestProcessedFrameID:4][echoedHostTimestampUs:8][flags:1][decodeQueueDepth:1]`
public struct FrameAckPacket: Sendable, Equatable {
    public static let encodedSize = 15

    public let latestProcessedFrameID: UInt32
    public let echoedHostTimestampUs: UInt64
    public let flags: FrameAckFlags
    public let decodeQueueDepth: UInt8

    public init(
        latestProcessedFrameID: UInt32,
        echoedHostTimestampUs: UInt64 = 0,
        flags: FrameAckFlags = [],
        decodeQueueDepth: UInt8 = 0
    ) {
        self.latestProcessedFrameID = latestProcessedFrameID
        self.echoedHostTimestampUs = echoedHostTimestampUs
        self.flags = flags
        self.decodeQueueDepth = decodeQueueDepth
    }

    public func encodeInner() -> Data {
        var out = Data(capacity: Self.encodedSize)
        out.append(InnerPayloadType.frameAck.rawValue)
        out.appendBigEndian(latestProcessedFrameID)
        out.appendBigEndian(echoedHostTimestampUs)
        out.append(flags.rawValue)
        out.append(decodeQueueDepth)
        return out
    }

    public static func decodeInner(_ data: Data) -> FrameAckPacket? {
        guard data.count >= Self.encodedSize else { return nil }
        let s = data.startIndex
        guard data[s] == InnerPayloadType.frameAck.rawValue,
              let frameID = data.readBigEndianUInt32(at: 1),
              let hostTs = data.readBigEndianUInt64(at: 5) else {
            return nil
        }
        return FrameAckPacket(
            latestProcessedFrameID: frameID,
            echoedHostTimestampUs: hostTs,
            flags: FrameAckFlags(rawValue: data[s + 13]),
            decodeQueueDepth: data[s + 14]
        )
    }

    public static func decodeBody(_ body: Data) -> FrameAckPacket? {
        guard body.count >= Self.encodedSize - 1 else { return nil }
        let s = body.startIndex
        guard let frameID = body.readBigEndianUInt32(at: 0),
              let hostTs = body.readBigEndianUInt64(at: 4) else {
            return nil
        }
        return FrameAckPacket(
            latestProcessedFrameID: frameID,
            echoedHostTimestampUs: hostTs,
            flags: FrameAckFlags(rawValue: body[s + 12]),
            decodeQueueDepth: body[s + 13]
        )
    }
}
