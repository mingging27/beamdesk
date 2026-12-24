import Foundation
import BeamCore

/// Reads the Mac's current Wi-Fi network signature (interface + default gateway IP + router ARP MAC)
/// without needing macOS Location Services permission.
public enum WiFiSignatureReader {
    public static func currentWiFiSignature(addresses: [NetworkAddressInfo] = NetworkDiscovery.localAddresses()) -> WiFiNetworkSignature? {
        guard let routeOut = runCommand("/sbin/route", arguments: ["-n", "get", "default"]) else {
            return nil
        }

        var gatewayIP: String?
        var interfaceName: String?
        for line in routeOut.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") {
                gatewayIP = trimmed.replacingOccurrences(of: "gateway:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("interface:") {
                interfaceName = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }

        guard let gw = gatewayIP, !gw.isEmpty,
              let iface = interfaceName, !iface.isEmpty else {
            return nil
        }

        // Only treat non-utun / non-Tailscale LAN interfaces (e.g. en0 Wi-Fi) as Wi-Fi signature
        let isLAN = addresses.contains { $0.interfaceName == iface && $0.kind == .lan }
        guard isLAN else { return nil }

        return WiFiNetworkSignature(interfaceName: iface, gatewayIP: gw, gatewayMAC: lookupARPMAC(for: gw) ?? lookupARPMACAfterPing(gw))
    }

    /// The Mac learns the hardware address of the router when it first sends something there, whether that is answered or not.
    private static func lookupARPMACAfterPing(_ ip: String) -> String? {
        _ = runCommand("/sbin/ping", arguments: ["-c", "1", "-W", "300", ip])
        return lookupARPMAC(for: ip)
    }

    private static func lookupARPMAC(for ip: String) -> String? {
        guard let out = runCommand("/usr/sbin/arp", arguments: ["-n", ip]) else { return nil }
        // Example: "? (192.168.35.1) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]"
        let tokens = out.split(separator: " ")
        if let atIdx = tokens.firstIndex(of: "at"), atIdx + 1 < tokens.count {
            let mac = String(tokens[atIdx + 1]).lowercased()
            if mac != "(incomplete)" && mac.contains(":") {
                return mac
            }
        }
        return nil
    }

    private static func runCommand(_ path: String, arguments: [String]) -> String? {
        CommandOutput.of(path, arguments).flatMap { String(data: $0, encoding: .utf8) }
    }
}
