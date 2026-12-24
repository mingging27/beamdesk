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

/// Compact 6-byte cumulative UDP acknowledgement sent per processed/abandoned frame (`InnerPayloadType.frameAck = 0x36`).
/// Layout: `[type:1][latestProcessedFrameID:4][flags:1]`
public struct FrameAckPacket: Sendable, Equatable {
    public let latestProcessedFrameID: UInt32
    public let flags: FrameAckFlags

    public init(latestProcessedFrameID: UInt32, flags: FrameAckFlags = []) {
        self.latestProcessedFrameID = latestProcessedFrameID
        self.flags = flags
    }

    public func encodeInner() -> Data {
        var out = Data([InnerPayloadType.frameAck.rawValue])
        out.appendBigEndian(latestProcessedFrameID)
        out.append(flags.rawValue)
        return out
    }

    public static func decodeBody(_ body: Data) -> FrameAckPacket? {
        guard let frameID = body.readBigEndianUInt32(at: 0), let flags = body.dropFirst(4).first else { return nil }
        return FrameAckPacket(latestProcessedFrameID: frameID, flags: FrameAckFlags(rawValue: flags))
    }
}
