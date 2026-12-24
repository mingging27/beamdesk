import XCTest
import CryptoKit
@testable import BeamCore

final class Step5_3BugFixTests: XCTestCase {

    private final class DummyConn: NSObject {}

    // MARK: - S1: Pairing while server is OFF & QR invalidation on network-change restart

    func testS1PairingFromStoppedServerProducesValidAuthQRAndRestartClearsQR() async throws {
        let host = HostAuthCoordinator(hostID: "mac-s1")
        var serverRunning = false
        var displayedQR: PairingSessionManager.ActivePairing? = nil

        // Simulates real HostServer.start(): always calls stop() -> cancelPairing() first, then starts listening.
        let startServer: () async throws -> Void = {
            host.pairingManager.cancelPairing()
            serverRunning = true
        }

        // 1. Server is OFF when user clicks [페어링] -> server starts FIRST, THEN QR is created and authenticates!
        let result = await HostPairingLifecycle.startPairing(
            isServerRunning: { serverRunning },
            startServer: startServer,
            beginPairing: { host.pairingManager.beginPairing() }
        )
        guard case let .started(qr) = result else {
            return XCTFail("서버 시작 후 페어링 QR이 생성되어야 합니다.")
        }
        displayedQR = qr
        XCTAssertTrue(serverRunning)

        // Verify iPad can actually authenticate with that QR!
        let clientAuth = ClientAuthCoordinator()
        let hello = clientAuth.beginHandshake(clientDeviceID: "ipad-s1", authMode: .pairing)
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)
        host.onTCPConnected(connID: connID)
        let helloOut = host.handleClientHello(hello, pathKind: .homeWiFi, remoteKey: "192.168.0.50", connID: connID)
        guard case let .sendServerHello(serverHello) = helloOut else {
            return XCTFail("꺼진 서버에서 만든 QR로 인증 시도가 성공해야 합니다 (실제: \(helloOut)).")
        }
        guard case let .verified(confirm, _) = clientAuth.verifyServerHello(serverHello, authKeyData: qr.keyData, clientDeviceName: "Owner iPad") else {
            return XCTFail("클라이언트가 QR 키로 ServerHello를 검증할 수 있어야 합니다.")
        }
        guard case .requiresManualApproval = host.verifyAuthConfirm(confirm, connID: connID) else {
            return XCTFail("호스트가 QR 키로 AuthConfirm을 검증하고 승인 대기에 들어가야 합니다.")
        }

        // 2. Server start failure -> returns `.failed` reason and does NOT show a broken QR
        struct StartErr: LocalizedError { var errorDescription: String? { "허용된 수신 주소가 없습니다." } }
        let failResult = await HostPairingLifecycle.startPairing(
            isServerRunning: { false },
            startServer: { throw StartErr() },
            beginPairing: { host.pairingManager.beginPairing() }
        )
        guard case let .failed(reason) = failResult else {
            return XCTFail("서버 시작 실패 시 QR 대신 오류 사유를 돌려줘야 합니다.")
        }
        XCTAssertTrue(reason.contains("수신 주소"))

        // 3. Server restarts due to network change while QR is on screen -> QR cleared & user notice returned!
        _ = host.pairingManager.beginPairing()
        displayedQR = host.pairingManager.peekActive()
        XCTAssertNotNil(displayedQR)
        let notice = HostPairingLifecycle.invalidatePairingOnServerRestart(hadActivePairing: displayedQR != nil) {
            host.pairingManager.cancelPairing()
            displayedQR = nil
        }
        XCTAssertNil(displayedQR, "서버 재시작 시 화면의 QR도 함께 사라져야 합니다.")
        XCTAssertNil(host.pairingManager.peekActive())
        XCTAssertEqual(notice, "네트워크가 바뀌었습니다. 다시 페어링하세요")
    }
}
