import Foundation
import Security
import BeamCore

public enum ConnectionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case direct = "direct"
    case relay = "relay"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "자동 (Tailscale/직결 → 릴레이)"
        case .direct: return "직접 연결 (Tailscale / Wi-Fi / 포트포워딩)"
        case .relay: return "BeamRelay 인터넷 중계"
        }
    }
}

public enum InputControlMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case directTouch = "touch"
    case trackpad = "trackpad"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .directTouch: return "직접 터치"
        case .trackpad: return "트랙패드"
        }
    }

    public var iconName: String {
        switch self {
        case .directTouch: return "hand.tap"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        }
    }
}

public struct SavedHost: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var hostID: String
    public var directHost: String
    public var tailscaleHost: String
    public var port: UInt16
    public var relayHost: String
    public var relayPort: UInt16
    public var roomCode: String
    public var connectionMode: ConnectionMode
    public var lastConnectedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        hostID: String = "",
        directHost: String,
        tailscaleHost: String = "",
        port: UInt16 = BeamWire.defaultDirectPort,
        relayHost: String = "",
        relayPort: UInt16 = BeamWire.defaultRelayPort,
        roomCode: String = "",
        connectionMode: ConnectionMode = .auto,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.hostID = hostID
        self.directHost = directHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.roomCode = roomCode
        self.connectionMode = connectionMode
        self.lastConnectedAt = lastConnectedAt
    }

    public var summaryAddress: String {
        if !tailscaleHost.isEmpty { return "Tailscale · \(tailscaleHost)" }
        if connectionMode == .relay && !relayHost.isEmpty { return "Relay · \(roomCode)" }
        if !directHost.isEmpty { return "\(directHost):\(port)" }
        return relayHost.isEmpty ? "주소 미설정" : "Relay · \(relayHost)"
    }
}

/// Secure iOS Keychain wrapper for storing Pairing PINs and 256-bit Trusted Device Auth Tokens.
public enum KeychainStore {
    private static let service = "com.beamdesk.ipad.credentials"

    public static func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attrs as CFDictionary, nil)
    }

    public static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func pinKey(for hostID: UUID) -> String { "pin.\(hostID.uuidString)" }
    public static func tokenKey(for hostID: UUID) -> String { "token.\(hostID.uuidString)" }
}

@MainActor
public final class ClientSettingsStore: ObservableObject {
    @Published public var hosts: [SavedHost] { didSet { saveHosts() } }
    @Published public var defaultInputMode: InputControlMode { didSet { UserDefaults.standard.set(defaultInputMode.rawValue, forKey: Keys.inputMode) } }
    @Published public var naturalScrolling: Bool { didSet { UserDefaults.standard.set(naturalScrolling, forKey: Keys.naturalScroll) } }
    @Published public var trackpadSensitivity: Double { didSet { UserDefaults.standard.set(trackpadSensitivity, forKey: Keys.trackpadSens) } }
    @Published public var hapticsEnabled: Bool { didSet { UserDefaults.standard.set(hapticsEnabled, forKey: Keys.haptics) } }
    @Published public var autoClipboardSync: Bool { didSet { UserDefaults.standard.set(autoClipboardSync, forKey: Keys.autoClipboard) } }
    @Published public var autoReconnect: Bool { didSet { UserDefaults.standard.set(autoReconnect, forKey: Keys.autoReconnect) } }
    @Published public var preferProMotion120Hz: Bool { didSet { UserDefaults.standard.set(preferProMotion120Hz, forKey: Keys.proMotion) } }

    public let clientDeviceID: String

    private enum Keys {
        static let hosts = "beamdesk.ipad.hosts"
        static let deviceID = "beamdesk.ipad.deviceID"
        static let inputMode = "beamdesk.ipad.inputMode"
        static let naturalScroll = "beamdesk.ipad.naturalScroll"
        static let trackpadSens = "beamdesk.ipad.trackpadSens"
        static let haptics = "beamdesk.ipad.haptics"
        static let autoClipboard = "beamdesk.ipad.autoClipboard"
        static let autoReconnect = "beamdesk.ipad.autoReconnect"
        static let proMotion = "beamdesk.ipad.proMotion"
    }

    public init() {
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
        self.hapticsEnabled = ud.object(forKey: Keys.haptics) as? Bool ?? true
        self.autoClipboardSync = ud.object(forKey: Keys.autoClipboard) as? Bool ?? true
        self.autoReconnect = ud.object(forKey: Keys.autoReconnect) as? Bool ?? true
        self.preferProMotion120Hz = ud.object(forKey: Keys.proMotion) as? Bool ?? true
    }

    public func upsertHost(_ host: SavedHost, pin: String?) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.insert(host, at: 0)
        }
        if let pin, !pin.isEmpty {
            KeychainStore.save(pin, account: KeychainStore.pinKey(for: host.id))
        }
    }

    public func upsertFromPairingPayload(_ payload: PairingPayload) -> SavedHost {
        let existing = hosts.first(where: { !$0.hostID.isEmpty && $0.hostID == payload.hostID })
        let host = SavedHost(
            id: existing?.id ?? UUID(),
            name: payload.hostName,
            hostID: payload.hostID,
            directHost: payload.directHost,
            tailscaleHost: payload.tailscaleHost ?? "",
            port: payload.port,
            relayHost: payload.relayHost ?? "",
            relayPort: payload.relayPort ?? BeamWire.defaultRelayPort,
            roomCode: payload.roomCode ?? "",
            connectionMode: .auto,
            lastConnectedAt: existing?.lastConnectedAt
        )
        upsertHost(host, pin: payload.pin)
        return host
    }

    public func deleteHost(_ host: SavedHost) {
        hosts.removeAll { $0.id == host.id }
        KeychainStore.delete(account: KeychainStore.pinKey(for: host.id))
        KeychainStore.delete(account: KeychainStore.tokenKey(for: host.id))
    }

    public func markConnected(_ hostID: UUID) {
        if let idx = hosts.firstIndex(where: { $0.id == hostID }) {
            hosts[idx].lastConnectedAt = Date()
        }
    }

    public func hasTrustedToken(for hostID: UUID) -> Bool {
        KeychainStore.load(account: KeychainStore.tokenKey(for: hostID)) != nil
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Keys.hosts)
        }
    }
}
