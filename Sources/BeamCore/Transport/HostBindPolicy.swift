import Foundation

/// Identifies a specific Wi-Fi network using interface + default gateway IP + gateway ARP MAC (and optional SSID).
/// Works on macOS without requiring Location Services permission.
public struct WiFiNetworkSignature: Codable, Equatable, Sendable {
    public let interfaceName: String
    public let gatewayIP: String
    public let gatewayMAC: String?
    public let ssid: String?

    public init(interfaceName: String, gatewayIP: String, gatewayMAC: String? = nil, ssid: String? = nil) {
        self.interfaceName = interfaceName
        self.gatewayIP = gatewayIP
        self.gatewayMAC = gatewayMAC?.lowercased()
        self.ssid = ssid
    }

    /// Two signatures match if they share the same router MAC (when known) or same gatewayIP + interface (+ SSID if known).
    public func matches(_ other: WiFiNetworkSignature) -> Bool {
        if let macA = gatewayMAC, !macA.isEmpty, let macB = other.gatewayMAC, !macB.isEmpty {
            return macA == macB && gatewayIP == other.gatewayIP
        }
        if let ssidA = ssid, !ssidA.isEmpty, let ssidB = other.ssid, !ssidB.isEmpty {
            return ssidA == ssidB && gatewayIP == other.gatewayIP
        }
        return interfaceName == other.interfaceName && gatewayIP == other.gatewayIP
    }

    public var displaySummary: String {
        if let ssid, !ssid.isEmpty {
            return "\(ssid) (\(gatewayIP))"
        }
        if let mac = gatewayMAC, !mac.isEmpty {
            return "\(interfaceName) · GW \(gatewayIP) (\(mac))"
        }
        return "\(interfaceName) · GW \(gatewayIP)"
    }
}

/// Automatically turns off "집 Wi-Fi 접속" when MacBook moves to a different Wi-Fi network.
public struct HomeWiFiGuard: Equatable, Sendable {
    public private(set) var homeSignature: WiFiNetworkSignature?
    public private(set) var allowHomeWiFi: Bool

    public init(allowHomeWiFi: Bool = false, homeSignature: WiFiNetworkSignature? = nil) {
        self.allowHomeWiFi = allowHomeWiFi
        self.homeSignature = homeSignature
    }

    /// Explicitly enables or disables Home Wi-Fi access. Enabling records the current Wi-Fi as Home Wi-Fi if available.
    public mutating func setAllowHomeWiFi(_ enabled: Bool, currentWiFi: WiFiNetworkSignature?) {
        allowHomeWiFi = enabled
        if enabled, let currentWiFi {
            homeSignature = currentWiFi
        }
    }

    public mutating func registerCurrentAsHome(_ currentWiFi: WiFiNetworkSignature?) {
        homeSignature = currentWiFi
    }

    /// Evaluates a Wi-Fi network change. Returns `true` if `allowHomeWiFi` was automatically turned OFF.
    @discardableResult
    public mutating func evaluateNetworkChange(currentWiFi: WiFiNetworkSignature?) -> Bool {
        guard allowHomeWiFi else { return false }
        guard let currentWiFi else {
            // Wi-Fi temporarily disconnected; preserve homeSignature and wait for rejoin
            return false
        }
        guard let homeSignature else {
            // First observed Wi-Fi while enabled becomes home baseline
            self.homeSignature = currentWiFi
            return false
        }
        if !currentWiFi.matches(homeSignature) {
            allowHomeWiFi = false
            return true
        }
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

    /// Checks whether a connection arriving on Mac's `localIP` is allowed under the current policy.
    /// Returns the classified `TransportPathKind` if allowed, or `nil` if the connection must be rejected.
    public static func classifyAllowedLocalDestination(
        localIP: String,
        addresses: [NetworkAddressInfo],
        allowHomeWiFi: Bool
    ) -> TransportPathKind? {
        let normalized = stripInterfaceZone(localIP)
        if NetworkDiscovery.isTailscaleCGNAT(normalized) {
            if addresses.contains(where: { $0.kind == .tailscale && $0.ipAddress == normalized }) {
                return .tailscale
            }
            return nil
        }
        guard allowHomeWiFi else { return nil }
        if addresses.contains(where: { $0.kind == .lan && $0.ipAddress == normalized }) {
            return .homeWiFi
        }
        return nil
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
