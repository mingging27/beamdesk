import Foundation
import Darwin

public struct NetworkAddressInfo: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case lan = "로컬 Wi-Fi / LAN"
        case tailscale = "Tailscale VPN (초저지연 직결)"
        case vpn = "WireGuard / VPN"
        case usb = "USB / 유선 브리지"
    }

    public let id: String
    public let interfaceName: String
    public let ipAddress: String
    public let kind: Kind

    public init(interfaceName: String, ipAddress: String, kind: Kind) {
        self.id = "\(interfaceName)-\(ipAddress)"
        self.interfaceName = interfaceName
        self.ipAddress = ipAddress
        self.kind = kind
    }
}

/// Auto-detects LAN IP, Tailscale (`100.64.0.0/10`), WireGuard/VPN `utun` interfaces, and USB bridge links.
public enum NetworkDiscovery {
    public static func localAddresses() -> [NetworkAddressInfo] {
        var result: [NetworkAddressInfo] = []
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return []
        }
        defer { freeifaddrs(ifaddrPointer) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let sockaddr = current.pointee.ifa_addr, sockaddr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: current.pointee.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let err = getnameinfo(
                sockaddr,
                socklen_t(sockaddr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard err == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.hasPrefix("169.254."), !ip.hasPrefix("127.") else { continue }

            let kind = classify(interfaceName: name, ip: ip)
            result.append(NetworkAddressInfo(interfaceName: name, ipAddress: ip, kind: kind))
        }

        // Sort priority: Tailscale first (best for internet), then LAN, VPN, USB
        let order: [NetworkAddressInfo.Kind: Int] = [.tailscale: 0, .lan: 1, .vpn: 2, .usb: 3]
        return result.sorted { (order[$0.kind] ?? 9) < (order[$1.kind] ?? 9) }
    }

    public static func preferredLANIP() -> String {
        localAddresses().first(where: { $0.kind == .lan })?.ipAddress
            ?? localAddresses().first?.ipAddress
            ?? "127.0.0.1"
    }

    public static func tailscaleIP() -> String? {
        localAddresses().first(where: { $0.kind == .tailscale })?.ipAddress
    }

    private static func classify(interfaceName: String, ip: String) -> NetworkAddressInfo.Kind {
        if isTailscaleCGNAT(ip) {
            return .tailscale
        }
        if interfaceName.hasPrefix("utun") || interfaceName.hasPrefix("ipsec") || interfaceName.hasPrefix("ppp") {
            return .vpn
        }
        if interfaceName.hasPrefix("bridge") {
            return .usb
        }
        return .lan
    }

    /// Tailscale assigns IPv4 addresses in RFC 6598 CGNAT range 100.64.0.0/10 (100.64.x.x - 100.127.x.x).
    public static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
    }
}
