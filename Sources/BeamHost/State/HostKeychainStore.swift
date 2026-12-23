import Foundation
import Security
import BeamCore

/// macOS Keychain storage for the single registered personal iPad and its 256-bit persistent device key.
/// Replaces legacy `UserDefaults` storage (`beamdesk.host.trustedDevices` / `beamdesk.host.pin`).
public enum HostKeychainStore {
    private static let service = "com.beamdesk.host.registeredDevice"
    private static let account = "primary"

    public static func save(_ device: RegisteredDevice) {
        guard let data = try? JSONEncoder().encode(device) else { return }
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

    public static func load() -> RegisteredDevice? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let device = try? JSONDecoder().decode(RegisteredDevice.self, from: data),
              device.authKeyData != nil else {
            return nil
        }
        return device
    }

    public static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
