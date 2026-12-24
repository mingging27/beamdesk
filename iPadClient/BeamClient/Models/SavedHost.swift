import Foundation
import Security
import LocalAuthentication
import BeamCore

public enum ConnectionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case homeWiFi = "homeWiFi"
    case tailscale = "tailscale"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "자동 (집 Wi-Fi / Tailscale)"
        case .homeWiFi: return "집 Wi-Fi 직접 연결"
        case .tailscale: return "Tailscale (외부 핫스팟)"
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
    public var connectionMode: ConnectionMode
    public var lastConnectedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        hostID: String = "",
        directHost: String,
        tailscaleHost: String = "",
        port: UInt16 = BeamWire.defaultDirectPort,
        connectionMode: ConnectionMode = .auto,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.hostID = hostID
        self.directHost = directHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.connectionMode = connectionMode
        self.lastConnectedAt = lastConnectedAt
    }

    public var summaryAddress: String {
        if connectionMode == .tailscale && !tailscaleHost.isEmpty {
            return "Tailscale · \(tailscaleHost):\(port)"
        }
        if !directHost.isEmpty && !tailscaleHost.isEmpty {
            return "Wi-Fi \(directHost) / TS \(tailscaleHost)"
        }
        if !tailscaleHost.isEmpty { return "Tailscale · \(tailscaleHost)" }
        if !directHost.isEmpty { return "Wi-Fi · \(directHost):\(port)" }
        return "주소 미설정"
    }
}

/// Secure iOS Keychain store for 256-bit persistent device keys protected by Touch ID / iPad Passcode (Spec 8.4 & 8.8).
/// Legacy 6-digit PINs and Step 1–4 device tokens are purged on startup ([B]#1).
public enum KeychainStore {
    private static let service = "com.beamdesk.ipad.credentials.v2"
    private static let legacyService = "com.beamdesk.ipad.credentials"

    public static func deviceKeyAccount(for hostID: UUID) -> String {
        "devicekey.\(hostID.uuidString)"
    }

    /// Removes all legacy Step 1–4 PINs and old device tokens from the previous Keychain service ([B]#1).
    public static func purgeLegacyCredentials() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Saves a 256-bit persistent device key (base64url) using update-first Keychain persistence (`SecItemUpdate` -> `SecItemAdd` only if missing).
    /// Protected by `.userPresence` (Touch ID / iPad passcode) when available; returns status code on failure without exposing key material.
    @discardableResult
    public static func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
        guard PairingKeyCodec.decode256BitKey(keyBase64URL) != nil else {
            return .failed(statusCode: errSecParam)
        }
        let account = deviceKeyAccount(for: hostID)
        let data = Data(keyBase64URL.utf8)

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data
        ]

        return KeychainUpsertPolicy.upsert(
            update: {
                SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
            },
            add: {
                var attrs = baseQuery
                attrs[kSecValueData as String] = data

                var accessError: Unmanaged<CFError>?
                if let access = SecAccessControlCreateWithFlags(
                    kCFAllocatorDefault,
                    kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                    .userPresence,
                    &accessError
                ) {
                    attrs[kSecAttrAccessControl as String] = access
                } else {
                    attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                }

                let status = SecItemAdd(attrs as CFDictionary, nil)
                if status == errSecSuccess {
                    return errSecSuccess
                }
                // Fallback for devices/simulators without passcode enrolled (still gated by LAContext in app)
                var fallback = baseQuery
                fallback[kSecValueData as String] = data
                fallback[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                return SecItemAdd(fallback as CFDictionary, nil)
            }
        )
    }

    /// Loads the 256-bit persistent key using an already-authenticated `LAContext` (Touch ID / iPad passcode).
    public static func loadDeviceKeyData(for hostID: UUID, authContext: LAContext) -> Data? {
        let account = deviceKeyAccount(for: hostID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: authContext
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let keyStr = String(data: data, encoding: .utf8) else {
            return nil
        }
        return PairingKeyCodec.decode256BitKey(keyStr)
    }

    /// Non-interactive metadata check so HomeView can show a "등록됨" badge WITHOUT prompting Touch ID.
    public static func hasStoredDeviceKey(for hostID: UUID) -> Bool {
        let account = deviceKeyAccount(for: hostID)
        let nonInteractive = LAContext()
        nonInteractive.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: nonInteractive
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// Deletes the stored key ONLY when the user explicitly deletes a host (NEVER on auth failure!).
    public static func deleteDeviceKey(for hostID: UUID) {
        let account = deviceKeyAccount(for: hostID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Bridges `ClientDeviceKeyStorage` in `BeamCore` to iOS Keychain (`KeychainStore`).
public final class iOSClientKeychainAdapter: ClientDeviceKeyStorage, @unchecked Sendable {
    public init() {}

    public func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) {
        _ = KeychainStore.saveDeviceKey(keyBase64URL, for: hostID)
    }

    public func saveDeviceKeyWithStatus(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
        KeychainStore.saveDeviceKey(keyBase64URL, for: hostID)
    }

    public func deleteDeviceKey(for hostID: UUID) {
        KeychainStore.deleteDeviceKey(for: hostID)
    }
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
    @Published public var showMeasurementHUD: Bool { didSet { UserDefaults.standard.set(showMeasurementHUD, forKey: Keys.showHUD) } }
    @Published private var registeredKeyHostIDs: Set<UUID> = []

    public let clientDeviceID: String

    private enum Keys {
        static let hosts = "beamdesk.ipad.hosts.v2"
        static let deviceID = "beamdesk.ipad.deviceID"
        static let inputMode = "beamdesk.ipad.inputMode"
        static let naturalScroll = "beamdesk.ipad.naturalScroll"
        static let trackpadSens = "beamdesk.ipad.trackpadSens"
        static let haptics = "beamdesk.ipad.haptics"
        static let autoClipboard = "beamdesk.ipad.autoClipboard"
        static let autoReconnect = "beamdesk.ipad.autoReconnect"
        static let showHUD = "beamdesk.ipad.showMeasurementHUD"
    }

    public init() {
        // Step 5 ([B]#1): Purge legacy iPad PINs and old device tokens on startup!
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
        self.hapticsEnabled = ud.object(forKey: Keys.haptics) as? Bool ?? true
        self.autoClipboardSync = ud.object(forKey: Keys.autoClipboard) as? Bool ?? true
        self.autoReconnect = ud.object(forKey: Keys.autoReconnect) as? Bool ?? true
        self.showMeasurementHUD = ud.object(forKey: Keys.showHUD) as? Bool ?? true
        // Query Keychain metadata ONCE at startup instead of on every SwiftUI body evaluation.
        self.registeredKeyHostIDs = Set(self.hosts.compactMap { KeychainStore.hasStoredDeviceKey(for: $0.id) ? $0.id : nil })
    }

    public func upsertHost(_ host: SavedHost) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.insert(host, at: 0)
        }
    }

    /// Saves host connection metadata from a temporary 2-minute QR payload and returns the ephemeral 256-bit QR key
    /// (which is used ONCE for pairing and then replaced by the persistent Keychain key issued after Mac approval).
    public func upsertFromPairingPayload(_ payload: PairingPayload) -> (host: SavedHost, oneTimePairingKey: Data?) {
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

    public func deleteHost(_ host: SavedHost) {
        hosts.removeAll { $0.id == host.id }
        KeychainStore.deleteDeviceKey(for: host.id)
        registeredKeyHostIDs.remove(host.id)
    }

    public func markDeviceKeyRegistered(for hostID: UUID) {
        registeredKeyHostIDs.insert(hostID)
    }

    public func markConnected(_ hostID: UUID) {
        if let idx = hosts.firstIndex(where: { $0.id == hostID }) {
            hosts[idx].lastConnectedAt = Date()
        }
    }

    public func hasRegisteredKey(for hostID: UUID) -> Bool {
        registeredKeyHostIDs.contains(hostID)
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Keys.hosts)
        }
    }
}
