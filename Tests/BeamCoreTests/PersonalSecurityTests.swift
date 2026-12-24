import XCTest
@testable import BeamCore

/// Who gets into the Mac, and what everybody else learns while they try.
final class PersonalSecurityTests: XCTestCase {

    // MARK: - Helpers

    private final class DummyConn: NSObject {}

    private struct Login {
        let connection: DummyConn
        var connID: ObjectIdentifier { ObjectIdentifier(connection) }
        let hello: Data
        var answer: Data?
        var confirm: Data?
        var iPadSession: E2EESession?
        /// `nil` when the Mac or the iPad refused.
        var activated: HostAuthCoordinator.ActivatedSession?
        var refusal: LoginRefusal?
    }

    /// A complete login with `key`. Somebody clicks on [허용] if the Mac asks.
    private func logIn(
        to host: HostAuthCoordinator,
        with key: Data,
        id: String = "ipad-owner",
        name: String = "Owner iPad",
        pathKind: TransportPathKind = .homeWiFi,
        address: String = "192.168.0.50",
        at now: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> Login {
        var iPad = SteppingIPad(key: key, id: id, name: name)
        var login = Login(connection: DummyConn(), hello: try iPad.hello())
        host.onTCPConnected(connID: login.connID, from: address)
        XCTAssertTrue(host.onIncomingTCPBytes(connID: login.connID, byteCount: login.hello.count))
        switch host.handleClientHello(login.hello, pathKind: pathKind, remoteKey: address, connID: login.connID, nowDate: now) {
        case let .reject(refusal):
            login.refusal = refusal
            return login
        case let .sendServerHello(answer):
            login.answer = answer
        }
        let (confirm, session) = try iPad.confirm(try XCTUnwrap(login.answer))
        login.confirm = confirm
        login.iPadSession = session
        let outcome: HostAuthCoordinator.CommitOutcome
        switch host.verifyAuthConfirm(confirm, connID: login.connID, nowDate: now) {
        case let .reject(refusal): outcome = .rejected(refusal)
        case let .requiresManualApproval(verified), let .readyToCommit(verified):
            outcome = host.commitAuthenticatedSession(verified, approved: true, nowDate: now)
        }
        switch outcome {
        case let .activated(activated): login.activated = activated
        case let .rejected(refusal): login.refusal = refusal
        }
        return login
    }

    private func grantedKey(of login: Login) throws -> Data {
        try XCTUnwrap(PairingKeyCodec.decode256BitKey(try XCTUnwrap(login.activated?.grantedDeviceKeyBase64URL)))
    }

    private func registered(_ key: (raw: Data, base64URL: String)) -> HostAuthCoordinator {
        HostAuthCoordinator(registeredDevice: RegisteredDevice(id: "ipad-owner", name: "Owner iPad", authKeyBase64URL: key.base64URL))
    }

    // MARK: - 1. The QR code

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

    // MARK: - 2. Attack #1 : Unknown Device Connecting During Active Session Does Not Disrupt Screen

    func testUnknownDeviceAttemptDuringActiveSessionDoesNotDisruptActiveScreen() throws {
        let host = HostAuthCoordinator()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let qr = host.pairingManager.beginPairing(now: t0)

        // 1. The owner's iPad pairs and streams.
        let owner = try logIn(to: host, with: qr.keyData, at: t0.addingTimeInterval(5))
        let macSession = try XCTUnwrap(owner.activated?.session)
        let iPadSession = try XCTUnwrap(owner.iPadSession)
        let udp = DummyConn(), udpID = ObjectIdentifier(udp)
        XCTAssertTrue(host.bindVerifiedUDP(connectionID: udpID, expectedSession: macSession))

        // 2. Somebody without the key connects, then somebody who has recorded the owner's first message.
        let stranger = try logIn(to: host, with: PairingKeyCodec.generate256BitKey().raw, address: "192.168.0.99", at: t0.addingTimeInterval(10))
        XCTAssertEqual(stranger.refusal, .unknownKey, "모르는 기기의 접속 시도는 거절되어야 합니다.")
        let back = try logIn(to: host, with: try grantedKey(of: owner), at: t0.addingTimeInterval(11))
        XCTAssertTrue(host.bindVerifiedUDP(connectionID: udpID, expectedSession: try XCTUnwrap(back.activated?.session)))
        let copycat = DummyConn(), copycatID = ObjectIdentifier(copycat)
        host.onTCPConnected(connID: copycatID, from: "192.168.0.99")
        guard case .sendServerHello = host.handleClientHello(
            back.hello, pathKind: .homeWiFi, remoteKey: "192.168.0.99", connID: copycatID, nowDate: t0.addingTimeInterval(12)
        ) else {
            return XCTFail("첫 메시지만으로는 재전송인지 알 수 없으므로 맥이 답은 합니다.")
        }

        // 3. Nothing about the owner's session may have changed so far.
        XCTAssertEqual(host.currentActiveTCPConnID, back.connID, "로그인이 끝나지 않은 접속이 활성 TCP 연결을 덮어쓰면 안 됩니다.")
        XCTAssertEqual(host.currentActiveUDPConnID, udpID, "로그인이 끝나지 않은 접속이 영상 주소를 바꾸면 안 됩니다.")
        XCTAssertTrue(host.currentSession === back.activated?.session, "로그인이 끝나지 않은 접속이 세션을 끊으면 안 됩니다.")

        // 4. The copycat cannot go on, and leaving does no harm either.
        guard case .reject(.unknownKey) = host.verifyAuthConfirm(E2EESession.randomBytes(80), connID: copycatID, nowDate: t0.addingTimeInterval(12)) else {
            return XCTFail("위조된 AuthConfirm은 거절되어야 합니다.")
        }
        XCTAssertNil(host.decryptActiveUDP(E2EESession.randomBytes(64), from: "192.168.0.50"), "인증되지 않은 UDP 패킷은 무시되어야 합니다.")
        XCTAssertFalse(host.onTCPDisconnected(connID: copycatID), "비인증 소켓 종료가 활성 세션 종료로 이어지면 안 됩니다.")
        let datagram = try XCTUnwrap(back.iPadSession).encryptMedia(Data([0x36, 1, 2, 3]))
        XCTAssertEqual(host.decryptActiveUDP(datagram, from: "192.168.0.50")?.plaintext, Data([0x36, 1, 2, 3]), "공격 시도 후에도 화면이 끊기지 않아야 합니다.")
        XCTAssertNil(host.decryptActiveUDP(try iPadSession.encryptMedia(Data([0x36])), from: "192.168.0.50"), "지난 세션의 패킷은 받지 않습니다.")
    }

    // MARK: - 3. Attack #2 : Replaying Previous Auth Messages Is Rejected

    func testReplayingPreviousAuthMessagesIsRejected() throws {
        let key = PairingKeyCodec.generate256BitKey()
        let host = registered(key)
        let recorded = try logIn(to: host, with: key.raw)
        let confirm = try XCTUnwrap(recorded.confirm)
        XCTAssertNotNil(recorded.activated)

        guard case .reject = host.verifyAuthConfirm(confirm, connID: recorded.connID) else {
            return XCTFail("동일 연결에서 이전 AuthConfirm을 재전송하면 거절되어야 합니다.")
        }

        // On a new connection the Mac answers with a new key, which the recorded second message does not fit.
        let replay = DummyConn(), replayID = ObjectIdentifier(replay)
        host.onTCPConnected(connID: replayID, from: "192.168.0.77")
        guard case let .sendServerHello(answer) = host.handleClientHello(recorded.hello, pathKind: .homeWiFi, remoteKey: "192.168.0.77", connID: replayID) else {
            return XCTFail("Expected an answer")
        }
        XCTAssertNotEqual(answer, recorded.answer)
        guard case .reject = host.verifyAuthConfirm(confirm, connID: replayID) else {
            return XCTFail("이전 세션의 인증 메시지를 재전송하면 거절되어야 합니다.")
        }
        XCTAssertEqual(host.currentActiveTCPConnID, recorded.connID)
    }

    // MARK: - 4. Attack #3 : Expired (> 2 min) QR and Already-Used (Single-Use) QR Rejected

    func testExpiredOver2MinQRAndAlreadyUsedSingleUseQRAreRejected() throws {
        let host = HostAuthCoordinator()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let expired = host.pairingManager.beginPairing(now: t0)
        XCTAssertEqual(try logIn(to: host, with: expired.keyData, at: t0.addingTimeInterval(121)).refusal, .unknownKey, "2분이 지난 QR 코드는 거절되어야 합니다.")

        let qr = host.pairingManager.beginPairing(now: t0.addingTimeInterval(200))
        XCTAssertNotNil(try logIn(to: host, with: qr.keyData, at: t0.addingTimeInterval(210)).activated, "유효한 1회용 QR의 첫 번째 사용은 성공해야 합니다.")
        let second = try logIn(to: host, with: qr.keyData, id: "ipad-2", at: t0.addingTimeInterval(215))
        XCTAssertEqual(second.refusal, .unknownKey, "이미 한 번 쓴 QR 코드는 2분 이내라도 거절되어야 합니다.")
    }

    /// Two iPads scan the same code at the same time. Whoever finishes first has used it up.
    func testTwoLoginsAtOnceCannotBothUseTheQRCode() throws {
        let host = HostAuthCoordinator()
        let key = host.pairingManager.beginPairing().keyData
        var iPads = [SteppingIPad(key: key), SteppingIPad(key: key)]
        let connections = [DummyConn(), DummyConn()]
        var confirms: [Data] = []
        for (index, connection) in connections.enumerated() {
            host.onTCPConnected(connID: ObjectIdentifier(connection), from: "192.168.0.5\(index)")
            guard case let .sendServerHello(answer) = host.handleClientHello(
                try iPads[index].hello(), pathKind: .homeWiFi, remoteKey: "192.168.0.5\(index)", connID: ObjectIdentifier(connection)
            ) else { return XCTFail("Expected an answer") }
            confirms.append(try iPads[index].confirm(answer).message)
        }
        guard case .requiresManualApproval = host.verifyAuthConfirm(confirms[1], connID: ObjectIdentifier(connections[1])),
              case .reject(.unknownKey) = host.verifyAuthConfirm(confirms[0], connID: ObjectIdentifier(connections[0])) else {
            return XCTFail("QR 코드는 한 번만 쓸 수 있어야 합니다.")
        }
    }

    // MARK: - 5. Attack #4 : Multiple Wrong-Key Attempts & Fake Host Preserve Stored Key

    func testMultipleWrongKeyAttemptsRejectedAndStoredValidKeyRemainsIntact() throws {
        let key = PairingKeyCodec.generate256BitKey()
        let host = registered(key)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for attempt in 1...6 {
            let wrong = try logIn(to: host, with: PairingKeyCodec.generate256BitKey().raw, address: "192.168.0.200", at: t0.addingTimeInterval(Double(attempt)))
            XCTAssertNil(wrong.activated, "틀린 키 시도 #\(attempt)는 반드시 거절되어야 합니다.")
        }
        XCTAssertEqual(host.currentRegisteredDevice?.authKeyBase64URL, key.base64URL, "틀린 키 시도 후에도 맥에 저장된 키가 그대로 유지되어야 합니다.")
        XCTAssertNotNil(try logIn(to: host, with: key.raw, at: t0.addingTimeInterval(30)).activated, "틀린 키 공격 이후에도 정상 iPad는 다시 접속할 수 있어야 합니다.")
    }

    /// In another Wi-Fi something else may have the address of the Mac.
    func testAFakeMacGetsNothingAndTheKeyStillWorksWithTheRealOne() throws {
        let key = PairingKeyCodec.generate256BitKey()
        let fakeKey = PairingKeyCodec.generate256BitKey().raw
        var iPad = SteppingIPad(key: key.raw)
        let hello = try iPad.hello()

        var fake = NoiseHandshake(presharedKey: fakeKey)
        XCTAssertThrowsError(try fake.answer(hello), "키가 없으면 iPad의 첫 메시지를 확인할 수도 없어야 합니다.")
        // It answers all the same, as if it had understood.
        var other = SteppingIPad(key: fakeKey), answering = NoiseHandshake(presharedKey: fakeKey)
        let answer = try answering.answer(other.hello()).message
        XCTAssertThrowsError(try iPad.confirm(answer), "틀린 키로 답하는 가짜 맥은 거절되어야 합니다.")

        XCTAssertNotNil(try logIn(to: registered(key), with: key.raw, pathKind: .tailscale).activated, "가짜 맥 뒤에도 같은 키로 진짜 맥에 접속되어야 합니다.")
    }

    // MARK: - 6. Attack #5 : Pre-Auth > 4KB Data or > 5s Idle Is Disconnected

    func testPreAuthExceeding4KBOrIdlingOver5SecondsIsDisconnected() {
        let host = HostAuthCoordinator()

        // Case A: Unauthenticated connection sends > 4 KB (4097 bytes) -> immediately rejected!
        let floodConn = DummyConn()
        let floodID = ObjectIdentifier(floodConn)
        host.onTCPConnected(connID: floodID, from: "192.168.35.40", now: 10.0)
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
        host.onTCPConnected(connID: idleID, from: "192.168.35.40", now: 20.0)
        XCTAssertTrue(host.drainExpiredPreAuthConnections(now: 24.9).isEmpty)
        let expired = host.drainExpiredPreAuthConnections(now: 25.0)
        XCTAssertEqual(expired, [idleID], "인증 전에 5초 넘게 아무것도 보내지 않는 접속은 종료되어야 합니다.")
    }

    // MARK: - 7. Attack #6 : Revoked iPad Rejected & 1-Device Max Replacement

    func testRevokedIPadKeyIsRejectedAndNewRegistrationRevokesOldKey() throws {
        let host = HostAuthCoordinator()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        func pair(_ id: String, at seconds: TimeInterval) throws -> Login {
            let qr = host.pairingManager.beginPairing(now: t0.addingTimeInterval(seconds))
            return try logIn(to: host, with: qr.keyData, id: id, at: t0.addingTimeInterval(seconds + 5))
        }

        let first = try pair("ipad-A", at: 0)
        XCTAssertEqual(host.revokeRegisteredDevice(), first.connID)
        XCTAssertNil(host.currentRegisteredDevice)
        XCTAssertEqual(try logIn(to: host, with: grantedKey(of: first), at: t0.addingTimeInterval(20)).refusal, .unknownKey, "등록 해제한 iPad의 키로는 접속할 수 없어야 합니다.")

        // Pairing another iPad replaces the one before.
        let again = try pair("ipad-A", at: 30), other = try pair("ipad-B", at: 50)
        XCTAssertEqual(host.currentRegisteredDevice?.id, "ipad-B", "등록 기기는 최대 1대이며 새 기기 등록 시 기존 기기를 교체해야 합니다.")
        XCTAssertEqual(other.activated?.previousTCPConnIDToClose, again.connID)
        XCTAssertEqual(try logIn(to: host, with: grantedKey(of: again), at: t0.addingTimeInterval(70)).refusal, .unknownKey, "새 기기를 등록하면 기존 기기의 키는 즉시 폐기되어야 합니다.")
    }

    /// The Mac's owner clicks on [등록 해제] in the middle of a login.
    func testARevokedKeyDoesNotFinishALoginThatHadBegun() throws {
        let key = PairingKeyCodec.generate256BitKey()
        for revokedAfterConfirm in [false, true] {
            let host = registered(key)
            var iPad = SteppingIPad(key: key.raw)
            let connection = DummyConn(), connID = ObjectIdentifier(connection)
            host.onTCPConnected(connID: connID, from: "192.168.0.50")
            guard case let .sendServerHello(answer) = host.handleClientHello(try iPad.hello(), pathKind: .homeWiFi, remoteKey: "192.168.0.50", connID: connID) else {
                return XCTFail("Expected an answer")
            }
            let confirm = try iPad.confirm(answer).message
            if !revokedAfterConfirm { host.revokeRegisteredDevice() }
            guard case let .readyToCommit(verified) = host.verifyAuthConfirm(confirm, connID: connID) else {
                XCTAssertFalse(revokedAfterConfirm)
                continue
            }
            host.revokeRegisteredDevice()
            guard case .rejected(.unknownKey) = host.commitAuthenticatedSession(verified, approved: true) else { return XCTFail("해제된 키로 로그인이 끝나면 안 됩니다.") }
            XCTAssertNil(host.currentSession)
        }
    }

    // MARK: - 8. CSPRNG, Legacy Cleanup, Clipboard Filter, Touch ID Policy, Idle Disconnect

    func testRandomBytesAreNeverTheSame() {
        let some = (0..<50).map { _ in E2EESession.randomBytes(32) }
        XCTAssertEqual(Set(some).count, 50)
        XCTAssertTrue(some.allSatisfy { $0.count == 32 && $0 != Data(count: 32) })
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

    // MARK: - 9. A Fake Mac, Swapped Keys, and What Can Be Seen on the Way

    private final class SpyClientKeyStore: ClientDeviceKeyStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [UUID: String]

        init(initialHostID: UUID, initialKeyBase64URL: String) {
            keys = [initialHostID: initialKeyBase64URL]
        }

        func storedKey(for hostID: UUID) -> String? { lock.withLock { keys[hostID] } }

        func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
            lock.withLock { keys[hostID] = keyBase64URL }
            return .updated
        }
    }

    /// Whoever answers without the key gets no introduction, no input and no clipboard. The stored key stays, and works with
    /// the real Mac afterwards.
    func testNothingIsSentToAFakeMacAndTheRealOneStillWorks() throws {
        let hostUUID = UUID()
        let key = PairingKeyCodec.generate256BitKey()
        let realMac = registered(key)
        let transport = RecordingClientTransport()
        let keyStore = SpyClientKeyStore(initialHostID: hostUUID, initialKeyBase64URL: key.base64URL)
        let client = ClientSecureSessionController(transport: transport, keyStore: keyStore)
        client.configureCredentials(authKeyData: key.raw)
        let owner = DeviceIntroduction(id: "ipad-owner", name: "Owner iPad")
        let click = TrackedInputPacket(inputID: 1, event: .mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1)).encodeInner()
        let secret = try ControlMessage.clipboardUpdate(text: "SECRET", originID: "ipad-owner").encodeInner()

        func assertNothingCanBeSent(line: UInt = #line) {
            XCTAssertFalse(client.sendControl(click), line: line)
            XCTAssertFalse(client.sendControl(secret), line: line)
            XCTAssertFalse(client.sendDatagram(click), line: line)
            XCTAssertFalse(client.isAuthenticated, line: line)
        }

        // An answer made with another key, one with a single changed bit, and one that is no answer at all.
        var stranger = SteppingIPad(key: Data(repeating: 1, count: 32)), withAnotherKey = NoiseHandshake(presharedKey: Data(repeating: 1, count: 32))
        let foreign = try withAnotherKey.answer(stranger.hello()).message
        let answers: [(Data) throws -> Data] = [
            { _ in foreign },
            { hello in
                var mac = NoiseHandshake(presharedKey: key.raw)
                var answer = try mac.answer(hello).message
                answer[answer.count - 1] ^= 1
                return answer
            },
            { _ in Data("{}".utf8) }
        ]
        for makeAnswer in answers {
            transport.resetRecorded()
            let hello = try XCTUnwrap(client.beginHandshake(introducing: owner))
            assertNothingCanBeSent()
            XCTAssertFalse(client.handleServerHello(try makeAnswer(hello)), "키를 모르는 상대의 답은 거절되어야 합니다.")
            assertNothingCanBeSent()
            XCTAssertNil(client.currentSession)
            XCTAssertEqual(transport.disconnectCallCount, 1, "가짜 맥이면 즉시 연결을 끊어야 합니다.")
            XCTAssertEqual(transport.sentTCPPackets.map(\.type), [.clientHello], "가짜 맥에는 소개·입력·클립보드를 하나도 보내면 안 됩니다.")
            XCTAssertTrue(transport.sentUDPPackets.isEmpty)
            XCTAssertEqual(keyStore.storedKey(for: hostUUID), key.base64URL, "검증 실패 시 저장된 키를 절대 지우거나 바꾸면 안 됩니다.")
        }

        // The real Mac
        transport.resetRecorded()
        let connection = DummyConn(), connID = ObjectIdentifier(connection)
        guard case let .sendServerHello(answer) = realMac.handleClientHello(
            try XCTUnwrap(client.beginHandshake(introducing: owner)), pathKind: .tailscale, remoteKey: "100.64.0.10", connID: connID
        ) else { return XCTFail("Expected an answer") }
        XCTAssertTrue(client.handleServerHello(answer), "보존된 키로 진짜 맥에 로그인할 수 있어야 합니다.")
        assertNothingCanBeSent()
        XCTAssertFalse(client.handleServerHello(answer), "두 번째 답은 받지 않습니다.")
    }

    func testInputGoesOutOnceTheMacHasAccepted() throws {
        let key = PairingKeyCodec.generate256BitKey()
        let transport = RecordingClientTransport()
        let client = ClientSecureSessionController(transport: transport, keyStore: MemoryKeyStore())
        client.configureCredentials(authKeyData: key.raw)
        var mac = NoiseHandshake(presharedKey: key.raw)
        let hello = try XCTUnwrap(client.beginHandshake(introducing: DeviceIntroduction(id: "ipad-owner", name: "Owner iPad")))
        let (answer, macSession, _) = try mac.answer(hello)
        XCTAssertTrue(client.handleServerHello(answer))
        client.confirmHostInfoAuthenticated(hostID: UUID(), grantedDeviceKey: nil)
        XCTAssertTrue(client.sendControl(Data("하나".utf8)))
        XCTAssertTrue(client.sendControl(Data("둘".utf8)))
        XCTAssertTrue(client.sendDatagram(Data("셋".utf8)))

        let received = try transport.sentTCPPackets.dropFirst().map { try macSession.decryptControl($0.payload) }
        XCTAssertEqual(try JSONDecoder().decode(DeviceIntroduction.self, from: received[0]).name, "Owner iPad")
        XCTAssertEqual(received.dropFirst().map { String(decoding: $0, as: UTF8.self) }, ["하나", "둘"])
        XCTAssertEqual(try macSession.decryptMedia(transport.sentUDPPackets[0].payload), Data("셋".utf8))
    }

    /// Somebody in the middle replaces the new keys (`e`) that both sides send each other with his own.
    func testSwappedKeysAreNoticedByBothSides() throws {
        let key = PairingKeyCodec.generate256BitKey()
        // Taken from messages that he made himself, so they are valid public keys.
        var middle = SteppingIPad(key: Data(repeating: 9, count: 32))
        let hisKey = try middle.hello().prefix(32)

        for (swapsHello, swapsAnswer) in [(true, true), (true, false), (false, true)] {
            let mac = registered(key)
            var iPad = SteppingIPad(key: key.raw)
            let connection = DummyConn(), connID = ObjectIdentifier(connection)
            mac.onTCPConnected(connID: connID, from: "192.168.0.55")
            let hello = try iPad.hello()
            let outcome = mac.handleClientHello(swapsHello ? hisKey + hello.dropFirst(32) : hello, pathKind: .homeWiFi, remoteKey: "192.168.0.55", connID: connID)
            if swapsHello {
                guard case .reject(.unknownKey) = outcome else { return XCTFail("맥은 바꿔치기한 공개키를 알아채야 합니다.") }
                var genuine = NoiseHandshake(presharedKey: key.raw)
                let answer = try genuine.answer(hello).message
                XCTAssertThrowsError(try iPad.confirm(swapsAnswer ? hisKey + answer.dropFirst(32) : E2EESession.randomBytes(48)))
            } else {
                guard case let .sendServerHello(answer) = outcome else { return XCTFail("Expected an answer") }
                XCTAssertThrowsError(try iPad.confirm(hisKey + answer.dropFirst(32)), "iPad는 바꿔치기한 공개키를 알아채야 합니다.")
                guard case .reject = mac.verifyAuthConfirm(E2EESession.randomBytes(80), connID: connID) else { return XCTFail("맥도 중간자의 메시지를 거절해야 합니다.") }
            }
            XCTAssertNil(mac.currentSession, "중간자가 있으면 활성 세션이 생기면 안 됩니다.")
        }
    }

    /// Not a single bit of the login may be changed on the way.
    func testEveryBitOfTheLoginCounts() throws {
        let key = PairingKeyCodec.generate256BitKey()
        for index in 0..<80 {
            var iPad = SteppingIPad(key: key.raw), mac = NoiseHandshake(presharedKey: key.raw)
            var hello = try iPad.hello(), answer = try mac.answer(hello).message
            XCTAssertEqual([hello.count, answer.count], [80, 48])
            hello[index] ^= UInt8(1 << (index % 8))
            var again = NoiseHandshake(presharedKey: key.raw)
            XCTAssertThrowsError(try again.answer(hello), "첫 메시지의 바이트 \(index)")
            guard index < answer.count else { continue }
            answer[index] ^= UInt8(1 << (index % 8))
            XCTAssertThrowsError(try iPad.confirm(answer), "답의 바이트 \(index)")
        }
    }

    /// Whoever listens may not even see who is talking to whom.
    func testNothingThatCanBeSeenOnTheWayNamesTheDevices() throws {
        let macName = "길동의 MacBook Air SecretHost", iPadName = "길동의 iPad Air SecretClient", iPadID = UUID().uuidString
        let host = HostAuthCoordinator()
        let login = try logIn(to: host, with: host.pairingManager.beginPairing(now: Date(timeIntervalSince1970: 1_700_000_000)).keyData, id: iPadID, name: iPadName)
        let activated = try XCTUnwrap(login.activated)
        XCTAssertEqual(activated.registeredDevice.name, iPadName, "맥은 로그인이 확인된 뒤에 이름을 알게 됩니다.")
        XCTAssertEqual(activated.registeredDevice.id, iPadID)

        let hostInfo = ControlMessage.hostInfo(
            hostName: macName, displays: [], activeConfig: .codingDefault(), audioSampleRate: 48_000, audioChannels: 2,
            grantedDeviceKey: activated.grantedDeviceKeyBase64URL
        )
        let encryptedInfo = try activated.session.encryptControl(hostInfo.encodeInner())
        let onTheWay = [
            OuterPacket(type: .clientHello, payload: login.hello),
            OuterPacket(type: .serverHello, payload: try XCTUnwrap(login.answer)),
            OuterPacket(type: .authConfirm, payload: try XCTUnwrap(login.confirm)),
            OuterPacket(type: .authError, payload: LoginRefusal.unknownKey.encode()),
            OuterPacket(type: .encryptedControl, payload: encryptedInfo)
        ]
        for packet in onTheWay {
            let bytes = packet.encodeTCPFramed()
            for name in [macName, iPadName, "SecretHost", "SecretClient", "MacBook", "iPad", "길동의", iPadID, try XCTUnwrap(activated.grantedDeviceKeyBase64URL)] {
                XCTAssertNil(bytes.range(of: Data(name.utf8)), "\(packet.type)에 '\(name)'이 보이면 안 됩니다.")
                XCTAssertNil(bytes.range(of: Data(Data(name.utf8).base64EncodedString().utf8)), "\(packet.type)에 '\(name)'이 Base64로 보이면 안 됩니다.")
            }
        }
        XCTAssertEqual(try ControlMessage.decodeJSON(try XCTUnwrap(login.iPadSession).decryptControl(encryptedInfo).dropFirst()), hostInfo)
    }
}
