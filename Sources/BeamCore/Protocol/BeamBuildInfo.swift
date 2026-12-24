import Foundation

/// Build metadata stamped into Mac (`build_mac_app.sh`) and iPad (`Xcode` build phase) Info.plists.
/// Displayed in both Settings views and the iPad measurement HUD so installed builds are always identifiable.
public enum BeamBuildInfo {
    public static var appVersion: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "1.0.0" : raw
    }

    public static var gitCommit: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "BeamGitCommit") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "dev" : raw
    }

    public static var buildDate: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "BeamBuildDate") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "local" : raw
    }

    public static var protocolVersion: UInt8 {
        BeamWire.protocolVersion
    }

    /// Full version summary for Settings screens (e.g. `v1.0.0 (abc1234 · 2026-12-24 · proto v7)`).
    public static var displaySummary: String {
        "v\(appVersion) (\(gitCommit) · \(buildDate) · proto v\(protocolVersion))"
    }

    /// Compact version badge for the iPad measurement HUD (e.g. `abc1234 · 2026-12-24 · v7`).
    public static var compactBadge: String {
        "\(gitCommit) · \(buildDate) · v\(protocolVersion)"
    }
}
