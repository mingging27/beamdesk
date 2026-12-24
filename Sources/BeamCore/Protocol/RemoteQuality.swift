import Foundation

/// How much data a connection from outside may use. Resolution stays the same, so text is as sharp as at home.
public enum RemoteQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case saver
    case standard
    case high

    public var id: String { rawValue }

    var maxFPS: Int {
        switch self {
        case .saver: return 30
        case .standard, .high: return 60
        }
    }

    var maxBitrateKbps: Int {
        switch self {
        case .saver: return 4_000
        case .standard: return 8_000
        case .high: return 12_000
        }
    }

    public var displayName: String {
        let name: String
        switch self {
        case .saver: name = "데이터 절약"
        case .standard: name = "보통"
        case .high: name = "높음"
        }
        return "\(name) (최대 \(maxFPS)fps · \(maxBitrateKbps / 1_000)Mbps)"
    }
}

extension StreamConfig {
    /// The settings within what the connection allows. From outside it starts carefully, because the first seconds on
    /// a phone hotspot are unsteady. The bitrate decides how much data is used. More frames only make each one smaller,
    /// and then it arrives sooner.
    public func limited(to path: TransportPathKind, isSettled: Bool) -> StreamConfig {
        guard path == .tailscale else { return self }
        var limited = self
        limited.fps = min(fps, isSettled ? remoteQuality.maxFPS : 30)
        limited.targetBitrateKbps = min(targetBitrateKbps, isSettled ? remoteQuality.maxBitrateKbps : 3_000)
        return limited
    }
}
