import Foundation
import Network
import BeamCore

/// Describes the network the iPad is on, now and after every change.
final class NetworkWatcher: Sendable {
    private let monitor = NWPathMonitor()

    /// `onChange` is called on the main queue, the first time right after creation.
    init(onChange: @escaping @MainActor @Sendable (NetworkSnapshot) -> Void) {
        monitor.pathUpdateHandler = { path in
            let addresses = NetworkDiscovery.localAddresses()
            let snapshot = NetworkSnapshot(
                isReachable: path.status == .satisfied,
                isMetered: path.isExpensive,
                localAddresses: addresses.filter { $0.kind == .lan }.map(\.ipAddress),
                hasTailscaleAddress: addresses.contains { $0.kind == .tailscale }
            )
            onMainQueue { onChange(snapshot) }
        }
        monitor.start(queue: DispatchQueue(label: "com.beamdesk.ipad.network", qos: .utility))
    }

    deinit {
        monitor.cancel()
    }
}
