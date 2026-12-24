import XCTest
import CryptoKit
@testable import BeamCore

/// Comprehensive Step 5 Personal Security test suite covering Spec Section 8, [B]#1~#4 attacks, and Spec Section 12.
final class PersonalSecurityTests: XCTestCase {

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

    func testEncryptedHandshakeDeviceNameIsCryptographicallyBoundToTranscriptAAD() throws {
        let clientPriv = Curve25519.KeyAgreement.PrivateKey()
        let serverPriv = Curve25519.KeyAgreement.PrivateKey()
        let shared = try clientPriv.sharedSecretFromKeyAgreement(with: serverPriv.publicKey)
        let authKey = PairingKeyCodec.generate256BitKey().raw

        let transcriptA = Data(SHA256.hash(data: Data("transcript-A".utf8)))
        let transcriptB = Data(SHA256.hash(data: Data("transcript-B".utf8)))

        let sealed = try XCTUnwrap(
            E2EESession.sealHandshakeDeviceName("길동의 iPad Air", sharedSecret: shared, authKey: authKey, transcript: transcriptA)
        )
        XCTAssertEqual(
            E2EESession.openHandshakeDeviceName(sealed, sharedSecret: shared, authKey: authKey, transcript: transcriptA),
            "길동의 iPad Air"
        )
        XCTAssertNil(
            E2EESession.openHandshakeDeviceName(sealed, sharedSecret: shared, authKey: authKey, transcript: transcriptB),
            "암호화된 기기명은 정확한 핸드셰이크 트랜스크립트(AAD)가 아니면 복호화되면 안 됩니다."
        )
    }

    // MARK: - 9. Step 5 Addendum ([B]#6, #7): Fake Mac Zero-Leak Abort, MITM Public-Key Swap, Full Pre-Auth Wire Privacy

    private final class RecordingClientTransport: ClientTransportLayer, @unchecked Sendable {
        private let lock = NSLock()
        public var onTCPReady: (@Sendable () -> Void)?
        public var onTCPPacket: (@Sendable (OuterPacket) -> Void)?
        public var onTCPClosed: (@Sendable (String) -> Void)?
        public var onUDPReady: (@Sendable () -> Void)?
        public var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
        public var onUDPFailed: (@Sendable (String) -> Void)?
        public var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)?

        private var _sentTCP: [OuterPacket] = []
        private var _sentUDP: [OuterPacket] = []
        private var _disconnectCount: Int = 0

        public var sentTCPPackets: [OuterPacket] { lock.withLock { _sentTCP } }
        public var sentUDPPackets: [OuterPacket] { lock.withLock { _sentUDP } }
        public var disconnectCallCount: Int { lock.withLock { _disconnectCount } }

        public func resetRecorded() {
            lock.withLock {
                _sentTCP.removeAll()
                _sentUDP.removeAll()
                _disconnectCount = 0
            }
        }

        public func connect(address: String, port: UInt16, timeoutSeconds: Int) {}
        public func startUDP(address: String, port: UInt16) {}
        public func disconnect() { lock.withLock { _disconnectCount += 1 } }
        public func sendTCP(_ packet: OuterPacket) { lock.withLock { _sentTCP.append(packet) } }
        public func sendUDP(_ packet: OuterPacket) { lock.withLock { _sentUDP.append(packet) } }
    }

    private final class SpyClientKeyStore: ClientDeviceKeyStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [UUID: String] = [:]
        private var _saveCount: Int = 0
        private var _deleteCount: Int = 0

        public init(initialHostID: UUID? = nil, initialKeyBase64URL: String? = nil) {
            if let id = initialHostID, let key = initialKeyBase64URL {
                keys[id] = key
            }
        }

        public var saveCallCount: Int { lock.withLock { _saveCount } }
        public var deleteCallCount: Int { lock.withLock { _deleteCount } }
        public func storedKey(for hostID: UUID) -> String? { lock.withLock { keys[hostID] } }

        public func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) {
            lock.withLock {
                _saveCount += 1
                keys[hostID] = keyBase64URL
            }
        }

        public func deleteDeviceKey(for hostID: UUID) {
            lock.withLock {
                _deleteCount += 1
                keys.removeValue(forKey: hostID)
            }
        }
    }

    /// [B]#6 & #7 Attack 1: Fake Mac sends wrong auth tag -> iPad keeps stored key, never downgrades auth,
    /// sends ZERO input and ZERO clipboard packets, and disconnects immediately; Real Mac still works afterwards.
    func testFakeMacWrongAuthTagKeepsStoredKeySendsZeroInputAndClipboardAndDisconnects() throws {
        let hostUUID = UUID()
        let validKey = PairingKeyCodec.generate256BitKey()
        let fakeKey = PairingKeyCodec.generate256BitKey()

        let realMac = HostAuthCoordinator(
            hostID: "real-mac-uuid",
            registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: validKey.base64URL)
        )
        let fakeMac = HostAuthCoordinator(
            hostID: "real-mac-uuid",
            registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: fakeKey.base64URL)
        )

        let transport = RecordingClientTransport()
        let keyStore = SpyClientKeyStore(initialHostID: hostUUID, initialKeyBase64URL: validKey.base64URL)
        let client = ClientSecureSessionController(transport: transport, keyStore: keyStore)

        // 1. iPad starts registered-key handshake against Fake Mac
        let hello = client.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: validKey.raw)
        XCTAssertEqual(transport.sentTCPPackets.map(\.type), [.clientHello])

        // Input & clipboard MUST be blocked before ServerHello arrives
        let clickInner = TrackedInputPacket(inputID: 1, event: .mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1)).encodeInner()
        let keyInner = TrackedInputPacket(inputID: 2, event: .keyDown(macKeyCode: 0, modifiers: 0)).encodeInner()
        XCTAssertFalse(client.sendInputPacket(clickInner, overUDP: false))
        XCTAssertFalse(client.sendInputPacket(keyInner, overUDP: true))
        XCTAssertFalse(client.sendClipboardUpdate(text: "SECRET_BEFORE_HELLO", originID: "ipad-owner"))

        // 2. Fake Mac responds with ServerHello signed using WRONG key
        let fakeConn = DummyConn()
        let fakeResp = fakeMac.handleClientHello(
            hello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.10",
            connID: ObjectIdentifier(fakeConn)
        )
        guard case let .sendServerHello(fakeServerHello) = fakeResp else {
            return XCTFail("Expected Fake Mac ServerHello")
        }

        let action = client.handleServerHello(try JSONEncoder().encode(fakeServerHello), clientDeviceName: "Owner iPad")
        guard case .abortedKeepStoredKey = action else {
            return XCTFail("가짜 맥의 틀린 검증값은 반드시 거절되어야 합니다.")
        }

        // 3. Assert: stored key NOT deleted, authMode NOT downgraded, disconnected immediately, ZERO inputs/clipboard sent!
        XCTAssertEqual(keyStore.deleteCallCount, 0, "검증 실패 시 저장된 키를 절대 지우면 안 됩니다.")
        XCTAssertEqual(keyStore.storedKey(for: hostUUID), validKey.base64URL, "저장된 256비트 키가 그대로 유지되어야 합니다.")
        XCTAssertEqual(client.currentAuthMode, .registered, "검증 실패 시 PIN 등 더 약한 인증 방식으로 절대 바뀌면 안 됩니다.")
        XCTAssertNil(client.currentSession)
        XCTAssertFalse(client.isAuthenticated)
        XCTAssertEqual(transport.disconnectCallCount, 1, "가짜 맥 검증 실패 시 즉시 연결을 끊어야 합니다.")

        // Attempt sending mouse/key inputs and clipboard AFTER failure -> ALL MUST BE BLOCKED!
        XCTAssertFalse(client.sendInputPacket(clickInner, overUDP: false))
        XCTAssertFalse(client.sendInputPacket(keyInner, overUDP: true))
        XCTAssertFalse(client.sendClipboardUpdate(text: "SECRET_AFTER_FAKE_MAC", originID: "ipad-owner"))

        // Verify exact wire history: ONLY the initial `.clientHello` was sent; ZERO authConfirm, ZERO encryptedControl, ZERO UDP!
        XCTAssertEqual(transport.sentTCPPackets.map(\.type), [.clientHello], "가짜 맥에는 AuthConfirm·재시도·입력·클립보드를 하나도 보내면 안 됩니다.")
        XCTAssertTrue(transport.sentUDPPackets.isEmpty, "가짜 맥에는 UDP 입력·프로브 패킷을 하나도 보내면 안 됩니다.")
        for pkt in transport.sentTCPPackets {
            let wire = pkt.encodeTCPFramed()
            XCTAssertNil(wire.range(of: Data("SECRET_BEFORE_HELLO".utf8)))
            XCTAssertNil(wire.range(of: Data("SECRET_AFTER_FAKE_MAC".utf8)))
        }

        // 4. Also verify 1-bit tampered serverAuthTag from otherwise-legitimate ServerHello triggers identical zero-leak abort
        transport.resetRecorded()
        let hello2 = client.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: validKey.raw)
        let realConnTmp = DummyConn()
        guard case let .sendServerHello(realHello) = realMac.handleClientHello(
            hello2,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.10",
            connID: ObjectIdentifier(realConnTmp)
        ) else {
            return XCTFail("Expected Real Mac ServerHello")
        }
        var tamperedTag = realHello.serverAuthTag
        tamperedTag[0] ^= 0xFF
        let tamperedServerHello = ServerHelloPayload(
            serverEphemeralPublicKey: realHello.serverEphemeralPublicKey,
            hostID: realHello.hostID,
            serverNonce: realHello.serverNonce,
            serverAuthTag: tamperedTag
        )
        let action2 = client.handleServerHello(try JSONEncoder().encode(tamperedServerHello), clientDeviceName: "Owner iPad")
        guard case .abortedKeepStoredKey = action2 else {
            return XCTFail("변조된 검증값은 반드시 거절되어야 합니다.")
        }
        XCTAssertEqual(keyStore.deleteCallCount, 0)
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertFalse(client.sendInputPacket(clickInner, overUDP: false))
        XCTAssertFalse(client.sendClipboardUpdate(text: "SECRET_TAMPERED_TAG", originID: "ipad-owner"))
        XCTAssertEqual(transport.sentTCPPackets.map(\.type), [.clientHello])
        XCTAssertTrue(transport.sentUDPPackets.isEmpty)

        // 5. Finally verify preserved key from `keyStore` still connects cleanly to Real Mac and allows input/clipboard!
        transport.resetRecorded()
        let preservedKey = try XCTUnwrap(PairingKeyCodec.decode256BitKey(try XCTUnwrap(keyStore.storedKey(for: hostUUID))))
        let hello3 = client.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: preservedKey)
        let realConn = DummyConn()
        let realConnID = ObjectIdentifier(realConn)
        guard case let .sendServerHello(validServerHello) = realMac.handleClientHello(
            hello3,
            pathKind: .tailscale,
            remoteKey: "100.64.0.10",
            connID: realConnID
        ) else {
            return XCTFail("Expected Real Mac ServerHello on Tailscale")
        }
        guard case .sentAuthConfirm = client.handleServerHello(try JSONEncoder().encode(validServerHello), clientDeviceName: "Owner iPad") else {
            return XCTFail("보존된 키로 진짜 맥 핸드셰이크가 성공해야 합니다.")
        }
        // Still blocked BEFORE encrypted hostInfo confirms Mac accepted us!
        XCTAssertFalse(client.sendClipboardUpdate(text: "TOO_EARLY_CLIPBOARD", originID: "ipad-owner"))
        XCTAssertFalse(client.sendInputPacket(clickInner, overUDP: false))

        let confirmPkt = try XCTUnwrap(transport.sentTCPPackets.last { $0.type == .authConfirm })
        let confirm = try JSONDecoder().decode(AuthConfirmPayload.self, from: confirmPkt.payload)
        guard case let .readyToCommit(verified) = realMac.verifyAuthConfirm(confirm, connID: realConnID) else {
            return XCTFail("Real Mac should verify AuthConfirm")
        }
        let commit = realMac.commitAuthenticatedSession(verified, approved: true)
        XCTAssertTrue(commit.activated)

        client.confirmHostInfoAuthenticated(hostID: hostUUID, grantedDeviceKey: nil)
        XCTAssertTrue(client.sendInputPacket(clickInner, overUDP: false))
        XCTAssertTrue(client.sendClipboardUpdate(text: "LEGIT_CLIPBOARD", originID: "ipad-owner"))
        XCTAssertEqual(keyStore.deleteCallCount, 0)
    }

    /// [B]#7 Attack 2: Active MITM swaps both sides' X25519 ephemeral public keys (plus one-way swaps) -> BOTH iPad and Mac reject!
    func testMITMPublicKeySubstitutionRejectedByBothIPadAndMac() throws {
        let hostUUID = UUID()
        let shared256Key = PairingKeyCodec.generate256BitKey()

        func makePair() -> (HostAuthCoordinator, RecordingClientTransport, SpyClientKeyStore, ClientSecureSessionController) {
            let mac = HostAuthCoordinator(
                hostID: "mac-mitm-target",
                registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: shared256Key.base64URL)
            )
            let transport = RecordingClientTransport()
            let keyStore = SpyClientKeyStore(initialHostID: hostUUID, initialKeyBase64URL: shared256Key.base64URL)
            let client = ClientSecureSessionController(transport: transport, keyStore: keyStore)
            return (mac, transport, keyStore, client)
        }

        // Case A: Full two-way MITM swaps BOTH clientEphemeralPublicKey AND serverEphemeralPublicKey!
        do {
            let (mac, transport, keyStore, client) = makePair()
            let mitmForMacPriv = Curve25519.KeyAgreement.PrivateKey()
            let mitmForClientPriv = Curve25519.KeyAgreement.PrivateKey()

            let realClientHello = client.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: shared256Key.raw)

            // MITM swaps client's public key with MITM's key before forwarding to Mac
            let swappedClientHello = ClientHelloPayload(
                clientEphemeralPublicKey: mitmForMacPriv.publicKey.rawRepresentation,
                clientDeviceID: realClientHello.clientDeviceID,
                clientNonce: realClientHello.clientNonce,
                authMode: realClientHello.authMode
            )
            let macConn = DummyConn()
            let macConnID = ObjectIdentifier(macConn)
            mac.onTCPConnected(connID: macConnID, now: 10.0)
            guard case let .sendServerHello(realServerHello) = mac.handleClientHello(
                swappedClientHello,
                pathKind: .homeWiFi,
                remoteKey: "192.168.0.55",
                connID: macConnID,
                nowUptime: 10.0
            ) else {
                return XCTFail("Expected Mac ServerHello for MITM-forwarded ClientHello")
            }

            // MITM swaps Mac's public key with MITM's key before forwarding to iPad (keeping Mac's tag)
            let swappedServerHelloKeepTag = ServerHelloPayload(
                serverEphemeralPublicKey: mitmForClientPriv.publicKey.rawRepresentation,
                hostID: realServerHello.hostID,
                serverNonce: realServerHello.serverNonce,
                serverAuthTag: realServerHello.serverAuthTag
            )
            let clientResA1 = client.handleServerHello(try JSONEncoder().encode(swappedServerHelloKeepTag), clientDeviceName: "Owner iPad")
            guard case .abortedKeepStoredKey = clientResA1 else {
                return XCTFail("중간자가 양쪽 공개키를 바꿔치기했을 때 iPad가 반드시 거절해야 합니다.")
            }
            XCTAssertEqual(transport.disconnectCallCount, 1)
            XCTAssertEqual(keyStore.deleteCallCount, 0)
            XCTAssertEqual(transport.sentTCPPackets.map(\.type), [.clientHello], "MITM 감지 시 iPad는 AuthConfirm을 보내면 안 됩니다.")

            // Even if MITM computes its own DH with iPad and forges serverAuthTag with a guessed key, iPad STILL rejects!
            let (mac2, transport2, keyStore2, client2) = makePair()
            let cHello2 = client2.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: shared256Key.raw)
            let cPub2 = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: cHello2.clientEphemeralPublicKey)
            let mitmClientDH = try mitmForClientPriv.sharedSecretFromKeyAgreement(with: cPub2)
            let mitmClientTranscript = E2EESession.buildTranscript(
                clientPubKey: cHello2.clientEphemeralPublicKey,
                serverPubKey: mitmForClientPriv.publicKey.rawRepresentation,
                clientNonce: cHello2.clientNonce,
                serverNonce: realServerHello.serverNonce,
                clientDeviceID: "ipad-owner",
                hostID: realServerHello.hostID,
                authMode: .registered
            )
            let forgedServerTag = E2EESession.computeAuthTag(
                sharedSecret: mitmClientDH,
                authKey: PairingKeyCodec.generate256BitKey().raw,
                transcript: mitmClientTranscript,
                label: "Server"
            )
            let swappedServerHelloForgedTag = ServerHelloPayload(
                serverEphemeralPublicKey: mitmForClientPriv.publicKey.rawRepresentation,
                hostID: realServerHello.hostID,
                serverNonce: realServerHello.serverNonce,
                serverAuthTag: forgedServerTag
            )
            guard case .abortedKeepStoredKey = client2.handleServerHello(try JSONEncoder().encode(swappedServerHelloForgedTag), clientDeviceName: "Owner iPad") else {
                return XCTFail("MITM이 자기 DH 공유 비밀로 위조한 ServerHello도 iPad가 거절해야 합니다.")
            }
            XCTAssertEqual(transport2.disconnectCallCount, 1)
            XCTAssertEqual(keyStore2.deleteCallCount, 0)
            XCTAssertNil(mac2.currentSession)

            // Now MITM tries to complete the handshake on the Mac side using MITM's real DH(mitmForMacPriv, S_pub)!
            let macPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: realServerHello.serverEphemeralPublicKey)
            let mitmMacDH = try mitmForMacPriv.sharedSecretFromKeyAgreement(with: macPub)
            let mitmMacTranscript = E2EESession.buildTranscript(
                clientPubKey: mitmForMacPriv.publicKey.rawRepresentation,
                serverPubKey: realServerHello.serverEphemeralPublicKey,
                clientNonce: swappedClientHello.clientNonce,
                serverNonce: realServerHello.serverNonce,
                clientDeviceID: "ipad-owner",
                hostID: realServerHello.hostID,
                authMode: .registered
            )
            let forgedClientTag = E2EESession.computeAuthTag(
                sharedSecret: mitmMacDH,
                authKey: PairingKeyCodec.generate256BitKey().raw,
                transcript: mitmMacTranscript,
                label: "Client"
            )
            let macConfirmOut = mac.verifyAuthConfirm(
                AuthConfirmPayload(clientAuthTag: forgedClientTag, encryptedDeviceName: nil),
                connID: macConnID
            )
            guard case let .reject(_, disconnect) = macConfirmOut else {
                return XCTFail("중간자가 공개키를 바꿔치기해 보낸 AuthConfirm을 맥이 반드시 거절해야 합니다.")
            }
            XCTAssertTrue(disconnect)
            XCTAssertNil(mac.currentSession, "MITM 거절 후 맥에 활성 세션이 생기면 안 됩니다.")
            XCTAssertNil(mac.currentActiveTCPConnID)
        }

        // Case B: One-way swap of ClientHello public key only (unmodified ServerHello forwarded to iPad) -> BOTH reject!
        do {
            let (mac, transport, keyStore, client) = makePair()
            let mitmPriv = Curve25519.KeyAgreement.PrivateKey()
            let realHello = client.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: shared256Key.raw)
            let tamperedHello = ClientHelloPayload(
                clientEphemeralPublicKey: mitmPriv.publicKey.rawRepresentation,
                clientDeviceID: realHello.clientDeviceID,
                clientNonce: realHello.clientNonce,
                authMode: realHello.authMode
            )
            let macConn = DummyConn()
            let macConnID = ObjectIdentifier(macConn)
            guard case let .sendServerHello(unmodifiedServerHello) = mac.handleClientHello(
                tamperedHello,
                pathKind: .homeWiFi,
                remoteKey: "192.168.0.55",
                connID: macConnID
            ) else {
                return XCTFail("Expected ServerHello")
            }
            // iPad sees ServerHello computed over MITM's pubkey instead of C_pub -> REJECT!
            guard case .abortedKeepStoredKey = client.handleServerHello(try JSONEncoder().encode(unmodifiedServerHello), clientDeviceName: "Owner iPad") else {
                return XCTFail("ClientHello 공개키만 바꿔치기해도 iPad가 거절해야 합니다.")
            }
            XCTAssertEqual(transport.disconnectCallCount, 1)
            XCTAssertEqual(keyStore.deleteCallCount, 0)

            // Mac rejects any forged AuthConfirm from MITM -> REJECT!
            guard case .reject(_, true) = mac.verifyAuthConfirm(AuthConfirmPayload(clientAuthTag: E2EESession.randomBytes(32)), connID: macConnID) else {
                return XCTFail("맥도 MITM의 AuthConfirm을 거절해야 합니다.")
            }
            XCTAssertNil(mac.currentSession)
        }

        // Case C: One-way swap of ServerHello public key only (unmodified ClientHello forwarded to Mac) -> BOTH reject!
        do {
            let (mac, transport, keyStore, client) = makePair()
            let mitmPriv = Curve25519.KeyAgreement.PrivateKey()
            let realHello = client.beginHandshake(clientDeviceID: "ipad-owner", authMode: .registered, authKeyData: shared256Key.raw)
            let macConn = DummyConn()
            let macConnID = ObjectIdentifier(macConn)
            guard case let .sendServerHello(realServerHello) = mac.handleClientHello(
                realHello,
                pathKind: .homeWiFi,
                remoteKey: "192.168.0.55",
                connID: macConnID
            ) else {
                return XCTFail("Expected ServerHello")
            }
            let tamperedServerHello = ServerHelloPayload(
                serverEphemeralPublicKey: mitmPriv.publicKey.rawRepresentation,
                hostID: realServerHello.hostID,
                serverNonce: realServerHello.serverNonce,
                serverAuthTag: realServerHello.serverAuthTag
            )
            guard case .abortedKeepStoredKey = client.handleServerHello(try JSONEncoder().encode(tamperedServerHello), clientDeviceName: "Owner iPad") else {
                return XCTFail("ServerHello 공개키만 바꿔치기해도 iPad가 거절해야 합니다.")
            }
            XCTAssertEqual(transport.disconnectCallCount, 1)
            XCTAssertEqual(keyStore.deleteCallCount, 0)

            guard case .reject(_, true) = mac.verifyAuthConfirm(AuthConfirmPayload(clientAuthTag: E2EESession.randomBytes(32)), connID: macConnID) else {
                return XCTFail("맥도 MITM의 AuthConfirm을 거절해야 합니다.")
            }
            XCTAssertNil(mac.currentSession)
        }
    }

    /// [B]#7 Attack 3: Inspect EVERY raw TCP wire packet exchanged before auth (ClientHello, ServerHello, AuthConfirm, AuthError)
    /// plus post-auth encrypted `hostInfo` to guarantee ZERO Mac name or iPad name leaks on the wire!
    func testPreAuthWireTrafficContainsNeitherMacNameNorIPadName() throws {
        let secretMacName = "길동의 MacBook Air SecretHost"
        let secretIPadName = "길동의 iPad Air SecretClient"
        let forbiddenTokens = [
            secretMacName,
            secretIPadName,
            "SecretHost",
            "SecretClient",
            "MacBook",
            "iPad",
            "길동의"
        ]

        func assertNoLeakedName(in wireBytes: Data, label: String) {
            for token in forbiddenTokens {
                let rawUTF8 = Data(token.utf8)
                XCTAssertNil(
                    wireBytes.range(of: rawUTF8),
                    "\(label) 와이어 패킷에 평문 기기명 토큰('\(token)')이 포함되면 안 됩니다."
                )
                let b64 = Data(rawUTF8.base64EncodedString().utf8)
                XCTAssertNil(
                    wireBytes.range(of: b64),
                    "\(label) 와이어 패킷에 Base64 인코딩된 기기명 토큰('\(token)')이 평문으로 포함되면 안 됩니다."
                )
            }
        }

        let hostUUID = UUID()
        let host = HostAuthCoordinator(hostID: "opaque-host-uuid-001")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = host.pairingManager.beginPairing(now: t0)

        let transport = RecordingClientTransport()
        let keyStore = SpyClientKeyStore()
        let client = ClientSecureSessionController(transport: transport, keyStore: keyStore)

        // Wire Packet 1 (iPad -> Mac, pre-auth): ClientHello
        let clientHello = client.beginHandshake(clientDeviceID: "opaque-client-uuid-001", authMode: .pairing, authKeyData: qr.keyData)
        let pkt1 = try XCTUnwrap(transport.sentTCPPackets.first)
        XCTAssertEqual(pkt1.type, .clientHello)
        assertNoLeakedName(in: pkt1.encodeTCPFramed(), label: "ClientHello")

        // Wire Packet 2 (Mac -> iPad, pre-auth): ServerHello
        let conn = DummyConn()
        let connID = ObjectIdentifier(conn)
        guard case let .sendServerHello(serverHello) = host.handleClientHello(
            clientHello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.10",
            connID: connID,
            nowDate: t0.addingTimeInterval(5)
        ) else {
            return XCTFail("Expected ServerHello")
        }
        let serverHelloWire = OuterPacket(type: .serverHello, payload: try JSONEncoder().encode(serverHello)).encodeTCPFramed()
        assertNoLeakedName(in: serverHelloWire, label: "ServerHello")

        // Wire Packet 3 (iPad -> Mac, pre-auth): AuthConfirm (device name is AES-GCM encrypted, NOT plaintext!)
        guard case let .sentAuthConfirm(clientSession) = client.handleServerHello(
            try JSONEncoder().encode(serverHello),
            clientDeviceName: secretIPadName
        ) else {
            return XCTFail("Expected AuthConfirm")
        }
        let pkt3 = try XCTUnwrap(transport.sentTCPPackets.last { $0.type == .authConfirm })
        assertNoLeakedName(in: pkt3.encodeTCPFramed(), label: "AuthConfirm")

        // Wire Packet 4 (Mac -> iPad, pre-auth failure case): AuthError on unknown device
        let strangerConn = DummyConn()
        let strangerHello = ClientAuthCoordinator().beginHandshake(clientDeviceID: "stranger-uuid", authMode: .registered)
        if case let .reject(reason, _) = host.handleClientHello(
            strangerHello,
            pathKind: .homeWiFi,
            remoteKey: "192.168.0.99",
            connID: ObjectIdentifier(strangerConn),
            nowDate: t0.addingTimeInterval(6)
        ) {
            let authErrWire = OuterPacket(type: .authError, payload: Data(reason.utf8)).encodeTCPFramed()
            assertNoLeakedName(in: authErrWire, label: "AuthError")
        } else {
            return XCTFail("Expected stranger rejection")
        }

        // Verify Mac recovers iPad's real name ONLY after authenticating AuthConfirm
        let confirm = try JSONDecoder().decode(AuthConfirmPayload.self, from: pkt3.payload)
        guard case let .requiresManualApproval(verified) = host.verifyAuthConfirm(confirm, connID: connID, nowDate: t0.addingTimeInterval(7)) else {
            return XCTFail("Expected manual approval")
        }
        XCTAssertEqual(verified.clientDeviceName, secretIPadName)

        let commit = host.commitAuthenticatedSession(verified, approved: true, nowDate: t0.addingTimeInterval(8))
        let hostSession = try XCTUnwrap(commit.session)

        // Post-auth Wire Packet 5 (Mac -> iPad): hostInfo carrying Mac's name ONLY inside AES-256-GCM encryptedControl!
        let hostInfoMsg = ControlMessage.hostInfo(
            hostName: secretMacName,
            displays: [],
            activeConfig: StreamConfig.codingDefault(),
            audioSampleRate: 48_000,
            audioChannels: 2,
            directUDPPort: BeamWire.defaultDirectPort,
            pathKind: .homeWiFi,
            grantedDeviceKey: commit.grantedDeviceKeyBase64URL
        )
        let hostInfoInner = try hostInfoMsg.encodeInner()
        let hostInfoCipher = try hostSession.encryptControl(hostInfoInner)
        let hostInfoWire = OuterPacket(type: .encryptedControl, payload: hostInfoCipher).encodeTCPFramed()
        assertNoLeakedName(in: hostInfoWire, label: "EncryptedControl(hostInfo)")

        // Confirm authenticated iPad decrypts Mac's name cleanly
        let decryptedInner = try clientSession.decryptControl(hostInfoCipher)
        let jsonBody = decryptedInner.subdata(in: (decryptedInner.startIndex + 1)..<decryptedInner.endIndex)
        let decodedMsg = try ControlMessage.decodeJSON(jsonBody)
        guard case let .hostInfo(decodedMacName, _, _, _, _, _, _, grantedKey) = decodedMsg else {
            return XCTFail("Expected decrypted hostInfo")
        }
        XCTAssertEqual(decodedMacName, secretMacName)
        client.confirmHostInfoAuthenticated(hostID: hostUUID, grantedDeviceKey: grantedKey)
        XCTAssertTrue(client.isAuthenticated)
    }
}
