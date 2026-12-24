import Foundation
import CryptoKit

/// Base64URL encoder/decoder for 256-bit cryptographic keys (32 bytes -> 43 chars, no padding).
public enum PairingKeyCodec {
    public static let keyByteLength = 32 // 256 bits

    public static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeBase64URL(_ string: String) -> Data? {
        var b64 = string.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: b64)
    }

    /// Generates a cryptographically secure 256-bit random key via OS CSPRNG (`SecRandomCopyBytes`).
    public static func generate256BitKey() -> (raw: Data, base64URL: String) {
        let raw = E2EESession.randomBytes(keyByteLength)
        return (raw, encodeBase64URL(raw))
    }

    /// Decodes and validates a strict 256-bit (32-byte) base64url key.
    public static func decode256BitKey(_ base64URL: String) -> Data? {
        guard let data = decodeBase64URL(base64URL), data.count == keyByteLength else {
            return nil
        }
        return data
    }
}

/// Direct connection & single-use 256-bit pairing metadata embedded inside the temporary 2-minute QR code on macOS Host.
/// Ephemeral 256-bit QR payload valid for 2 minutes and invalidated after a single use.
public struct PairingPayload: Codable, Equatable, Sendable {
    public let hostName: String
    public let hostID: String
    public let directHost: String
    public let tailscaleHost: String?
    public let port: UInt16
    /// Ephemeral single-use 256-bit CSPRNG pairing key (base64url, 32 raw bytes). Valid for 2 minutes only.
    public let pairingKey: String
    /// Unix epoch seconds hint for UI countdown (Mac always enforces its own authoritative 120s timer).
    public let expiresAtUnix: Int64

    public init(
        hostName: String,
        hostID: String,
        directHost: String,
        tailscaleHost: String? = nil,
        port: UInt16 = BeamWire.defaultDirectPort,
        pairingKey: String,
        expiresAtUnix: Int64 = Int64(Date().timeIntervalSince1970) + 120
    ) {
        self.hostName = hostName
        self.hostID = hostID
        self.directHost = directHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.pairingKey = pairingKey
        self.expiresAtUnix = expiresAtUnix
    }

    public var pairingKeyData: Data? {
        PairingKeyCodec.decode256BitKey(pairingKey)
    }

    /// Encodes as compact `beamdesk://pair?v=3&d=<base64url>` URI suitable for temporary QR codes.
    public func toURI() -> String? {
        guard pairingKeyData != nil,
              let json = try? JSONEncoder().encode(self) else { return nil }
        let b64 = PairingKeyCodec.encodeBase64URL(json)
        return "beamdesk://pair?v=3&d=\(b64)"
    }

    public static func fromURI(_ uri: String) -> PairingPayload? {
        guard let components = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "beamdesk",
              let encoded = components.queryItems?.first(where: { $0.name == "d" })?.value,
              let data = PairingKeyCodec.decodeBase64URL(encoded),
              let payload = try? JSONDecoder().decode(PairingPayload.self, from: data),
              payload.pairingKeyData != nil else {
            return nil
        }
        return payload
    }

    public static func shortFingerprint(for identifier: String) -> String {
        let digest = SHA256.hash(data: Data(identifier.utf8))
        return digest.prefix(4).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
