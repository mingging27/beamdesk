import Foundation

/// How Tailscale reaches the iPad: directly, or through one of its relays when the networks in between do not let a direct
/// connection through. A relay is a detour and loses time on every lost packet, and no other number shows that.
enum TailscaleRoute {
    private static let app = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// Returns "direct", or "relay" and the place of the relay. nil when Tailscale does not say. Takes a moment.
    static func current(to address: String) -> String? {
        // The variable keeps the app from opening its window.
        CommandOutput.of(app, ["status", "--json"], environment: ["TAILSCALE_BE_CLI": "1"]).flatMap { of(address, in: $0) }
    }

    static func of(_ address: String, in status: Data) -> String? {
        struct Status: Decodable {
            struct Peer: Decodable {
                let TailscaleIPs: [String]?
                /// Empty without a direct connection.
                let CurAddr: String?
                let Relay: String?
            }
            let Peer: [String: Peer]?
        }
        let peers = (try? JSONDecoder().decode(Status.self, from: status))?.Peer?.values
        guard let iPad = peers?.first(where: { $0.TailscaleIPs?.contains(address) == true }) else { return nil }
        if iPad.CurAddr?.isEmpty == false { return "direct" }
        return "relay \(iPad.Relay ?? "")"
    }
}
