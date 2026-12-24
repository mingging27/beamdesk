import Foundation

/// Encodes/decodes encrypted UDP path verification probes (`InnerPayloadType.udpPathProbe` / `.udpPathAck`).
public enum UDPProbeCodec {
    public static func encodeProbe(nonce: UInt64) -> Data {
        var out = Data(capacity: 9)
        out.append(InnerPayloadType.udpPathProbe.rawValue)
        out.appendBigEndian(nonce)
        return out
    }

    public static func encodeAck(nonce: UInt64) -> Data {
        var out = Data(capacity: 9)
        out.append(InnerPayloadType.udpPathAck.rawValue)
        out.appendBigEndian(nonce)
        return out
    }

    public static func decodeNonce(from body: Data) -> UInt64? {
        guard body.count >= 8 else { return nil }
        return body.readBigEndianUInt64(at: 0)
    }
}
