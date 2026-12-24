import Foundation

/// Structured severity level for BeamDesk host activity and security logs.
public enum BeamLogLevel: String, Sendable, Equatable, Codable {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
    case success = "SUCCESS"
}
