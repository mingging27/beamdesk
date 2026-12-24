import Foundation

/// Removes deprecated UserDefaults credentials on startup so keys are kept solely in Keychain.
public enum LegacyCredentialCleaner {
    static let legacyMacUserDefaultsKeys: [String] = [
        "beamdesk.host.pin",
        "beamdesk.host.trustedDevices",
        "beamdesk.host.deviceToken",
        "beamdesk.host.authToken",
        "beamdesk.host.requireApproval"
    ]

    public static func purgeMacLegacyDefaults(_ defaults: UserDefaults = .standard) {
        for key in legacyMacUserDefaultsKeys {
            defaults.removeObject(forKey: key)
        }
    }
}
