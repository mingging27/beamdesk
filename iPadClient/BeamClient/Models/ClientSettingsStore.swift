import Combine
import Foundation
import BeamCore

enum InputControlMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case directTouch = "touch"
    case trackpad = "trackpad"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .directTouch: return "직접 터치"
        case .trackpad: return "트랙패드"
        }
    }

    var iconName: String {
        switch self {
        case .directTouch: return "hand.tap"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        }
    }
}

@MainActor
final class ClientSettingsStore: ObservableObject {
    @Published var hosts: [SavedHost] { didSet { saveHosts() } }
    @Published var defaultInputMode: InputControlMode { didSet { UserDefaults.standard.set(defaultInputMode.rawValue, forKey: Keys.inputMode) } }
    @Published var naturalScrolling: Bool { didSet { UserDefaults.standard.set(naturalScrolling, forKey: Keys.naturalScroll) } }
    @Published var trackpadSensitivity: Double { didSet { UserDefaults.standard.set(trackpadSensitivity, forKey: Keys.trackpadSens) } }
    /// Off, because a two-finger scroll easily counts as a pinch.
    @Published var pinchZoomEnabled: Bool { didSet { UserDefaults.standard.set(pinchZoomEnabled, forKey: Keys.pinchZoom) } }
    @Published var hapticsEnabled: Bool { didSet { UserDefaults.standard.set(hapticsEnabled, forKey: Keys.haptics) } }
    @Published var autoClipboardSync: Bool { didSet { UserDefaults.standard.set(autoClipboardSync, forKey: Keys.autoClipboard) } }
    @Published var showMeasurementHUD: Bool { didSet { UserDefaults.standard.set(showMeasurementHUD, forKey: Keys.showHUD) } }
    @Published private var registeredKeyHostIDs: Set<UUID> = []

    let clientDeviceID: String

    private enum Keys {
        static let hosts = "beamdesk.ipad.hosts.v2"
        static let deviceID = "beamdesk.ipad.deviceID"
        static let inputMode = "beamdesk.ipad.inputMode"
        static let naturalScroll = "beamdesk.ipad.naturalScroll"
        static let trackpadSens = "beamdesk.ipad.trackpadSens"
        static let pinchZoom = "beamdesk.ipad.pinchZoom"
        static let haptics = "beamdesk.ipad.haptics"
        static let autoClipboard = "beamdesk.ipad.autoClipboard"
        static let showHUD = "beamdesk.ipad.showMeasurementHUD"
    }

    init() {
        // Purge deprecated credential entries from older Keychain services on startup.
        KeychainStore.purgeLegacyCredentials()

        let ud = UserDefaults.standard
        self.clientDeviceID = ud.string(forKey: Keys.deviceID) ?? {
            let id = UUID().uuidString
            ud.set(id, forKey: Keys.deviceID)
            return id
        }()

        if let data = ud.data(forKey: Keys.hosts),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) {
            self.hosts = decoded
        } else {
            self.hosts = []
        }

        self.defaultInputMode = InputControlMode(rawValue: ud.string(forKey: Keys.inputMode) ?? "") ?? .directTouch
        self.naturalScrolling = ud.object(forKey: Keys.naturalScroll) as? Bool ?? true
        self.trackpadSensitivity = ud.object(forKey: Keys.trackpadSens) as? Double ?? 1.4
        self.pinchZoomEnabled = ud.object(forKey: Keys.pinchZoom) as? Bool ?? false
        self.hapticsEnabled = ud.object(forKey: Keys.haptics) as? Bool ?? true
        self.autoClipboardSync = ud.object(forKey: Keys.autoClipboard) as? Bool ?? true
        self.showMeasurementHUD = ud.object(forKey: Keys.showHUD) as? Bool ?? false
        // Query Keychain metadata ONCE at startup instead of on every SwiftUI body evaluation.
        self.registeredKeyHostIDs = Set(self.hosts.compactMap { KeychainStore.hasStoredDeviceKey(for: $0.id) ? $0.id : nil })
    }

    func upsertHost(_ host: SavedHost) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.insert(host, at: 0)
        }
    }

    /// Saves host connection metadata from a temporary 2-minute QR payload and returns the ephemeral 256-bit QR key
    /// (which is used ONCE for pairing and then replaced by the persistent Keychain key issued after Mac approval).
    func upsertFromPairingPayload(_ payload: PairingPayload) -> (host: SavedHost, oneTimePairingKey: Data?) {
        let existing = hosts.first(where: { !$0.hostID.isEmpty && $0.hostID == payload.hostID })
        let host = SavedHost(
            id: existing?.id ?? UUID(),
            name: payload.hostName,
            hostID: payload.hostID,
            directHost: payload.directHost,
            tailscaleHost: payload.tailscaleHost ?? "",
            port: payload.port,
            connectionMode: .auto,
            lastConnectedAt: existing?.lastConnectedAt
        )
        upsertHost(host)
        return (host, payload.pairingKeyData)
    }

    func deleteHost(_ host: SavedHost) {
        hosts.removeAll { $0.id == host.id }
        KeychainStore.deleteDeviceKey(for: host.id)
        registeredKeyHostIDs.remove(host.id)
    }

    func markDeviceKeyRegistered(for hostID: UUID) {
        registeredKeyHostIDs.insert(hostID)
    }

    func markConnected(_ hostID: UUID) {
        if let idx = hosts.firstIndex(where: { $0.id == hostID }) {
            hosts[idx].lastConnectedAt = Date()
        }
    }

    func hasRegisteredKey(for hostID: UUID) -> Bool {
        registeredKeyHostIDs.contains(hostID)
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Keys.hosts)
        }
    }
}
