import Foundation
import Security
import LocalAuthentication
import BeamCore

/// Keeps the 256-bit device key that a Mac issued, so that the iPad can log in again without a QR code. Reading it takes
/// Touch ID or the iPad's passcode.
enum KeychainStore {
    private static let service = "com.beamdesk.ipad.credentials.v2"
    private static let legacyService = "com.beamdesk.ipad.credentials"

    /// Removes what older versions of the app stored.
    static func purgeLegacyCredentials() {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: legacyService] as [CFString: Any] as CFDictionary)
    }

    /// Reports only a status code when it fails, never the key.
    @discardableResult
    static func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
        guard PairingKeyCodec.decode256BitKey(keyBase64URL) != nil else {
            return .failed(statusCode: errSecParam)
        }
        let key = Data(keyBase64URL.utf8)
        return KeychainUpsertPolicy.upsert(
            update: { SecItemUpdate(item(for: hostID), [kSecValueData: key] as CFDictionary) },
            add: {
                if let access = SecAccessControlCreateWithFlags(
                    kCFAllocatorDefault, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil
                ), SecItemAdd(item(for: hostID, [kSecValueData: key, kSecAttrAccessControl: access]), nil) == errSecSuccess {
                    return errSecSuccess
                }
                // On an iPad without a passcode. The app still asks before it uses the key.
                return SecItemAdd(
                    item(for: hostID, [kSecValueData: key, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]), nil
                )
            }
        )
    }

    /// - Parameter authContext: one in which the person has already used Touch ID or the passcode.
    static func loadDeviceKeyData(for hostID: UUID, authContext: LAContext) -> Data? {
        var result: AnyObject?
        let query = item(for: hostID, [
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: authContext
        ])
        guard SecItemCopyMatching(query, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8) else { return nil }
        return PairingKeyCodec.decode256BitKey(key)
    }

    /// Only looks whether there is a key, without asking for Touch ID.
    static func hasStoredDeviceKey(for hostID: UUID) -> Bool {
        let silent = LAContext()
        silent.interactionNotAllowed = true
        let query = item(for: hostID, [
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: silent
        ])
        var result: AnyObject?
        return [errSecSuccess, errSecInteractionNotAllowed].contains(SecItemCopyMatching(query, &result))
    }

    /// Only for a Mac that the person removes from the list, never because a login failed.
    static func deleteDeviceKey(for hostID: UUID) {
        SecItemDelete(item(for: hostID))
    }

    private static func item(for hostID: UUID, _ more: [CFString: Any] = [:]) -> CFDictionary {
        var item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: "devicekey.\(hostID.uuidString)"
        ]
        item.merge(more) { $1 }
        return item as CFDictionary
    }
}

/// Lets the connection save the key it was given in the Keychain.
final class KeychainDeviceKeyStorage: ClientDeviceKeyStorage {
    func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
        KeychainStore.saveDeviceKey(keyBase64URL, for: hostID)
    }
}
