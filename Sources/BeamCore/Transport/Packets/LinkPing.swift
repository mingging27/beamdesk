import Foundation

/// Sent by the iPad over UDP every 0.1 s, or every 0.025 s while it is being used, and answered at once with a
/// `LinkPong`.
///
/// It keeps a phone hotspot's radio awake (with one packet a second the measured round trip was 57–557 ms, with ten
/// it was a steady 52 ms) and lets both sides notice within seconds that the other one is gone.
public struct LinkPing: Equatable, Sendable {
    /// iPad clock; comes back in the pong.
    public let sentAtUs: UInt64
    /// The round trip the iPad measured last, 0 before the first pong.
    public let lastRTTUs: UInt32

    public init(sentAtUs: UInt64, lastRTTUs: UInt32) {
        self.sentAtUs = sentAtUs
        self.lastRTTUs = lastRTTUs
    }

    public init?(body: Data) {
        guard let sentAtUs = body.readBigEndianUInt64(at: 0), let lastRTTUs = body.readBigEndianUInt32(at: 8) else { return nil }
        self.init(sentAtUs: sentAtUs, lastRTTUs: lastRTTUs)
    }

    public func encodeInner() -> Data {
        var out = Data([InnerPayloadType.linkPing.rawValue])
        out.appendBigEndian(sentAtUs)
        out.appendBigEndian(lastRTTUs)
        return out
    }
}

public struct LinkPong: Equatable, Sendable {
    public let echoedSentAtUs: UInt64
    /// Mac clock, the same one that stamps video frames.
    public let hostTimeUs: UInt64
    public let inFlightFrames: UInt8

    public init(echoedSentAtUs: UInt64, hostTimeUs: UInt64, inFlightFrames: UInt8) {
        self.echoedSentAtUs = echoedSentAtUs
        self.hostTimeUs = hostTimeUs
        self.inFlightFrames = inFlightFrames
    }

    public init?(body: Data) {
        guard let echoed = body.readBigEndianUInt64(at: 0), let hostTimeUs = body.readBigEndianUInt64(at: 8),
              let inFlight = body.dropFirst(16).first else { return nil }
        self.init(echoedSentAtUs: echoed, hostTimeUs: hostTimeUs, inFlightFrames: inFlight)
    }

    public func encodeInner() -> Data {
        var out = Data([InnerPayloadType.linkPong.rawValue])
        out.appendBigEndian(echoedSentAtUs)
        out.appendBigEndian(hostTimeUs)
        out.append(inFlightFrames)
        return out
    }
}
