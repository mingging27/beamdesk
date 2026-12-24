import Foundation
import BeamCore

/// An iPad that scanned the QR code and waits for a click on the Mac.
public struct PendingPairingRequest: Identifiable, Sendable {
    public let id = UUID()
    public let connectionID: ObjectIdentifier
    public let clientDeviceID: String
    public let clientDeviceName: String
    private let answer: OnceContinuation<Bool>

    public init(
        connectionID: ObjectIdentifier,
        clientDeviceID: String,
        clientDeviceName: String,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        self.connectionID = connectionID
        self.clientDeviceID = clientDeviceID
        self.clientDeviceName = clientDeviceName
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
    func hostServerRequestManualApproval(connectionID: ObjectIdentifier, deviceID: String, deviceName: String) async -> Bool
    func hostServerCancelPendingApproval(for connectionID: ObjectIdentifier, reason: String)
    func hostServerDidEncounterVersionMismatch(_ message: String)
}

public extension HostServerDelegate {
    func hostServerDidEncounterVersionMismatch(_ message: String) {}
}
