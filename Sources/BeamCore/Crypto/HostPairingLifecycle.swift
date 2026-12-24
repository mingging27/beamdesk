import Foundation

/// Coordinates QR pairing lifecycle with server start/restart so QR keys are never invalidated by an async start().
public enum HostPairingLifecycle {
    public enum StartResult: Equatable, Sendable {
        case started(PairingSessionManager.ActivePairing)
        case failed(String)
    }

    static let networkChangedNotice = "네트워크가 바뀌었습니다. 다시 페어링하세요"

    @MainActor
    public static func startPairing(
        isServerRunning: () -> Bool,
        startServer: () async throws -> Void,
        beginPairing: () -> PairingSessionManager.ActivePairing
    ) async -> StartResult {
        if !isServerRunning() {
            do {
                try await startServer()
            } catch {
                return .failed(error.localizedDescription)
            }
            guard isServerRunning() else {
                return .failed("호스트 서버를 시작하지 못했습니다.")
            }
        }
        return .started(beginPairing())
    }

    public static func invalidatePairingOnServerRestart(
        hadActivePairing: Bool,
        cancelPairing: () -> Void
    ) -> String? {
        guard hadActivePairing else { return nil }
        cancelPairing()
        return networkChangedNotice
    }
}
