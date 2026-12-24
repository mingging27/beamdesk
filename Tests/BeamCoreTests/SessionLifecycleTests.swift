import XCTest
import CryptoKit
@testable import BeamCore

final class SessionLifecycleTests: XCTestCase {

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

    // MARK: - S3: Disconnect before approval MUST NOT register new key, revoke old key, or leave a dead active session

    func testS3DisconnectBeforeApprovalKeepsOldKeyAndLeavesNoActiveSession() throws {
        let oldKey = PairingKeyCodec.generate256BitKey()
        let host = HostAuthCoordinator(
            hostID: "mac-s3",
            registeredDevice: RegisteredDevice(id: "ipad-s3", name: "Existing iPad", authKeyBase64URL: oldKey.base64URL)
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = host.pairingManager.beginPairing(now: t0)

        // 1. iPad starts re-pairing and completes crypto handshake -> enters awaiting manual approval!
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)
        host.onTCPConnected(connID: connID, now: 100.0)

        let clientAuth = ClientAuthCoordinator()
        let hello = clientAuth.beginHandshake(clientDeviceID: "ipad-s3", authMode: .pairing)
        guard case let .sendServerHello(serverHello) = host.handleClientHello(
            hello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.50",
            connID: connID,
            nowDate: t0.addingTimeInterval(5),
            nowUptime: 100.0
        ) else {
            return XCTFail("Expected ServerHello")
        }
        guard case let .verified(confirm, _) = clientAuth.verifyServerHello(serverHello, authKeyData: qr.keyData, clientDeviceName: "Existing iPad") else {
            return XCTFail("Expected verified ServerHello")
        }
        guard case let .requiresManualApproval(verified) = host.verifyAuthConfirm(confirm, connID: connID, nowDate: t0.addingTimeInterval(6)) else {
            return XCTFail("Expected requiresManualApproval")
        }

        // 2. iPad TCP connection drops BEFORE user clicks [승인] on Mac!
        _ = host.onTCPDisconnected(connID: connID)

        // 3. User clicks [승인] late -> MUST NOT activate session or overwrite/revoke existing key!
        let commit = host.commitAuthenticatedSession(verified, approved: true, nowDate: t0.addingTimeInterval(10))
        XCTAssertFalse(commit.activated, "승인 전에 연결이 끊긴 기기는 등록·활성화되면 안 됩니다.")
        XCTAssertNil(host.currentSession, "끊긴 연결이 활성 세션으로 남으면 안 됩니다.")
        XCTAssertNil(host.currentActiveTCPConnID)
        XCTAssertEqual(host.currentRegisteredDevice?.authKeyBase64URL, oldKey.base64URL, "기존 등록 키가 폐기되면 안 됩니다.")

        // 4. Verify the iPad can STILL connect using its existing key!
        let reconnectConn = DummyConn()
        let reconnectID = ObjectIdentifier(reconnectConn)
        host.onTCPConnected(connID: reconnectID, now: 120.0)
        let client2 = ClientAuthCoordinator()
        let hello2 = client2.beginHandshake(clientDeviceID: "ipad-s3", authMode: .registered)
        guard case let .sendServerHello(sh2) = host.handleClientHello(
            hello2,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.50",
            connID: reconnectID,
            nowDate: t0.addingTimeInterval(20),
            nowUptime: 120.0
        ) else {
            return XCTFail("기존 키로 다시 접속할 수 있어야 합니다.")
        }
        guard case let .verified(cf2, _) = client2.verifyServerHello(sh2, authKeyData: oldKey.raw, clientDeviceName: "Existing iPad") else {
            return XCTFail("기존 키 검증 성공해야 합니다.")
        }
        guard case let .readyToCommit(v2) = host.verifyAuthConfirm(cf2, connID: reconnectID, nowDate: t0.addingTimeInterval(20)) else {
            return XCTFail("기존 키 AuthConfirm 성공해야 합니다.")
        }
        let commit2 = host.commitAuthenticatedSession(v2, approved: true, nowDate: t0.addingTimeInterval(20))
        XCTAssertTrue(commit2.activated, "기존 키로 정상 접속이 가능해야 합니다.")

        // 5. Verify 60-second approval waiting timeout expires stale approval requests!
        let qr2 = host.pairingManager.beginPairing(now: t0.addingTimeInterval(30))
        let slowConn = DummyConn()
        let slowID = ObjectIdentifier(slowConn)
        host.onTCPConnected(connID: slowID, now: 200.0)
        let client3 = ClientAuthCoordinator()
        let hello3 = client3.beginHandshake(clientDeviceID: "ipad-slow", authMode: .pairing)
        guard case let .sendServerHello(sh3) = host.handleClientHello(
            hello3, pathKind: .homeWiFi, remoteKey: "192.168.0.51", connID: slowID,
            nowDate: t0.addingTimeInterval(35), nowUptime: 200.0
        ),
        case let .verified(cf3, _) = client3.verifyServerHello(sh3, authKeyData: qr2.keyData, clientDeviceName: "Slow iPad"),
        case .requiresManualApproval = host.verifyAuthConfirm(cf3, connID: slowID, nowDate: t0.addingTimeInterval(36), nowUptime: 200.0) else {
            return XCTFail("Expected slow pairing request")
        }
        XCTAssertTrue(host.drainExpiredPreAuthConnections(now: 259.0).isEmpty, "60초 미만에는 승인 대기가 만료되면 안 됩니다.")
        let expiredApproval = host.drainExpiredPreAuthConnections(now: 261.0)
        XCTAssertEqual(expiredApproval, [slowID], "승인 대기는 최대 60초 뒤 만료되어야 합니다.")
    }

    // MARK: - S4: BiometricUnlockPolicy must use sleep-inclusive ContinuousClock & disconnect active session after >= 10 min

    func testS4BiometricPolicyUsesSleepInclusiveClockAndDisconnectsActiveSessionAfter10MinAbsence() {
        final class RecordingTransport: ClientTransportLayer, @unchecked Sendable {
            var onTCPReady: (@Sendable () -> Void)?
            var onTCPPacket: (@Sendable (OuterPacket) -> Void)?
            var onTCPClosed: (@Sendable (String) -> Void)?
            var onUDPReady: (@Sendable () -> Void)?
            var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
            var onUDPFailed: (@Sendable (String) -> Void)?
            var onBytesTransferred: (@Sendable (Int, Int) -> Void)?
            private let lock = NSLock()
            private var _disconnectCount = 0
            var disconnectCount: Int { lock.withLock { _disconnectCount } }
            func connect(address: String, port: UInt16, timeoutSeconds: Int) {}
            func startUDP(address: String, port: UInt16) {}
            func disconnect() { lock.withLock { _disconnectCount += 1 } }
            func sendTCP(_ packet: OuterPacket) {}
            func sendUDP(_ packet: OuterPacket) {}
        }
        final class MemKeyStore: ClientDeviceKeyStorage, @unchecked Sendable {
            private let lock = NSLock()
            private var map: [UUID: String] = [:]
            func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) { lock.withLock { map[hostID] = keyBase64URL } }
            func deleteDeviceKey(for hostID: UUID) { lock.withLock { _ = map.removeValue(forKey: hostID) } }
        }

        // 1. Verify the app's default BiometricUnlockPolicy uses ContinuousClock (ticks during iPad sleep), NOT systemUptime!
        let defaultPolicy = BiometricUnlockPolicy()
        XCTAssertEqual(defaultPolicy.clockSource, .continuousClock, "앱 기본 시계는 잠자는 동안에도 흐르는 ContinuousClock이어야 합니다.")

        // 2. Verify injected clock drives background/foreground checks without passing explicit `now:`
        final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: TimeInterval = 1_000.0
            func read() -> TimeInterval { lock.withLock { value } }
            func set(_ v: TimeInterval) { lock.withLock { value = v } }
        }
        let clock = FakeClock()
        let policy = BiometricUnlockPolicy(reauthAfterBackgroundSeconds: 600.0) {
            clock.read()
        }
        XCTAssertEqual(policy.clockSource, .injected)
        XCTAssertTrue(policy.requiresAuthentication())

        let key = PairingKeyCodec.generate256BitKey()
        let hostID = UUID()
        let keyStore = MemKeyStore()
        keyStore.saveDeviceKey(key.base64URL, for: hostID)

        let host = HostAuthCoordinator(
            hostID: hostID.uuidString,
            registeredDevice: RegisteredDevice(id: "ipad-s4", name: "iPad", authKeyBase64URL: key.base64URL)
        )
        let transport = RecordingTransport()
        let secureSession = ClientSecureSessionController(transport: transport, keyStore: keyStore)
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)
        host.onTCPConnected(connID: connID, now: 1.0)

        let hello = secureSession.beginHandshake(clientDeviceID: "ipad-s4", authMode: .registered, authKeyData: key.raw)
        guard case let .sendServerHello(sh) = host.handleClientHello(hello, pathKind: .homeWiFi, remoteKey: "192.168.0.60", connID: connID),
              let shData = try? JSONEncoder().encode(sh),
              case .sentAuthConfirm = secureSession.handleServerHello(shData, clientDeviceName: "iPad") else {
            return XCTFail("Expected handshake to succeed")
        }
        _ = secureSession.confirmHostInfoAuthenticated(hostID: hostID, grantedDeviceKey: nil)
        policy.markUnlocked()
        XCTAssertTrue(secureSession.isAuthenticated)
        XCTAssertFalse(policy.requiresAuthentication())

        // Short background (< 10 min): keeps active session alive
        policy.didEnterBackground()
        clock.set(1_500.0) // +500s
        let shortReauth = secureSession.handleForegroundReturn(unlockPolicy: policy)
        XCTAssertFalse(shortReauth, "10분 미만 자리 비움에서는 재인증이 필요 없어야 합니다.")
        XCTAssertTrue(secureSession.isAuthenticated)
        XCTAssertEqual(transport.disconnectCount, 0)

        // Long sleep/background (>= 10 min): MUST disconnect live session and require Touch ID again!
        policy.didEnterBackground()
        clock.set(2_200.0) // +700s (simulated iPad sleep)
        let longReauth = secureSession.handleForegroundReturn(unlockPolicy: policy)
        XCTAssertTrue(longReauth, "10분 이상 자리 비움(잠자기 포함) 후 복귀 시 재인증이 필요합니다.")
        XCTAssertTrue(policy.requiresAuthentication())
        XCTAssertFalse(secureSession.isAuthenticated, "10분 이상 지난 뒤 살아 있던 기존 연결은 반드시 끊어야 합니다.")
        XCTAssertEqual(transport.disconnectCount, 1, "기존 TCP/UDP 연결을 실제로 끊어야 합니다.")
        XCTAssertFalse(
            secureSession.shouldAutoReconnectOnUnexpectedClose(autoReconnectSettingEnabled: true, userRequestedDisconnect: false),
            "재인증 대기 상태에서 자동 재연결로 우회하면 안 됩니다."
        )
    }

    // MARK: - S5: Graceful termination waits for input release + server stop (bounded by 2s timeout)

    func testS5GracefulShutdownWaitsForCleanupAndBoundsStalledShutdownByTimeout() async {
        final class CleanupLog: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []
            func append(_ e: String) { lock.withLock { events.append(e) } }
            func snapshot() -> [String] { lock.withLock { events } }
        }

        let log = CleanupLog()
        let completedInTime = await GracefulShutdownCoordinator.run(timeoutSeconds: 2.0) {
            log.append("releaseInputs")
            try? await Task.sleep(nanoseconds: 30_000_000)
            log.append("stopServer")
        }
        XCTAssertTrue(completedInTime, "정상 종료 정리는 2초 안에 완료되어야 합니다.")
        XCTAssertEqual(log.snapshot(), ["releaseInputs", "stopServer"])

        let start = Date()
        let timedOutResult = await GracefulShutdownCoordinator.run(timeoutSeconds: 0.12) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(timedOutResult, "시간 초과 시 종료를 무한 대기하지 않고 탈출해야 합니다.")
        XCTAssertLessThan(elapsed, 0.5, "지정한 타임아웃 내에 종료 응답을 반환해야 합니다.")
    }

    // MARK: - S6: Keychain save uses SecItemUpdate first, adds only on errSecItemNotFound, reports status without leaking key

    func testS6KeychainUpsertUpdatesFirstAndSurfacesErrorCodeWithoutLeakingKey() {
        var addCalls = 0
        // 1. Existing item -> update succeeds without calling add
        let updated = KeychainUpsertPolicy.upsert(
            update: { KeychainUpsertPolicy.successStatus },
            add: { addCalls += 1; return KeychainUpsertPolicy.successStatus }
        )
        XCTAssertEqual(updated, .updated)
        XCTAssertEqual(addCalls, 0, "기존 항목이 있으면 SecItemUpdate만 호출하고 SecItemAdd는 호출하지 않아야 합니다.")

        // 2. Item not found (-25300) -> falls back to SecItemAdd
        let added = KeychainUpsertPolicy.upsert(
            update: { KeychainUpsertPolicy.itemNotFoundStatus },
            add: { addCalls += 1; return KeychainUpsertPolicy.successStatus }
        )
        XCTAssertEqual(added, .added)
        XCTAssertEqual(addCalls, 1)

        // 3. Update fails with error other than not-found -> returns error code without touching add
        let updateErr = KeychainUpsertPolicy.upsert(
            update: { -25308 },
            add: { addCalls += 1; return KeychainUpsertPolicy.successStatus }
        )
        XCTAssertEqual(updateErr, .failed(statusCode: -25308))
        XCTAssertEqual(addCalls, 1)

        // 4. Add fails -> returns error code
        let addErr = KeychainUpsertPolicy.upsert(
            update: { KeychainUpsertPolicy.itemNotFoundStatus },
            add: { -34018 }
        )
        XCTAssertEqual(addErr, .failed(statusCode: -34018))

        // 5. ClientSecureSessionController surfaces Keychain save error to UI without leaking key bytes!
        final class FailingKeyStore: ClientDeviceKeyStorage, @unchecked Sendable {
            func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) {}
            func saveDeviceKeyWithStatus(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
                .failed(statusCode: -34018)
            }
            func deleteDeviceKey(for hostID: UUID) {}
        }
        final class StubTransport: ClientTransportLayer, @unchecked Sendable {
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

        let host = HostAuthCoordinator(hostID: "mac-s6")
        let qr = host.pairingManager.beginPairing()
        let client = ClientSecureSessionController(transport: StubTransport(), keyStore: FailingKeyStore())
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)
        host.onTCPConnected(connID: connID)
        let hello = client.beginHandshake(clientDeviceID: "ipad-s6", authMode: .pairing, authKeyData: qr.keyData)
        guard case let .sendServerHello(sh) = host.handleClientHello(hello, pathKind: .homeWiFi, remoteKey: "192.168.0.70", connID: connID),
              let shData = try? JSONEncoder().encode(sh),
              case .sentAuthConfirm = client.handleServerHello(shData, clientDeviceName: "iPad") else {
            return XCTFail("Expected pairing handshake to succeed")
        }
        let granted = PairingKeyCodec.generate256BitKey()
        _ = client.confirmHostInfoAuthenticated(hostID: UUID(), grantedDeviceKey: granted.base64URL)
        guard let errMsg = client.lastKeySaveError else {
            return XCTFail("Keychain 저장 실패 시 화면에 알릴 오류 메시지를 남겨야 합니다.")
        }
        XCTAssertTrue(errMsg.contains("-34018"), "오류 코드가 메시지에 포함되어야 합니다.")
        XCTAssertFalse(errMsg.contains(granted.base64URL), "오류 메시지에 실제 키 내용이 절대 포함되면 안 됩니다.")
    }

    // MARK: - S7: Auth rate limit keys strictly on remote IP (ignores changing port & clientDeviceID) and prunes stale records

    func testS7AuthRateLimiterAccumulatesByIPOnlyAcrossChangingPortsAndDeviceIDsAndPrunesStaleEntries() {
        let validKey = PairingKeyCodec.generate256BitKey()
        let host = HostAuthCoordinator(
            hostID: "mac-s7",
            registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: validKey.base64URL)
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Attacker connects 5 times from the SAME IP with DIFFERENT ephemeral ports and DIFFERENT clientDeviceIDs
        for attempt in 0..<5 {
            let conn = DummyConn()
            let connID = ObjectIdentifier(conn)
            host.onTCPConnected(connID: connID)
            let client = ClientAuthCoordinator()
            let hello = client.beginHandshake(clientDeviceID: "attacker-\(attempt)", authMode: .registered)
            let out = host.handleClientHello(
                hello,
                pathKind: .homeWiFi,
                remoteKey: "192.168.0.200:\(50_000 + attempt)",
                connID: connID,
                nowDate: t0.addingTimeInterval(Double(attempt))
            )
            guard case .reject = out else {
                return XCTFail("잘못된 기기 시도 \(attempt)는 거절되어야 합니다.")
            }
        }

        // 6th attempt from the SAME IP (even with yet another port & even guessing the real owner's deviceID) MUST be locked out!
        let sixthConn = DummyConn()
        let sixthID = ObjectIdentifier(sixthConn)
        host.onTCPConnected(connID: sixthID)
        let client6 = ClientAuthCoordinator()
        let hello6 = client6.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered)
        let lockedOut = host.handleClientHello(
            hello6,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.200:59999",
            connID: sixthID,
            nowDate: t0.addingTimeInterval(10.0)
        )
        guard case let .reject(reason, _) = lockedOut else {
            return XCTFail("같은 IP에서 포트·기기 ID를 바꿔 5회 실패하면 6번째는 보안 잠금으로 차단되어야 합니다.")
        }
        XCTAssertTrue(reason.contains("보안 잠금"), "보안 잠금 메시지가 반환되어야 합니다 (실제: \(reason)).")

        // Stale records MUST be pruned when old enough (e.g. > 1 hour after lockout expiry)
        let limiter = AuthRateLimiter(maxFailuresBeforeLock: 5)
        for i in 0..<20 {
            _ = limiter.recordFailure(for: "10.0.0.\(i)", now: t0)
        }
        XCTAssertEqual(limiter.trackedEntryCount, 20)
        // Advance 2 hours and trigger prune via lookup/failure on a new IP
        _ = limiter.lockoutRemainingSeconds(for: "10.0.1.1", now: t0.addingTimeInterval(7_200))
        XCTAssertEqual(limiter.trackedEntryCount, 0, "오래된 인증 실패 기록은 자동으로 정리되어야 합니다.")
    }

    // MARK: - S8: Roll back partial listeners on start failure & close stale/unauthenticated UDP connections after 10s

    func testS8PartialStartCancelsEarlierListenersAndStaleUDPConnectionsAreReapedAfter10Seconds() {
        // 1. Rollback helper: if 3rd bind fails, listeners 1 & 2 MUST all be cancelled!
        var cancelled: [String] = []
        struct BindFail: Error {}
        XCTAssertThrowsError(
            try ListenerStartTransaction.bindAll(
                ["192.168.0.10-tcp", "192.168.0.10-udp", "100.64.0.10-tcp"],
                create: { name in
                    if name == "100.64.0.10-tcp" { throw BindFail() }
                    return name
                },
                cancel: { name in cancelled.append(name) }
            )
        )
        XCTAssertEqual(cancelled, ["192.168.0.10-tcp", "192.168.0.10-udp"], "중간에 실패하면 먼저 연 수신 소켓을 모두 취소해야 합니다.")

        // 2. UDPConnectionReaper: closes unauthenticated & old-session UDP connections after 10s without valid packet,
        //    while keeping the current active UDP connection alive.
        let reaper = UDPConnectionReaper(idleTimeoutSeconds: 10.0)
        let activeObj = DummyConn()
        let oldSessionObj = DummyConn()
        let unauthedObj = DummyConn()
        let activeID = ObjectIdentifier(activeObj)
        let oldID = ObjectIdentifier(oldSessionObj)
        let unauthedID = ObjectIdentifier(unauthedObj)

        reaper.register(id: activeID, at: 100.0)
        reaper.register(id: oldID, at: 100.0)
        reaper.register(id: unauthedID, at: 100.0)

        // oldID had a valid packet at 102s before session switched; unauthedID never had any valid packet
        reaper.markValidPacket(id: oldID, at: 102.0)

        // At 109.5s: neither non-active connection has reached 10s since last valid/creation
        XCTAssertTrue(reaper.drainStaleConnections(activeUDPConnectionID: activeID, now: 109.5).isEmpty)

        // At 110.5s: unauthedID (>= 10s since 100.0) MUST be closed; oldID (8.5s since 102.0) & activeID stay
        let firstSweep = Set(reaper.drainStaleConnections(activeUDPConnectionID: activeID, now: 110.5))
        XCTAssertEqual(firstSweep, [unauthedID], "10초간 유효한 패킷이 없는 미인증 UDP 연결은 닫아야 합니다.")

        // At 113.0s: oldID (>= 10s since 102.0, not active) MUST be closed; activeID stays even with no packets!
        let secondSweep = Set(reaper.drainStaleConnections(activeUDPConnectionID: activeID, now: 113.0))
        XCTAssertEqual(secondSweep, [oldID], "이전 세션의 유휴 UDP 연결은 10초 뒤 닫아야 하며 현재 활성 연결은 유지해야 합니다.")
        XCTAssertEqual(reaper.trackedCount, 1)
    }

    // MARK: - Other Bug #1: Mac restart resets frameID to 1; host ignores unissued stale ACKs & iPad resets media pipeline on new E2EE session

    func testOtherBug1MacRestartResetsFrameIDTo1IgnoresStaleAck5000AndDisplaysFromFirstKeyframe() {
        // 1. Old session reached frame #5000 on iPad
        let reassembler = FrameReassembler(maxBufferedFrames: 20)
        let ackAccum = ClientAckAccumulator()
        let keyframeSched = KeyframeRequestScheduler(minIntervalSeconds: 0.25)
        let metrics = LatencyMetricsTracker()

        let oldFrame = EncodedVideoFrame(
            frameID: 5_000, timestampUs: 10_000_000, codec: .hevc, isKeyframe: true,
            width: 2360, height: 1534, ackedInputID: 1, encodeTimeUs: 5_000, payload: Data(repeating: 0xAA, count: 512)
        )
        let oldShards = FrameChunker.chunk(frame: oldFrame, fecEnabled: false)
        var oldAssembled: EncodedVideoFrame? = nil
        for s in oldShards {
            if let f = reassembler.ingest(s, now: 10.0).completedFrame { oldAssembled = f }
        }
        XCTAssertEqual(oldAssembled?.frameID, 5_000)
        _ = ackAccum.markProcessed(frameID: 5_000)
        metrics.recordInputSent(inputID: 1, at: 9.95)
        metrics.onInputCaptureResult(inputID: 1, captured: true, frameID: 5_000)
        metrics.onFramePresented(
            frameID: 5_000, ackedInputID: 1, encodeMs: 5.0, reassemblyMs: 1.0,
            decodeMs: 2.0, presentWaitMs: 1.0, hostTimestampUs: 10_000_000,
            frameCompletedAt: 9.99, presentedAt: 10.0
        )

        // 2. Mac app restarts -> new InFlightFrameController starts at frameID 1
        let newHostFlow = InFlightFrameController(targetFPS: 60)
        XCTAssertTrue(newHostFlow.didSubmitFrame(frameID: 1, wireBytes: 4_000, now: 20.0))

        // Stale retransmit ACK #5000 from before iPad finishes reset MUST be ignored by new Mac!
        let staleAck = FrameAckPacket(latestProcessedFrameID: 5_000, flags: .retransmit)
        let staleResult = newHostFlow.onFrameAck(staleAck, now: 20.02)
        XCTAssertFalse(staleResult.accepted, "새 세션에서 보낸 적 없는 프레임 번호(#5000)의 회신은 무시해야 합니다.")
        XCTAssertEqual(newHostFlow.inFlightCount, 1, "옛 회신 때문에 새 세션의 프레임 #1이 지워지거나 highestAcked가 올라가면 안 됩니다.")

        // 3. New E2EE session on iPad resets frame tracking via unified reset
        reassembler.reset()
        ackAccum.reset()
        keyframeSched.reset()
        metrics.resetFrameTracking()

        let newFrame = EncodedVideoFrame(
            frameID: 1, timestampUs: 20_000_000, codec: .hevc, isKeyframe: true,
            width: 2360, height: 1534, ackedInputID: 2, encodeTimeUs: 5_000, payload: Data(repeating: 0xBB, count: 512)
        )
        let newShards = FrameChunker.chunk(frame: newFrame, fecEnabled: false)
        var newAssembled: EncodedVideoFrame? = nil
        for s in newShards {
            if let f = reassembler.ingest(s, now: 20.05).completedFrame { newAssembled = f }
        }
        XCTAssertEqual(newAssembled?.frameID, 1, "새 세션 첫 키프레임(#1)이 정상 조립·표시되어야 합니다.")

        let ack1 = ackAccum.markProcessed(frameID: 1)
        XCTAssertEqual(ack1?.latestProcessedFrameID, 1)
        if let ack1 {
            let validResult = newHostFlow.onFrameAck(ack1, now: 20.06)
            XCTAssertTrue(validResult.accepted, "새 세션 첫 키프레임(#1) 회신이 정상 수락되어야 합니다.")
            XCTAssertEqual(newHostFlow.inFlightCount, 0)
        }

        // Metrics frame tracking must accept new session frame #1 without being stuck at maxPresentedFrameID = 5000
        metrics.recordInputSent(inputID: 2, at: 20.01)
        metrics.onInputCaptureResult(inputID: 2, captured: true, frameID: 1)
        metrics.onFramePresented(
            frameID: 1, ackedInputID: 2, encodeMs: 5.0, reassemblyMs: 1.0,
            decodeMs: 2.0, presentWaitMs: 1.0, hostTimestampUs: 20_000_000,
            frameCompletedAt: 20.05, presentedAt: 20.06
        )
        let snap = metrics.snapshot(now: 20.07, pathKind: .homeWiFi, inFlightFrames: 0, fps: 60, bitrateMbps: 4, codec: .hevc, width: 2360, height: 1534)
        XCTAssertEqual(snap.pendingCapturedClickCount, 0, "측정기 프레임 번호가 리셋되어 새 세션 #1 클릭이 정상 완료되어야 합니다.")
    }

    // MARK: - Other Bug #2: Mac is single config owner; pushes configSync to iPad; iPad sends partial patch; updateStreamConfig called once

    func testOtherBug2MacAuthoritativeConfigSyncAndPartialClientPatchWithoutClobberOrDoubleApply() throws {
        XCTAssertGreaterThanOrEqual(BeamWire.protocolVersion, 5, "설정 동기화 메시지 추가에 따라 프로토콜 버전을 5 이상으로 올려야 합니다.")

        // Mac starts with coding default, then Mac user turns audio ON and changes bitrate to 8 Mbps
        var macConfig = StreamConfig.codingDefault()
        macConfig.displayID = 1
        macConfig.audioEnabled = true
        macConfig.targetBitrateKbps = 8_000

        // iPad only switches display to #2 -> sends a partial patch with ONLY displayID set
        let displayPatch = StreamConfigPatch(displayID: 2)
        XCTAssertEqual(displayPatch.displayID, 2)
        XCTAssertNil(displayPatch.audioEnabled)
        XCTAssertNil(displayPatch.targetBitrateKbps)

        // Wire round-trip for partial patch and authoritative configSync
        let patchMsg = ControlMessage.updateConfigPatch(displayPatch)
        let patchInner = try patchMsg.encodeInner()
        let decodedPatch = try ControlMessage.decodeJSON(patchInner.dropFirst())
        XCTAssertEqual(decodedPatch, patchMsg)

        let merged = displayPatch.applied(to: macConfig)
        XCTAssertEqual(merged.displayID, 2)
        XCTAssertTrue(merged.audioEnabled, "iPad가 디스플레이만 바꿨을 때 맥의 오디오 설정을 덮어쓰면 안 됩니다.")
        XCTAssertEqual(merged.targetBitrateKbps, 8_000, "iPad가 디스플레이만 바꿨을 때 맥의 비트레이트를 덮어쓰면 안 됩니다.")

        let syncMsg = ControlMessage.configSync(activeConfig: merged, audioSampleRate: 48_000, audioChannels: 2)
        let syncInner = try syncMsg.encodeInner()
        let decodedSync = try ControlMessage.decodeJSON(syncInner.dropFirst())
        XCTAssertEqual(decodedSync, syncMsg)

        // Diff helper emits only changed fields
        var edited = merged
        edited.fps = 30
        let diff = StreamConfigPatch.diff(from: merged, to: edited)
        XCTAssertEqual(diff.fps, 30)
        XCTAssertNil(diff.displayID)
        XCTAssertNil(diff.audioEnabled)
    }

    // MARK: - Other Bug #6: Control message encryption and TCP send execute atomically on one serial queue

    func testOtherBug6SerializedControlSenderPreservesMonotonicSequenceUnderHeavyConcurrentSenders() throws {
        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let sharedHost = try hostPriv.sharedSecretFromKeyAgreement(with: clientPriv.publicKey)
        let sharedClient = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
        let salt = Data("control-order-test-salt".utf8)
        let hostSession = E2EESession(role: .host, sharedSecret: sharedHost, transcriptSalt: salt)
        let clientSession = E2EESession(role: .client, sharedSecret: sharedClient, transcriptSalt: salt)

        final class WireRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var packets: [OuterPacket] = []
            func append(_ pkt: OuterPacket) { lock.withLock { packets.append(pkt) } }
            func snapshot() -> [OuterPacket] { lock.withLock { packets } }
        }

        let recorder = WireRecorder()
        let sender = SerializedControlSender(label: "test.control.tx")
        let totalMessages = 400

        DispatchQueue.concurrentPerform(iterations: totalMessages) { i in
            let inner = Data("msg-\(i)".utf8)
            sender.encryptAndSend(
                sessionProvider: { hostSession },
                innerData: inner,
                send: { pkt in
                    // Inject a tiny delay on odd packets to maximize race pressure if not serialized
                    if i % 2 == 0 { Thread.sleep(forTimeInterval: 0.0001) }
                    recorder.append(pkt)
                }
            )
        }
        sender.flushForTesting()

        let wirePackets = recorder.snapshot()
        XCTAssertEqual(wirePackets.count, totalMessages, "동시 전송한 제어 메시지 \(totalMessages)건이 모두 전송되어야 합니다.")

        var decryptedCount = 0
        for pkt in wirePackets {
            XCTAssertEqual(pkt.type, .encryptedControl)
            let plain = try clientSession.decryptControl(pkt.payload)
            XCTAssertFalse(plain.isEmpty)
            decryptedCount += 1
        }
        XCTAssertEqual(decryptedCount, totalMessages, "암호화와 전송이 직렬화되어 재전송 오탐 없이 100% 복호화되어야 합니다.")
    }

    // MARK: - Other Bug #7: Spotlight (⌘Space) restored as OS-intercepted virtual bar shortcut

    func testOtherBug7SpotlightShortcutPresentInCatalogWithSystemFallback() {
        let spotlight = CodingShortcutCatalog.all.first { $0.id == "spotlight" }
        XCTAssertNotNil(spotlight, "⌘Space는 iPadOS가 가로채므로 Spotlight 버튼이 특수키 바 목록에 포함되어야 합니다.")
        XCTAssertEqual(spotlight?.disposition, .osReservedFallbackOnBar)
        XCTAssertEqual(spotlight?.systemShortcutFallback, .spotlight)
    }

    // MARK: - Other Bug #9: Small waste reductions (OuterPacket.encodedSize, RTT p10 0.1s cache, zero-copy ingest)

    func testOtherBug9OuterPacketEncodedSizeMatchesEncodeAndBaseRTTCachesFor100ms() {
        for payloadLen in [0, 1, 32, 1072, 4096] {
            let pkt = OuterPacket(type: .encryptedMedia, payload: Data(repeating: 0x5A, count: payloadLen))
            XCTAssertEqual(pkt.encodedSize, pkt.encode().count, "OuterPacket.encodedSize는 encode().count와 정확히 일치해야 합니다.")
        }

        let flow = InFlightFrameController(targetFPS: 60)
        // Warm up with initial samples at t=1.0
        for i in 0..<10 {
            flow.recordRTTSample(rttMs: 20.0 + Double(i), now: 1.0)
        }
        let firstP10 = flow.baseRTTMs(now: 1.0)
        // Within 0.1s, adding a spike/change reuses cached p10 without re-sorting on every call
        flow.recordRTTSample(rttMs: 5.0, now: 1.05)
        let cachedP10 = flow.baseRTTMs(now: 1.05)
        XCTAssertEqual(cachedP10, firstP10, accuracy: 0.001, "0.1초 이내에는 캐시된 RTT 하위 10% 값을 재사용해야 합니다.")

        // After 0.1s elapses (t=1.12), recomputes fresh p10 incorporating the new samples
        let refreshedP10 = flow.baseRTTMs(now: 1.12)
        XCTAssertLessThan(refreshedP10, firstP10, "0.1초가 지나면 최신 RTT 표본으로 하위 10% 값을 다시 계산해야 합니다.")
    }
}
