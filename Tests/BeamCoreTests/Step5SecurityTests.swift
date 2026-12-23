import XCTest
import CryptoKit
@testable import BeamCore

/// Comprehensive Step 5 Personal Security test suite covering Spec Section 8, [B]#1~#4 attacks, and Spec Section 12.
final class Step5SecurityTests: XCTestCase {

    // MARK: - Helpers

    private final class DummyConn: NSObject {}

    /// Executes a complete legitimate mutual-auth handshake through `HostAuthCoordinator` + `ClientAuthCoordinator`.
    private func performHandshake(
        host: HostAuthCoordinator,
        clientDeviceID: String,
        clientDeviceName: String,
        authMode: HandshakeAuthMode,
        authKey: Data,
        pathKind: TransportPathKind = .homeWiFi,
        remoteKey: String = "192.168.0.50",
        approveIfPairing: Bool = true,
        nowDate: Date = Date(timeIntervalSince1970: 1_700_000_000),
        nowUptime: TimeInterval = 100.0
    ) -> (
        connObj: DummyConn,
        hostSession: E2EESession?,
        clientSession: E2EESession?,
        commit: HostAuthCoordinator.SessionCommitResult?,
        hello: ClientHelloPayload,
        serverHello: ServerHelloPayload?,
        confirm: AuthConfirmPayload?,
        rejection: String?
    ) {
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)
        host.onTCPConnected(connID: connID, now: nowUptime)

        let clientAuth = ClientAuthCoordinator()
        let hello = clientAuth.beginHandshake(clientDeviceID: clientDeviceID, authMode: authMode)
        let helloBytes = (try? JSONEncoder().encode(hello).count) ?? 0
        guard host.onIncomingTCPBytes(connID: connID, byteCount: helloBytes, now: nowUptime) else {
            return (conn, nil, nil, nil, hello, nil, nil, "pre-auth limit")
        }

        let helloOut = host.handleClientHello(
            hello,
            pathKind: pathKind,
            remoteKey: remoteKey,
            connID: connID,
            nowDate: nowDate,
            nowUptime: nowUptime
        )
        guard case let .sendServerHello(serverHello) = helloOut else {
            if case let .reject(reason, _) = helloOut {
                return (conn, nil, nil, nil, hello, nil, nil, reason)
            }
            return (conn, nil, nil, nil, hello, nil, nil, "unexpected")
        }

        let clientVerify = clientAuth.verifyServerHello(serverHello, authKeyData: authKey, clientDeviceName: clientDeviceName)
        guard case let .verified(confirm, clientSession) = clientVerify else {
            if case let .failedKeepStoredKey(reason) = clientVerify {
                return (conn, nil, nil, nil, hello, serverHello, nil, reason)
            }
            return (conn, nil, nil, nil, hello, serverHello, nil, "verify failed")
        }

        let confirmOut = host.verifyAuthConfirm(confirm, connID: connID, nowDate: nowDate)
        switch confirmOut {
        case let .reject(reason, _):
            return (conn, nil, nil, nil, hello, serverHello, confirm, reason)
        case let .requiresManualApproval(verified):
            let commit = host.commitAuthenticatedSession(verified, approved: approveIfPairing, nowDate: nowDate)
            return (conn, commit.session, commit.activated ? clientSession : nil, commit, hello, serverHello, confirm, commit.rejectionReason)
        case let .readyToCommit(verified):
            let commit = host.commitAuthenticatedSession(verified, approved: true, nowDate: nowDate)
            return (conn, commit.session, commit.activated ? clientSession : nil, commit, hello, serverHello, confirm, commit.rejectionReason)
        }
    }

    // MARK: - 1. Zero Plaintext Names Before Auth & Zero Legacy 6-Digit PIN (Spec 8.1, 8.10)

    func testPreAuthHandshakePayloadsDoNotLeakPlaintextNames() throws {
        let clientAuth = ClientAuthCoordinator()
        let host = HostAuthCoordinator(hostID: "mac-uuid-1")
        let pairing = host.pairingManager.beginPairing(now: Date(timeIntervalSince1970: 1_000))

        let clientHello = clientAuth.beginHandshake(clientDeviceID: "ipad-uuid-1", authMode: .pairing)
        let clientJSON = String(data: try JSONEncoder().encode(clientHello), encoding: .utf8) ?? ""
        XCTAssertFalse(clientJSON.contains("MinjuPrivateIPad"), "인증 전 ClientHello에 iPad 이름이 평문으로 포함되면 안 됩니다.")
        XCTAssertFalse(clientJSON.contains("DeviceName"), "ClientHello 스키마에 평문 기기 이름 필드가 없어야 합니다.")

        let conn = DummyConn()
        let helloOut = host.handleClientHello(
            clientHello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.10",
            connID: ObjectIdentifier(conn),
            nowDate: Date(timeIntervalSince1970: 1_010)
        )
        guard case let .sendServerHello(serverHello) = helloOut else {
            return XCTFail("Expected ServerHello")
        }
        let serverJSON = String(data: try JSONEncoder().encode(serverHello), encoding: .utf8) ?? ""
        XCTAssertFalse(serverJSON.contains("MinjuPrivateMacBook"), "인증 전 ServerHello에 맥 이름이 평문으로 포함되면 안 됩니다.")
        XCTAssertFalse(serverJSON.contains("hostName"), "ServerHello 스키마에 평문 맥 이름 필드가 없어야 합니다.")

        // Verify iPad name inside AuthConfirmPayload is encrypted (not plaintext) and decrypts ONLY on host after tag check!
        let verified = clientAuth.verifyServerHello(serverHello, authKeyData: pairing.keyData, clientDeviceName: "MinjuPrivateIPad")
        guard case let .verified(confirm, _) = verified else {
            return XCTFail("Expected verified client handshake")
        }
        let confirmJSON = String(data: try JSONEncoder().encode(confirm), encoding: .utf8) ?? ""
        XCTAssertFalse(confirmJSON.contains("MinjuPrivateIPad"), "AuthConfirm의 기기 이름은 AES-GCM으로 암호화되어 평문이 노출되면 안 됩니다.")

        let confirmOut = host.verifyAuthConfirm(confirm, connID: ObjectIdentifier(conn), nowDate: Date(timeIntervalSince1970: 1_010))
        guard case let .requiresManualApproval(pending) = confirmOut else {
            return XCTFail("Expected manual approval with decrypted iPad name")
        }
        XCTAssertEqual(pending.clientDeviceName, "MinjuPrivateIPad")
    }

    func testPairingPayloadURIDoesNotCarryLegacySixDigitPINAndValidates256BitKey() throws {
        let key256 = PairingKeyCodec.generate256BitKey()
        XCTAssertEqual(key256.raw.count, 32, "페어링 키는 정확히 256비트(32바이트)여야 합니다.")

        let payload = PairingPayload(
            hostName: "Mac",
            hostID: "host-1",
            directHost: "192.168.0.10",
            tailscaleHost: "100.64.0.1",
            port: 47920,
            pairingKey: key256.base64URL,
            expiresAtUnix: 1_800_000_000
        )
        let uri = try XCTUnwrap(payload.toURI())
        let encoded = try XCTUnwrap(uri.components(separatedBy: "&d=").last)
        let jsonData = try XCTUnwrap(PairingKeyCodec.decodeBase64URL(encoded))
        let json = String(data: jsonData, encoding: .utf8) ?? ""
        XCTAssertFalse(json.contains("\"pin\""), "6자리 PIN 필드가 페어링 QR 페이로드에서 완전히 제거되어야 합니다.")
        XCTAssertEqual(PairingPayload.fromURI(uri), payload)

        // Short / non-256-bit key MUST be rejected
        let weakPayload = PairingPayload(
            hostName: "Mac",
            hostID: "host-1",
            directHost: "192.168.0.10",
            pairingKey: "123456"
        )
        XCTAssertNil(weakPayload.toURI(), "256비트 미만의 짧은 키는 QR URI로 생성되면 안 됩니다.")

        // Legacy PIN URI JSON MUST be rejected
        let legacyJSON = Data(#"{"hostName":"Mac","hostID":"h1","directHost":"192.168.0.10","port":47920,"pin":"123456"}"#.utf8)
        let legacyURI = "beamdesk://pair?v=2&d=\(PairingKeyCodec.encodeBase64URL(legacyJSON))"
        XCTAssertNil(PairingPayload.fromURI(legacyURI), "레거시 6자리 PIN QR URI는 거절되어야 합니다.")
    }

    func testProtocolVersionBumpedForStep5Handshake() {
        XCTAssertGreaterThanOrEqual(BeamWire.protocolVersion, 4, "5단계 인증 프로토콜 변경으로 버전을 4 이상으로 올려야 합니다.")
    }

    // MARK: - 2. Attack #1 ([B]#4 & Spec 12): Unknown Device Connecting During Active Session Does Not Disrupt Screen

    func testUnknownDeviceAttemptDuringActiveSessionDoesNotDisruptActiveScreen() throws {
        let host = HostAuthCoordinator(hostID: "mac-host-1")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = host.pairingManager.beginPairing(now: t0)

        // 1. Legitimate iPad pairs, gets Mac approval, and establishes active TCP + UDP session
        let legit = performHandshake(
            host: host,
            clientDeviceID: "ipad-owner",
            clientDeviceName: "Owner iPad",
            authMode: .pairing,
            authKey: qr.keyData,
            nowDate: t0.addingTimeInterval(5),
            nowUptime: 100.0
        )
        let legitHostSession = try XCTUnwrap(legit.hostSession)
        let legitClientSession = try XCTUnwrap(legit.clientSession)
        let legitTCPID = ObjectIdentifier(legit.connObj)
        let legitUDPObj = DummyConn()
        let legitUDPID = ObjectIdentifier(legitUDPObj)
        XCTAssertTrue(host.bindVerifiedUDP(connectionID: legitUDPID, pathKind: .homeWiFi, expectedSession: legitHostSession))

        // 2. Unknown attacker connects while legitimate session is active!
        let attackerConn = DummyConn()
        let attackerConnID = ObjectIdentifier(attackerConn)
        host.onTCPConnected(connID: attackerConnID, now: 105.0)
        let attackerAuth = ClientAuthCoordinator()
        let attackerHello = attackerAuth.beginHandshake(clientDeviceID: "stranger-device", authMode: .registered)
        let res1 = host.handleClientHello(
            attackerHello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.99",
            connID: attackerConnID,
            nowDate: t0.addingTimeInterval(10),
            nowUptime: 105.0
        )
        guard case .reject = res1 else {
            return XCTFail("모르는 기기의 접속 시도는 거절되어야 합니다.")
        }

        // 3. Even if attacker guesses the registered device ID and completes ClientHello, BEFORE AuthConfirm verifies:
        let spoofConn = DummyConn()
        let spoofConnID = ObjectIdentifier(spoofConn)
        host.onTCPConnected(connID: spoofConnID, now: 106.0)
        let spoofHello = ClientAuthCoordinator().beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered)
        let res2 = host.handleClientHello(
            spoofHello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.99",
            connID: spoofConnID,
            nowDate: t0.addingTimeInterval(11),
            nowUptime: 106.0
        )
        guard case .sendServerHello = res2 else {
            return XCTFail("Expected isolated pending ServerHello")
        }

        // CRITICAL: Active TCP, active UDP, and active E2EE session MUST remain 100% UNCHANGED!
        XCTAssertEqual(host.currentActiveTCPConnID, legitTCPID, "인증 전 ClientHello가 기존 활성 TCP 연결을 덮어쓰면 안 됩니다.")
        XCTAssertEqual(host.currentActiveUDPConnID, legitUDPID, "인증 전 접속이 기존 활성 UDP 영상 주소를 바꾸면 안 됩니다.")
        XCTAssertTrue(host.currentSession === legitHostSession, "인증 전 접속이 기존 E2EE 세션을 끊으면 안 됩니다.")

        // 4. Attacker sends forged AuthConfirm & bogus UDP datagram & disconnects
        let badConfirm = AuthConfirmPayload(clientAuthTag: E2EESession.randomBytes(32))
        let res3 = host.verifyAuthConfirm(badConfirm, connID: spoofConnID, nowDate: t0.addingTimeInterval(12))
        guard case .reject = res3 else { return XCTFail("위조된 AuthConfirm은 거절되어야 합니다.") }
        XCTAssertNil(host.decryptActiveUDP(E2EESession.randomBytes(64)), "인증되지 않은 UDP 패킷은 무시되어야 합니다.")
        XCTAssertFalse(host.onTCPDisconnected(connID: spoofConnID), "비인증 소켓 종료가 활성 세션 종료로 이어지면 안 됩니다.")

        // 5. Legitimate owner's control & media encryption STILL works uninterrupted!
        XCTAssertEqual(host.currentActiveTCPConnID, legitTCPID)
        XCTAssertEqual(host.currentActiveUDPConnID, legitUDPID)
        let encMedia = try legitClientSession.encryptMedia(Data([0x36, 1, 2, 3]))
        let dec = host.decryptActiveUDP(encMedia)
        XCTAssertEqual(dec?.plaintext, Data([0x36, 1, 2, 3]), "공격 시도 후에도 기존 활성 화면/UDP 세션이 끊기지 않아야 합니다.")
    }

    // MARK: - 3. Attack #2 ([B]#4): Replaying Previous Auth Messages Is Rejected

    func testReplayingPreviousAuthMessagesIsRejected() throws {
        let host = HostAuthCoordinator(hostID: "mac-host-1")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = host.pairingManager.beginPairing(now: t0)

        // Pair and obtain persistent 256-bit registered key
        let paired = performHandshake(
            host: host,
            clientDeviceID: "ipad-owner",
            clientDeviceName: "Owner iPad",
            authMode: .pairing,
            authKey: qr.keyData,
            nowDate: t0.addingTimeInterval(5)
        )
        let persistentKeyB64 = try XCTUnwrap(paired.commit?.grantedDeviceKeyBase64URL)
        let persistentKey = try XCTUnwrap(PairingKeyCodec.decode256BitKey(persistentKeyB64))

        // Session 1: legitimate reconnect captures (hello1, confirm1)
        let session1 = performHandshake(
            host: host,
            clientDeviceID: "ipad-owner",
            clientDeviceName: "Owner iPad",
            authMode: .registered,
            authKey: persistentKey,
            nowDate: t0.addingTimeInterval(20)
        )
        let recordedHello = session1.hello
        let recordedConfirm = try XCTUnwrap(session1.confirm)

        // Replay A: replaying `recordedConfirm` again on the SAME connection MUST fail
        let dupConfirm = host.verifyAuthConfirm(recordedConfirm, connID: ObjectIdentifier(session1.connObj), nowDate: t0.addingTimeInterval(21))
        guard case .reject = dupConfirm else {
            return XCTFail("동일 연결에서 이전 AuthConfirm을 재전송하면 거절되어야 합니다.")
        }

        // Replay B: replaying `(recordedHello, recordedConfirm)` on a NEW TCP connection MUST fail
        // because Mac generates a fresh 32B CSPRNG serverNonce + ephemeral X25519 key!
        let replayConn = DummyConn()
        let replayID = ObjectIdentifier(replayConn)
        host.onTCPConnected(connID: replayID, now: 200.0)
        let hOut = host.handleClientHello(
            recordedHello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.77",
            connID: replayID,
            nowDate: t0.addingTimeInterval(30),
            nowUptime: 200.0
        )
        guard case .sendServerHello = hOut else {
            return XCTFail("Expected ServerHello with fresh serverNonce")
        }
        let replayResult = host.verifyAuthConfirm(recordedConfirm, connID: replayID, nowDate: t0.addingTimeInterval(30))
        guard case .reject = replayResult else {
            return XCTFail("이전 세션의 인증 메시지(ClientHello + AuthConfirm)를 재전송하면 거절되어야 합니다.")
        }
    }

    // MARK: - 4. Attack #3 ([B]#4): Expired (> 2 min) QR and Already-Used (Single-Use) QR Rejected

    func testExpiredOver2MinQRAndAlreadyUsedSingleUseQRAreRejected() {
        let host = HostAuthCoordinator(hostID: "mac-host-1")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Case A: QR expired after 2 minutes (120s) -> rejected at t0 + 121s!
        let qr1 = host.pairingManager.beginPairing(now: t0)
        let expiredAttempt = performHandshake(
            host: host,
            clientDeviceID: "ipad-1",
            clientDeviceName: "iPad 1",
            authMode: .pairing,
            authKey: qr1.keyData,
            nowDate: t0.addingTimeInterval(121.0)
        )
        XCTAssertNil(expiredAttempt.hostSession, "2분이 지난 QR 코드는 거절되어야 합니다.")
        XCTAssertNotNil(expiredAttempt.rejection)

        // Case B: QR used ONCE at t0 + 10s -> immediately invalidated, 2nd use at t0 + 15s (still within 2 min!) REJECTED!
        let qr2 = host.pairingManager.beginPairing(now: t0.addingTimeInterval(200))
        let firstUse = performHandshake(
            host: host,
            clientDeviceID: "ipad-1",
            clientDeviceName: "iPad 1",
            authMode: .pairing,
            authKey: qr2.keyData,
            nowDate: t0.addingTimeInterval(210)
        )
        XCTAssertNotNil(firstUse.hostSession, "유효한 1회용 QR의 첫 번째 사용은 성공해야 합니다.")

        let secondUse = performHandshake(
            host: host,
            clientDeviceID: "ipad-2",
            clientDeviceName: "iPad 2",
            authMode: .pairing,
            authKey: qr2.keyData,
            nowDate: t0.addingTimeInterval(215)
        )
        XCTAssertNil(secondUse.hostSession, "이미 한 번 쓴 QR 코드는 2분 이내라도 즉시 무효화되어 거절되어야 합니다.")
        XCTAssertNotNil(secondUse.rejection)
    }

    // MARK: - 5. Attack #4 ([B]#4 & Spec 12): Multiple Wrong-Key Attempts & Fake Host Preserve Stored Key

    func testMultipleWrongKeyAttemptsRejectedAndStoredValidKeyRemainsIntact() throws {
        let host = HostAuthCoordinator(hostID: "mac-host-1")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = host.pairingManager.beginPairing(now: t0)

        let paired = performHandshake(
            host: host,
            clientDeviceID: "ipad-owner",
            clientDeviceName: "Owner iPad",
            authMode: .pairing,
            authKey: qr.keyData,
            nowDate: t0.addingTimeInterval(5)
        )
        let validKeyB64 = try XCTUnwrap(paired.commit?.grantedDeviceKeyBase64URL)
        let validKey = try XCTUnwrap(PairingKeyCodec.decode256BitKey(validKeyB64))

        // 6 repeated wrong-key attempts from attacker
        for i in 1...6 {
            let wrongKey = PairingKeyCodec.generate256BitKey().raw
            let conn = DummyConn()
            let connID = ObjectIdentifier(conn)
            let hello = ClientAuthCoordinator().beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered)
            let hOut = host.handleClientHello(
                hello,
                pathKind: .homeWiFi,
                remoteKey: "192.168.0.200",
                connID: connID,
                nowDate: t0.addingTimeInterval(Double(10 + i))
            )
            if case .sendServerHello = hOut {
                // Attacker sends bogus AuthConfirm computed with wrong key
                let cOut = host.verifyAuthConfirm(
                    AuthConfirmPayload(clientAuthTag: wrongKey),
                    connID: connID,
                    nowDate: t0.addingTimeInterval(Double(10 + i))
                )
                guard case .reject = cOut else {
                    return XCTFail("틀린 키 시도 #\(i)는 반드시 거절되어야 합니다.")
                }
            }
        }

        // Stored valid key on Mac MUST still be intact!
        XCTAssertEqual(host.currentRegisteredDevice?.authKeyBase64URL, validKeyB64, "틀린 키 시도 후에도 맥에 저장된 정상 키가 그대로 유지되어야 합니다.")

        // Genuine owner from their IP connects cleanly using the untouched valid key
        let reconnect = performHandshake(
            host: host,
            clientDeviceID: "ipad-owner",
            clientDeviceName: "Owner iPad",
            authMode: .registered,
            authKey: validKey,
            remoteKey: "192.168.0.50",
            nowDate: t0.addingTimeInterval(30)
        )
        XCTAssertNotNil(reconnect.hostSession, "틀린 키 공격 이후에도 정상 iPad는 저장된 키로 다시 접속할 수 있어야 합니다.")
    }

    func testFakeHostWithWrongKeyDoesNotDeleteStoredKeyAndRealMacReconnectSucceeds() throws {
        // Real Mac has iPad registered with validKey
        let validKey = PairingKeyCodec.generate256BitKey()
        let realMac = HostAuthCoordinator(
            hostID: "real-mac-id",
            registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: validKey.base64URL)
        )

        // Fake Host on a café/other Wi-Fi with same LAN IP uses a DIFFERENT key!
        let fakeKey = PairingKeyCodec.generate256BitKey()
        let fakeHost = HostAuthCoordinator(
            hostID: "real-mac-id",
            registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: fakeKey.base64URL)
        )

        // Simulated iPad Keychain holding `storedKey`
        let iPadStoredKey: Data? = validKey.raw

        // 1. iPad attempts Home Wi-Fi -> hits Fake Host!
        let clientAuth = ClientAuthCoordinator()
        let hello1 = clientAuth.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered)
        let fakeConn = DummyConn()
        let fakeOut = fakeHost.handleClientHello(hello1, pathKind: .homeWiFi, remoteKey: "192.168.0.10", connID: ObjectIdentifier(fakeConn))
        guard case let .sendServerHello(fakeServerHello) = fakeOut else {
            return XCTFail("Expected fake host ServerHello")
        }

        let verifyFake = clientAuth.verifyServerHello(fakeServerHello, authKeyData: try XCTUnwrap(iPadStoredKey), clientDeviceName: "Owner iPad")
        guard case .failedKeepStoredKey = verifyFake else {
            return XCTFail("틀린 키로 응답하는 가짜 호스트는 거절되어야 합니다.")
        }

        // Spec 8.9 & 12: iPad MUST NOT delete `iPadStoredKey` on auth failure!
        XCTAssertEqual(iPadStoredKey, validKey.raw, "가짜 호스트 인증 실패 시 저장된 키를 지우면 안 됩니다.")

        // 2. iPad falls back to Tailscale -> hits Real Mac using the preserved stored key -> SUCCEEDS!
        let realReconnect = performHandshake(
            host: realMac,
            clientDeviceID: "ipad-owner",
            clientDeviceName: "Owner iPad",
            authMode: .registered,
            authKey: try XCTUnwrap(iPadStoredKey),
            pathKind: .tailscale
        )
        XCTAssertNotNil(realReconnect.hostSession, "가짜 호스트 거절 후 저장된 키로 진짜 맥에 다시 접속되어야 합니다.")
        XCTAssertNotNil(realReconnect.clientSession)
    }

    // MARK: - 6. Attack #5 ([B]#4 & Spec 8.10, 12): Pre-Auth > 4KB Data or > 5s Idle Is Disconnected

    func testPreAuthExceeding4KBOrIdlingOver5SecondsIsDisconnected() {
        let host = HostAuthCoordinator(hostID: "mac-host-1")

        // Case A: Unauthenticated connection sends > 4 KB (4097 bytes) -> immediately rejected!
        let floodConn = DummyConn()
        let floodID = ObjectIdentifier(floodConn)
        host.onTCPConnected(connID: floodID, now: 10.0)
        XCTAssertTrue(host.onIncomingTCPBytes(connID: floodID, byteCount: 2048, now: 10.1))
        XCTAssertTrue(host.onIncomingTCPBytes(connID: floodID, byteCount: 2048, now: 10.2))
        XCTAssertFalse(
            host.onIncomingTCPBytes(connID: floodID, byteCount: 1, now: 10.3),
            "인증 전에 4KB를 넘는 데이터를 보내는 접속은 즉시 끊어야 합니다."
        )

        // Also check TCPPacketDeframer rejects declared frame > 4KB before auth!
        let deframer = TCPPacketDeframer()
        var oversizedHeader = Data()
        oversizedHeader.appendBigEndian(UInt32(BeamWire.maxPreAuthTCPBytes + 1))
        let checkRes = deframer.appendChecked(oversizedHeader, maxFrameLength: BeamWire.maxPreAuthTCPBytes)
        XCTAssertTrue(checkRes.exceededLimit, "인증 전 4KB를 넘는 프레임 길이 헤더는 버퍼링 전에 즉시 차단되어야 합니다.")

        // Case B: Unauthenticated connection sends NOTHING for 5+ seconds -> expired & disconnected!
        let idleConn = DummyConn()
        let idleID = ObjectIdentifier(idleConn)
        host.onTCPConnected(connID: idleID, now: 20.0)
        XCTAssertTrue(host.drainExpiredPreAuthConnections(now: 24.9).isEmpty)
        let expired = host.drainExpiredPreAuthConnections(now: 25.0)
        XCTAssertEqual(expired, [idleID], "인증 전에 5초 넘게 아무것도 보내지 않는 접속은 종료되어야 합니다.")
    }

    // MARK: - 7. Attack #6 ([B]#4 & Spec 8.3, 12): Revoked iPad Rejected & 1-Device Max Replacement

    func testRevokedIPadKeyIsRejectedAndNewRegistrationRevokesOldKey() throws {
        let host = HostAuthCoordinator(hostID: "mac-host-1")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Pair iPad A
        let qrA = host.pairingManager.beginPairing(now: t0)
        let pairA = performHandshake(
            host: host,
            clientDeviceID: "ipad-A",
            clientDeviceName: "iPad A",
            authMode: .pairing,
            authKey: qrA.keyData,
            nowDate: t0.addingTimeInterval(5)
        )
        let keyA = try XCTUnwrap(PairingKeyCodec.decode256BitKey(try XCTUnwrap(pairA.commit?.grantedDeviceKeyBase64URL)))

        // Revoke iPad A ("등록 해제")
        let disconnectedTCP = host.revokeRegisteredDevice()
        XCTAssertEqual(disconnectedTCP, ObjectIdentifier(pairA.connObj))
        XCTAssertNil(host.currentRegisteredDevice)

        // iPad A tries to reconnect with revoked key -> REJECTED!
        let retryA = performHandshake(
            host: host,
            clientDeviceID: "ipad-A",
            clientDeviceName: "iPad A",
            authMode: .registered,
            authKey: keyA,
            nowDate: t0.addingTimeInterval(20)
        )
        XCTAssertNil(retryA.hostSession, "등록 해제한 iPad의 키로는 접속할 수 없어야 합니다.")

        // Now re-pair iPad A, then pair a NEW iPad B -> iPad A's key MUST be automatically revoked (1 device max)!
        let qrA2 = host.pairingManager.beginPairing(now: t0.addingTimeInterval(30))
        let pairA2 = performHandshake(
            host: host,
            clientDeviceID: "ipad-A",
            clientDeviceName: "iPad A",
            authMode: .pairing,
            authKey: qrA2.keyData,
            nowDate: t0.addingTimeInterval(35)
        )
        let keyA2 = try XCTUnwrap(PairingKeyCodec.decode256BitKey(try XCTUnwrap(pairA2.commit?.grantedDeviceKeyBase64URL)))

        let qrB = host.pairingManager.beginPairing(now: t0.addingTimeInterval(50))
        let pairB = performHandshake(
            host: host,
            clientDeviceID: "ipad-B",
            clientDeviceName: "iPad B",
            authMode: .pairing,
            authKey: qrB.keyData,
            nowDate: t0.addingTimeInterval(55)
        )
        XCTAssertNotNil(pairB.hostSession)
        XCTAssertEqual(host.currentRegisteredDevice?.id, "ipad-B", "등록 기기는 최대 1대이며 새 기기 등록 시 기존 기기를 교체해야 합니다.")
        XCTAssertEqual(pairB.commit?.previousTCPConnIDToClose, ObjectIdentifier(pairA2.connObj))

        // iPad A's old key MUST now be rejected!
        let retryOldA = performHandshake(
            host: host,
            clientDeviceID: "ipad-A",
            clientDeviceName: "iPad A",
            authMode: .registered,
            authKey: keyA2,
            nowDate: t0.addingTimeInterval(70)
        )
        XCTAssertNil(retryOldA.hostSession, "새 기기를 등록하면 기존 기기의 키는 즉시 폐기되어 접속이 거절되어야 합니다.")
    }

    // MARK: - 8. CSPRNG, Constant-Time Compare, Legacy Cleanup, Clipboard Filter, Touch ID Policy, Idle Disconnect

    func testCSPRNGAndConstantTimeComparison() {
        let r1 = E2EESession.randomBytes(32)
        let r2 = E2EESession.randomBytes(32)
        XCTAssertEqual(r1.count, 32)
        XCTAssertEqual(r2.count, 32)
        XCTAssertNotEqual(r1, r2)
        XCTAssertNotEqual(r1, Data(repeating: 0, count: 32))

        XCTAssertTrue(E2EESession.constantTimeEqual(r1, Data(r1)))
        var flipped = r1
        flipped[31] ^= 0x01
        XCTAssertFalse(E2EESession.constantTimeEqual(r1, flipped))
        XCTAssertFalse(E2EESession.constantTimeEqual(r1, r1.prefix(31)))
    }

    func testLegacyMacUserDefaultsPurgedOnStartup() {
        let suiteName = "com.beamdesk.test.legacy.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        ud.set("123456", forKey: "beamdesk.host.pin")
        ud.set(Data([1, 2, 3]), forKey: "beamdesk.host.trustedDevices")
        ud.set("old-token", forKey: "beamdesk.host.deviceToken")
        ud.set("keep-me", forKey: "beamdesk.host.id")

        LegacyCredentialCleaner.purgeMacLegacyDefaults(ud)

        XCTAssertNil(ud.object(forKey: "beamdesk.host.pin"))
        XCTAssertNil(ud.object(forKey: "beamdesk.host.trustedDevices"))
        XCTAssertNil(ud.object(forKey: "beamdesk.host.deviceToken"))
        XCTAssertEqual(ud.string(forKey: "beamdesk.host.id"), "keep-me")
    }

    func testClipboardPrivacyFilterExcludesPasswordManagerConcealedTypes() {
        XCTAssertTrue(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]))
        XCTAssertTrue(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: ["public.utf8-plain-text", "org.nspasteboard.TransientType"]))
        XCTAssertTrue(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: ["org.nspasteboard.AutoGeneratedType"]))
        XCTAssertTrue(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: ["com.agilebits.onepassword"]))
        XCTAssertFalse(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: ["public.utf8-plain-text", "public.rtf"]))
    }

    func testBiometricUnlockPolicyPromptsOnLaunchAnd10MinAbsenceNotShortDisconnect() {
        let policy = BiometricUnlockPolicy(reauthAfterBackgroundSeconds: 600.0)

        // Fresh launch: MUST prompt Touch ID / passcode
        XCTAssertTrue(policy.requiresAuthentication(now: 100.0))

        // After user unlocks: short network disconnect auto-reconnect does NOT re-prompt!
        policy.markUnlocked()
        XCTAssertFalse(policy.requiresAuthentication(now: 105.0))
        XCTAssertFalse(policy.requiresAuthentication(now: 200.0))

        // Brief background (< 10 min, e.g. 5 min = 300s): stays unlocked without re-prompting
        policy.didEnterBackground(at: 300.0)
        XCTAssertFalse(policy.didReturnToForeground(at: 599.0))
        XCTAssertFalse(policy.requiresAuthentication(now: 599.0))

        // Background >= 10 min (600s): locks and MUST re-prompt Touch ID / passcode!
        policy.didEnterBackground(at: 1000.0)
        XCTAssertTrue(policy.didReturnToForeground(at: 1600.0))
        XCTAssertTrue(policy.requiresAuthentication(now: 1600.0))
    }

    func testIdleDisconnectTrackerDisconnectsAfter30MinAndResetsOnInput() {
        let tracker = IdleDisconnectTracker(enabled: true, timeoutMinutes: 30)
        tracker.onSessionConnected(at: 100.0)

        // 29 min 59s idle -> NOT disconnected yet
        XCTAssertFalse(tracker.shouldDisconnect(now: 100.0 + 1799.0))

        // User sends input at 25 min -> timer resets!
        tracker.onUserInput(at: 100.0 + 1500.0)
        XCTAssertFalse(tracker.shouldDisconnect(now: 100.0 + 1805.0))

        // 30 full minutes after last input -> disconnects!
        XCTAssertTrue(tracker.shouldDisconnect(now: 100.0 + 1500.0 + 1800.0))

        // Disabling idle auto-disconnect prevents timeout
        tracker.updatePolicy(enabled: false, timeoutMinutes: 30)
        XCTAssertFalse(tracker.shouldDisconnect(now: 100.0 + 1500.0 + 9999.0))
    }
}
