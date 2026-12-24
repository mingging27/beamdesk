import Foundation

public enum ConnectionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case homeWiFi
    case tailscale

    public var id: String { rawValue }
}

/// Where the paired Mac can be reached.
public struct ConnectTarget: Equatable, Sendable {
    var directHost: String
    var tailscaleHost: String
    var port: UInt16
    public var mode: ConnectionMode
    /// The first connection with a scanned QR code: the Mac also waits for its owner to click "allow".
    var isPairing: Bool

    public init(directHost: String, tailscaleHost: String, port: UInt16, mode: ConnectionMode = .auto, isPairing: Bool = false) {
        self.directHost = directHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.mode = mode
        self.isPairing = isPairing
    }
}

public struct ConnectRoute: Equatable, Sendable {
    let address: String
    let port: UInt16
    let pathKind: TransportPathKind

    public init(address: String, port: UInt16, pathKind: TransportPathKind) {
        self.address = address
        self.port = port
        self.pathKind = pathKind
    }
}

/// What the iPad knows about the network it is on.
public struct NetworkSnapshot: Equatable, Sendable {
    var isReachable: Bool
    /// The system calls the network expensive: a phone hotspot, though an Android one is not always recognised.
    var isMetered: Bool
    /// IPv4 addresses on Wi-Fi or Ethernet, without VPN ones.
    var localAddresses: [String]
    var hasTailscaleAddress: Bool

    public init(isReachable: Bool = true, isMetered: Bool = false, localAddresses: [String], hasTailscaleAddress: Bool) {
        self.isReachable = isReachable
        self.isMetered = isMetered
        self.localAddresses = localAddresses
        self.hasTailscaleAddress = hasTailscaleAddress
    }

    /// Whether connections opened on `other` can still work here. Tailscale going on or off does not move the iPad.
    func isSameNetwork(as other: NetworkSnapshot) -> Bool {
        isReachable == other.isReachable && isMetered == other.isMetered && Set(localAddresses) == Set(other.localAddresses)
    }
}

/// Picks which address of the Mac to try first on the current network.
public enum ConnectRoutePlanner {
    static func routes(to target: ConnectTarget, from network: NetworkSnapshot) -> [ConnectRoute] {
        var direct: ConnectRoute?
        if target.mode != .tailscale, !target.directHost.isEmpty {
            let kind: TransportPathKind = NetworkDiscovery.isTailscaleCGNAT(target.directHost) ? .tailscale : .homeWiFi
            direct = ConnectRoute(address: target.directHost, port: target.port, pathKind: kind)
        }
        var tailscale: ConnectRoute?
        if target.mode != .homeWiFi, !target.tailscaleHost.isEmpty, target.tailscaleHost != direct?.address {
            tailscale = ConnectRoute(address: target.tailscaleHost, port: target.port, pathKind: .tailscale)
        }
        return (isAway(network, from: target) ? [tailscale, direct] : [direct, tailscale]).compactMap { $0 }
    }

    /// Whether the iPad is somewhere else than on the Mac's home network.
    static func isAway(_ network: NetworkSnapshot, from target: ConnectTarget) -> Bool {
        network.isMetered || !couldBeHome(network, directHost: target.directHost)
    }

    /// The home router hands out addresses that share the first three numbers, so another range means another place.
    /// Without two addresses to compare, the answer is yes: a wrong guess only costs one second.
    private static func couldBeHome(_ network: NetworkSnapshot, directHost: String) -> Bool {
        guard let home = subnet(of: directHost) else { return true }
        let subnets = network.localAddresses.compactMap(subnet(of:))
        return subnets.isEmpty || subnets.contains(home)
    }

    private static func subnet(of address: String) -> [UInt8]? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        return parts.count == 4 ? Array(parts.prefix(3)) : nil
    }
}
