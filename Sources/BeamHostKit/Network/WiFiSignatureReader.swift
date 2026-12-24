import Foundation
import BeamCore

/// Finds out in whose Wi-Fi the Mac is, by asking the system's own tools for its router. That works without the permission
/// for the location, and Apple's tools still see hardware addresses that macOS 27 hides from other programs.
public enum WiFiSignatureReader {
    /// Runs a program and returns what it printed, or `nil` when it failed.
    typealias Run = (_ path: String, _ arguments: [String]) -> String?

    public static func currentWiFiSignature(addresses: [NetworkAddressInfo]) -> WiFiNetworkSignature? {
        currentWiFiSignature(addresses: addresses) { path, arguments in
            CommandOutput.of(path, arguments).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    static func currentWiFiSignature(addresses: [NetworkAddressInfo], run: Run) -> WiFiNetworkSignature? {
        let lanInterfaces = addresses.filter { $0.kind == .lan }.map(\.interfaceName)
        // A VPN can take over the default route, but the Wi-Fi keeps one of its own.
        for scope in [[]] + lanInterfaces.map({ ["-ifscope", $0] }) {
            guard let route = run("/sbin/route", ["-n", "get"] + scope + ["default"]),
                  let interface = value(of: "interface:", in: route), lanInterfaces.contains(interface),
                  let gateway = value(of: "gateway:", in: route) else { continue }
            return WiFiNetworkSignature(interfaceName: interface, gatewayIP: gateway, gatewayMAC: hardwareAddress(of: gateway, run: run))
        }
        return nil
    }

    private static func value(of key: String, in output: String) -> String? {
        output.split(separator: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix(key) }
            .map { $0.dropFirst(key.count).trimmingCharacters(in: .whitespaces) }
    }

    private static func hardwareAddress(of router: String, run: Run) -> String? {
        if let known = knownHardwareAddress(of: router, run: run) { return known }
        // The Mac learns it when it first sends something there, whether that is answered or not.
        _ = run("/sbin/ping", ["-c", "1", "-W", "300", router])
        return knownHardwareAddress(of: router, run: run)
    }

    private static func knownHardwareAddress(of router: String, run: Run) -> String? {
        // "? (192.168.35.1) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]", or "(incomplete)" instead of the address
        let words = run("/usr/sbin/arp", ["-n", router])?.split(separator: " ") ?? []
        guard let at = words.firstIndex(of: "at"), let address = words.dropFirst(at + 1).first, address.contains(":") else { return nil }
        return String(address)
    }
}
