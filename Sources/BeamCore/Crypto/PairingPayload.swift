import Foundation
import CryptoKit

/// Connection & pairing metadata embedded inside the QR code generated on macOS Host.
public struct PairingPayload: Codable, Equatable, Sendable {
    public let hostName: String
    public let hostID: String
    public let directHost: String
    public let tailscaleHost: String?
    public let port: UInt16
    public let relayHost: String?
    public let relayPort: UInt16?
    public let roomCode: String?
    public let pin: String

    public init(
        hostName: String,
        hostID: String,
        directHost: String,
        tailscaleHost: String? = nil,
        port: UInt16 = BeamWire.defaultDirectPort,
        relayHost: String? = nil,
        relayPort: UInt16? = nil,
        roomCode: String? = nil,
        pin: String
    ) {
        self.hostName = hostName
        self.hostID = hostID
        self.directHost = directHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.roomCode = roomCode
        self.pin = pin
    }

    /// Encodes as compact `beamdesk://pair?v=1&d=<base64url>` URI suitable for QR codes.
    public func toURI() -> String? {
        guard let json = try? JSONEncoder().encode(self) else { return nil }
        let b64 = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "beamdesk://pair?v=1&d=\(b64)"
    }

    public static func fromURI(_ uri: String) -> PairingPayload? {
        guard let components = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "beamdesk",
              let encoded = components.queryItems?.first(where: { $0.name == "d" })?.value else {
            return nil
        }
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(PairingPayload.self, from: data)
    }

    public static func generateSixDigitPIN() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    public static func generateRoomCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let part1 = (0..<4).map { _ in alphabet.randomElement()! }
        let part2 = (0..<4).map { _ in alphabet.randomElement()! }
        return "\(String(part1))-\(String(part2))"
    }

    public static func shortFingerprint(for hostID: String) -> String {
        let digest = SHA256.hash(data: Data(hostID.utf8))
        return digest.prefix(4).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
