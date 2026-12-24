import Foundation

/// Names a Wi-Fi by its router. Works on macOS without the permission for the location.
public struct WiFiNetworkSignature: Codable, Equatable, Sendable {
    let interfaceName: String
    let gatewayIP: String
    /// `nil` while the Mac could not find it out, as right after joining a Wi-Fi.
    public let gatewayMAC: String?

    public init(interfaceName: String, gatewayIP: String, gatewayMAC: String? = nil) {
        self.interfaceName = interfaceName
        self.gatewayIP = gatewayIP
        self.gatewayMAC = gatewayMAC?.lowercased()
    }

    public var displaySummary: String {
        "\(interfaceName) · GW \(gatewayIP)" + (gatewayMAC.map { " (\($0))" } ?? "")
    }
}

/// Knows the home Wi-Fi, and turns "집 Wi-Fi 접속" off when the Mac moves to another one.
///
/// Countless routers call themselves 192.168.0.1. So while the hardware address of the router is unknown, a Wi-Fi only
/// counts as the home one if it was saved like that, on a Mac that cannot find it out.
public struct HomeWiFiGuard: Equatable, Sendable {
    public private(set) var homeSignature: WiFiNetworkSignature?
    public private(set) var allowHomeWiFi: Bool

    public init(allowHomeWiFi: Bool = false, homeSignature: WiFiNetworkSignature? = nil) {
        self.allowHomeWiFi = allowHomeWiFi
        self.homeSignature = homeSignature
    }

    /// Whether the Mac may be reached through the Wi-Fi it is in. `nil` means that there is none.
    public func acceptsLAN(in currentWiFi: WiFiNetworkSignature?) -> Bool {
        guard let currentWiFi, currentWiFi.gatewayMAC == nil else { return allowHomeWiFi }
        return allowHomeWiFi && currentWiFi == homeSignature
    }

    /// Whoever turns it on means the Wi-Fi of this moment.
    public mutating func setAllowHomeWiFi(_ enabled: Bool, currentWiFi: WiFiNetworkSignature?) {
        allowHomeWiFi = enabled
        if enabled, let currentWiFi { registerCurrentAsHome(currentWiFi) }
    }

    public mutating func registerCurrentAsHome(_ currentWiFi: WiFiNetworkSignature?) {
        homeSignature = currentWiFi
    }

    /// Call with every change of the network. Returns `true` when it turned `allowHomeWiFi` off.
    @discardableResult
    public mutating func evaluateNetworkChange(currentWiFi: WiFiNetworkSignature?) -> Bool {
        guard allowHomeWiFi, let currentWiFi else { return false }
        guard let home = homeSignature else {
            homeSignature = currentWiFi
            return false
        }
        guard currentWiFi.gatewayIP == home.gatewayIP,
              home.gatewayMAC == nil || currentWiFi.gatewayMAC == nil || currentWiFi.gatewayMAC == home.gatewayMAC else {
            allowHomeWiFi = false
            return true
        }
        if home.gatewayMAC == nil { homeSignature = currentWiFi }
        return false
    }
}

/// Enforces which local network addresses on the Mac Host may accept incoming connections.
/// Evaluates the Mac's **local receiving IP**, not just the remote peer IP.
public enum HostBindPolicy {
    /// Returns the exact local IPv4 addresses the Host should bind listeners to.
    /// Always includes Tailscale (`100.64.0.0/10`); includes LAN/Wi-Fi only when `allowHomeWiFi == true`.
    public static func allowedBindAddresses(
        from addresses: [NetworkAddressInfo],
        allowHomeWiFi: Bool
    ) -> [(ip: String, pathKind: TransportPathKind)] {
        var result: [(String, TransportPathKind)] = []
        var seen: Set<String> = []
        for addr in addresses {
            switch addr.kind {
            case .tailscale:
                if seen.insert(addr.ipAddress).inserted {
                    result.append((addr.ipAddress, .tailscale))
                }
            case .lan:
                if allowHomeWiFi, seen.insert(addr.ipAddress).inserted {
                    result.append((addr.ipAddress, .homeWiFi))
                }
            case .vpn, .usb:
                continue
            }
        }
        return result
    }

    /// What to open and close so that exactly the wanted addresses are served. Those that stay are left alone.
    public static func listenerChanges(
        open: Set<String>,
        wanted: [(ip: String, pathKind: TransportPathKind)]
    ) -> (toOpen: [(ip: String, pathKind: TransportPathKind)], toClose: Set<String>) {
        (wanted.filter { !open.contains($0.ip) }, open.subtracting(wanted.map(\.ip)))
    }

    public static func stripInterfaceZone(_ ip: String) -> String {
        if let idx = ip.firstIndex(of: "%") {
            return String(ip[..<idx])
        }
        return ip
    }

    /// Extracts only the remote IP address from an endpoint string (stripping ephemeral port, brackets, and interface zone).
    public static func extractRemoteIP(from endpoint: String) -> String {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") {
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
            return stripInterfaceZone(inner)
        }
        // Single colon indicates IPv4:port (whereas multiple colons indicate bare IPv6 without brackets)
        let colonCount = trimmed.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        if colonCount == 1, let colon = trimmed.firstIndex(of: ":") {
            return stripInterfaceZone(String(trimmed[..<colon]))
        }
        return stripInterfaceZone(trimmed)
    }
}
