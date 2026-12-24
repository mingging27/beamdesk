import Foundation
import BeamCore

/// An iPad that scanned the QR code and waits for a click on the Mac.
public struct PendingPairingRequest: Identifiable, Sendable {
    public struct Details: Sendable {
        public let connectionID: ObjectIdentifier
        /// Whatever the iPad calls itself.
        public let deviceName: String
        /// The same as on the screen of that iPad.
        public let number: String
    }

    public let id = UUID()
    public let details: Details
    private let answer: OnceContinuation<Bool>

    public init(details: Details, continuation: CheckedContinuation<Bool, Never>) {
        self.details = details
        self.answer = OnceContinuation(continuation)
    }

    public func resolve(approved: Bool) {
        answer.resume(returning: approved)
    }
}

public protocol HostServerDelegate: AnyObject, Sendable {
    func hostServerDidLog(_ message: String, level: BeamLogLevel)
    func hostServerClientConnected(deviceName: String)
    func hostServerClientDisconnected(reason: String)
    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry)
    func hostServerDidUpdateConfig(_ config: StreamConfig)
    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String)
    func hostServerRegisteredDeviceUpdated(_ device: RegisteredDevice?)
    func hostServerPairingSessionConsumed()
    func hostServerRequestManualApproval(of request: PendingPairingRequest.Details) async -> Bool
    func hostServerCancelPendingApproval(for connectionID: ObjectIdentifier, reason: String)
    func hostServerDidEncounterVersionMismatch(_ message: String)
}

public extension HostServerDelegate {
    func hostServerDidEncounterVersionMismatch(_ message: String) {}
}
