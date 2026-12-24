import Foundation
import BeamCore

extension ConnectionMode {
    var displayName: String {
        switch self {
        case .auto: return "자동 (집 Wi-Fi / Tailscale)"
        case .homeWiFi: return "집 Wi-Fi 직접 연결"
        case .tailscale: return "Tailscale (외부 핫스팟)"
        }
    }
}

struct SavedHost: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    var hostID: String
    var directHost: String
    var tailscaleHost: String
    var port: UInt16
    var connectionMode: ConnectionMode
    var lastConnectedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        hostID: String = "",
        directHost: String,
        tailscaleHost: String = "",
        port: UInt16 = BeamWire.defaultDirectPort,
        connectionMode: ConnectionMode = .auto,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.hostID = hostID
        self.directHost = directHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.connectionMode = connectionMode
        self.lastConnectedAt = lastConnectedAt
    }

    var summaryAddress: String {
        if connectionMode == .tailscale && !tailscaleHost.isEmpty {
            return "Tailscale · \(tailscaleHost):\(port)"
        }
        if !directHost.isEmpty && !tailscaleHost.isEmpty {
            return "Wi-Fi \(directHost) / TS \(tailscaleHost)"
        }
        if !tailscaleHost.isEmpty { return "Tailscale · \(tailscaleHost)" }
        if !directHost.isEmpty { return "Wi-Fi · \(directHost):\(port)" }
        return "주소 미설정"
    }
}
