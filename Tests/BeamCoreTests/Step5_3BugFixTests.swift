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

    // MARK: - S2: Mac manual disconnect sends disconnect reason + 10s reconnect cooldown (network drop still auto-reconnects)

    func testS2ManualDisconnectRejectsAutoReconnectFor10sThenAllowsManualConnectWhileNetworkDropStillReconnects() throws {
        let key = PairingKeyCodec.generate256BitKey()
        let host = HostAuthCoordinator(
            hostID: "mac-s2",
            registeredDevice: RegisteredDevice(id: "ipad-s2", name: "Owner iPad", authKeyBase64URL: key.base64URL)
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        func tryConnect(at date: Date) -> HostAuthCoordinator.ClientHelloOutcome {
            let client = ClientAuthCoordinator()
            let hello = client.beginHandshake(clientDeviceID: "ipad-s2", authMode: .registered)
            let conn = DummyConn()
            let connID = ObjectIdentifier(conn)
            host.onTCPConnected(connID: connID)
            return host.handleClientHello(hello, pathKind: .homeWiFi, remoteKey: "192.168.0.50", connID: connID, nowDate: date)
        }

        // 1. Accidental network drop (NOT manual disconnect): immediate auto-reconnect at +1s MUST succeed!
        _ = host.clearActiveSession()
        if case .sendServerHello = tryConnect(at: t0.addingTimeInterval(1.0)) {
            // OK
        } else {
            return XCTFail("네트워크 끊김 직후 자동 재연결은 그대로 허용되어야 합니다.")
        }

        // 2. Mac-initiated manual disconnect at t0 + 5s:
        host.recordManualHostDisconnect(deviceID: "ipad-s2", nowDate: t0.addingTimeInterval(5.0))
        _ = host.clearActiveSession()

        // Within 10s (at +6s and +14.5s): auto-reconnect MUST be rejected with "맥에서 연결을 끊었습니다"!
        for dt in [6.0, 14.5] {
            let outcome = tryConnect(at: t0.addingTimeInterval(dt))
            guard case let .reject(reason, disconnect) = outcome else {
                return XCTFail("맥에서 직접 끊은 뒤 10초 내(\(dt)s) 자동 재접속은 거절되어야 합니다.")
            }
            XCTAssertTrue(disconnect)
            XCTAssertEqual(reason, "맥에서 연결을 끊었습니다")
        }

        // 3. After 10s (at +15.1s): user taps [다시 연결] -> MUST succeed (and rate limiter MUST NOT have locked out the user)!
        let afterCooldown = tryConnect(at: t0.addingTimeInterval(15.1))
        guard case .sendServerHello = afterCooldown else {
            return XCTFail("10초가 지난 뒤 사용자가 수동으로 다시 연결하면 성공해야 합니다 (실제: \(afterCooldown)).")
        }

        // 4. Verify client-side auto-reconnect stops on host rejection/disconnect, but stays active on unexpected network drop
        final class NoopTransport: ClientTransportLayer, @unchecked Sendable {
            var onTCPReady: (@Sendable () -> Void)?
            var onTCPPacket: (@Sendable (OuterPacket) -> Void)?
            var onTCPClosed: (@Sendable (String) -> Void)?
            var onUDPReady: (@Sendable () -> Void)?
            var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
            var onUDPFailed: (@Sendable (String) -> Void)?
            var onBytesTransferred: (@Sendable (Int, Int) -> Void)?
            func connect(address: String, port: UInt16, timeoutSeconds: Int) {}
            func startUDP(address: String, port: UInt16) {}
            func disconnect() {}
            func sendTCP(_ packet: OuterPacket) {}
            func sendUDP(_ packet: OuterPacket) {}
        }
        final class NoopKeyStore: ClientDeviceKeyStorage, @unchecked Sendable {
            func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) {}
            func deleteDeviceKey(for hostID: UUID) {}
        }
        let clientCtrl = ClientSecureSessionController(transport: NoopTransport(), keyStore: NoopKeyStore())
        _ = clientCtrl.beginHandshake(clientDeviceID: "ipad-s2", authMode: .registered, authKeyData: key.raw)
        XCTAssertTrue(clientCtrl.shouldAutoReconnectOnUnexpectedClose(autoReconnectSettingEnabled: true, userRequestedDisconnect: false))
        clientCtrl.handleHostRejectionOrDisconnect(reason: "맥에서 연결을 끊었습니다")
        XCTAssertFalse(
            clientCtrl.shouldAutoReconnectOnUnexpectedClose(autoReconnectSettingEnabled: true, userRequestedDisconnect: false),
            "맥의 연결 종료 또는 거절을 받으면 iPad는 자동 재연결을 멈춰야 합니다."
        )
        // Starting a fresh manual connection re-enables auto-reconnect for future unexpected drops
        _ = clientCtrl.beginHandshake(clientDeviceID: "ipad-s2", authMode: .registered, authKeyData: key.raw)
        XCTAssertTrue(clientCtrl.shouldAutoReconnectOnUnexpectedClose(autoReconnectSettingEnabled: true, userRequestedDisconnect: false))
    }
}
