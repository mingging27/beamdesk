import XCTest
import CryptoKit
@testable import BeamCore
@testable import BeamHostKit

final class BeamCoreTests: XCTestCase {

    // MARK: - Simplification & Protocol Invariants

    func testCodingDefaultConfigMatchesStep1Spec() {
        let cfg = StreamConfig()
        XCTAssertEqual(cfg.fps, 60)
        XCTAssertEqual(cfg.targetBitrateKbps, 12_000)
        XCTAssertFalse(cfg.audioEnabled)
        XCTAssertEqual(cfg.resolutionPreset, .codingFit)

        // Legacy resolution choices remain available in enum, but are not the default
        let allPresets = Set(ResolutionPreset.allCases)
        XCTAssertTrue(allPresets.contains(.native))
        XCTAssertTrue(allPresets.contains(.p1440))
        XCTAssertTrue(allPresets.contains(.p1080))
        XCTAssertTrue(allPresets.contains(.p720))
    }

    func testNoRelayOrHolePunchOuterPacketTypesExist() {
        XCTAssertNil(OuterPacketType(rawValue: 0x20))
        XCTAssertNil(OuterPacketType(rawValue: 0x21))
        XCTAssertNil(OuterPacketType(rawValue: 0x22))
        XCTAssertNil(OuterPacketType(rawValue: 0x23))
        XCTAssertNil(OuterPacketType(rawValue: 0x24))
    }

    func testNoTCPVideoFallbackControlMessageExists() {
        let legacyJSON = Data(#"{"transportSwitch":{"useTCPFallback":true}}"#.utf8)
        XCTAssertThrowsError(try ControlMessage.decodeJSON(legacyJSON))
    }

    func testNoRelayFieldsInPairingPayloadURI() throws {
        let key256 = PairingKeyCodec.generate256BitKey().base64URL
        let payload = PairingPayload(
            hostName: "MacBook Air",
            hostID: "host-1",
            directHost: "192.168.0.10",
            tailscaleHost: "100.88.1.2",
            port: 47920,
            pairingKey: key256,
            expiresAtUnix: 1_800_000_000
        )
        let uri = try XCTUnwrap(payload.toURI())
        let query = uri.components(separatedBy: "&d=").last ?? ""
        var b64 = query.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        let jsonStr = String(data: try XCTUnwrap(Data(base64Encoded: b64)), encoding: .utf8) ?? ""
        XCTAssertFalse(jsonStr.contains("relayHost"))
        XCTAssertFalse(jsonStr.contains("roomCode"))
        XCTAssertFalse(jsonStr.contains("\"pin\""))
        XCTAssertEqual(PairingPayload.fromURI(uri), payload)
    }

    func testProtocolVersionBumpedForStep1WireChanges() {
        XCTAssertGreaterThanOrEqual(BeamWire.protocolVersion, 7, "회신과 제어 메시지에서 필드를 뺐으므로 버전을 7 이상으로 올려야 합니다.")
    }

    func testProtocolVersionMismatchIsReportedOnBothPacketAndTCPDeframerAndBuildInfoIncludesProtocolVersion() {
        let olderPacket = OuterPacket(type: .clientHello, payload: Data("hello".utf8))
        let v4Raw = olderPacket.encode(protocolVersion: 4)
        XCTAssertEqual(
            OuterPacket.decodeDetailed(v4Raw),
            .versionMismatch(received: 4, expected: BeamWire.protocolVersion)
        )
        XCTAssertNil(OuterPacket.decode(v4Raw))

        let deframer = TCPPacketDeframer()
        let res = deframer.appendChecked(olderPacket.encodeTCPFramed(protocolVersion: 4), maxFrameLength: BeamWire.maxPreAuthTCPBytes)
        XCTAssertTrue(res.packets.isEmpty)
        XCTAssertFalse(res.exceededLimit)
        XCTAssertEqual(res.versionMismatch?.received, 4)
        XCTAssertEqual(res.versionMismatch?.expected, BeamWire.protocolVersion)
        XCTAssertEqual(BeamWire.versionMismatchUserMessage, "맥과 iPad 앱 버전이 다릅니다. 둘 다 새로 설치하세요")
        XCTAssertTrue(BeamBuildInfo.displaySummary.contains("proto v\(BeamWire.protocolVersion)"))
    }

    // MARK: - Coding Resolution Calculator (iPad Air 4: 2360x1640)

    func testCodingResolutionFitsIPadAir4PreservingMacAspectWithoutUpscaling() {
        // MacBook Air 13.6" (2560x1664) -> iPad Air 4 (2360x1640)
        let m2Air = CodingResolutionCalculator.compute(macPixelWidth: 2560, macPixelHeight: 1664)
        XCTAssertEqual(m2Air.width, 2360)
        XCTAssertEqual(m2Air.height, 1534)
        XCTAssertEqual(m2Air.width % 2, 0)
        XCTAssertEqual(m2Air.height % 2, 0)

        // MacBook Air M1 (2560x1600) -> iPad Air 4 (2360x1640)
        let m1Air = CodingResolutionCalculator.compute(macPixelWidth: 2560, macPixelHeight: 1600)
        XCTAssertEqual(m1Air.width, 2360)
        XCTAssertEqual(m1Air.height, 1474)

        // Smaller display (1440x900) must NEVER be upscaled
        let small = CodingResolutionCalculator.compute(macPixelWidth: 1440, macPixelHeight: 900)
        XCTAssertEqual(small.width, 1440)
        XCTAssertEqual(small.height, 900)

        // Narrower-than-iPad aspect (4:3 2400x1800) fits height 1640 -> 2186x1640
        let fourThree = CodingResolutionCalculator.compute(macPixelWidth: 2400, macPixelHeight: 1800)
        XCTAssertLessThanOrEqual(fourThree.width, 2360)
        XCTAssertLessThanOrEqual(fourThree.height, 1640)
        XCTAssertEqual(fourThree.height, 1640)
        XCTAssertEqual(fourThree.width, 2186)
    }

    // MARK: - Local Destination Address Policy & Home Wi-Fi Auto-Off Guard

    func testHostBindPolicyChecksMacLocalDestinationAddress() {
        let addresses = [
            NetworkAddressInfo(interfaceName: "utun4", ipAddress: "100.88.12.34", kind: .tailscale),
            NetworkAddressInfo(interfaceName: "en0", ipAddress: "192.168.35.10", kind: .lan),
            NetworkAddressInfo(interfaceName: "bridge0", ipAddress: "10.0.0.1", kind: .usb)
        ]

        // Test the actual production bind list (`HostBindPolicy.allowedBindAddresses`)
        // AND `DirectHostTransport`'s actual local receiving IP allowlist verification!
        let transport = DirectHostTransport()

        // When Home Wi-Fi is OFF: only Tailscale local IP is bound & accepted
        let tsOnly = HostBindPolicy.allowedBindAddresses(from: addresses, allowHomeWiFi: false)
        XCTAssertEqual(tsOnly.map(\.ip), ["100.88.12.34"])
        XCTAssertEqual(tsOnly.map(\.pathKind), [.tailscale])
        transport.applyAllowedBindAddresses(tsOnly)
        XCTAssertEqual(transport.classifyAllowedBoundLocalIP("100.88.12.34"), .tailscale)
        XCTAssertEqual(transport.classifyAllowedBoundLocalIP("100.88.12.34%utun4"), .tailscale)
        XCTAssertNil(transport.classifyAllowedBoundLocalIP("192.168.35.10"))
        XCTAssertNil(transport.classifyAllowedBoundLocalIP("10.0.0.1"))

        // When Home Wi-Fi is ON: Tailscale + Wi-Fi local IP allowed, USB still rejected
        let both = HostBindPolicy.allowedBindAddresses(from: addresses, allowHomeWiFi: true)
        XCTAssertEqual(both.map(\.ip), ["100.88.12.34", "192.168.35.10"])
        XCTAssertEqual(both.map(\.pathKind), [.tailscale, .homeWiFi])
        transport.applyAllowedBindAddresses(both)
        XCTAssertEqual(transport.classifyAllowedBoundLocalIP("100.88.12.34"), .tailscale)
        XCTAssertEqual(transport.classifyAllowedBoundLocalIP("192.168.35.10"), .homeWiFi)
        XCTAssertEqual(transport.classifyAllowedBoundLocalIP("192.168.35.10%en0"), .homeWiFi)
        XCTAssertNil(transport.classifyAllowedBoundLocalIP("10.0.0.1"))

        // After transport.stop, allowed local IP map is cleared
        transport.stop()
        XCTAssertNil(transport.classifyAllowedBoundLocalIP("100.88.12.34"))
        XCTAssertNil(transport.classifyAllowedBoundLocalIP("192.168.35.10"))
    }

    func testHomeWiFiGuardAutoDisablesWhenMovingToDifferentWiFi() {
        let homeRouter = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.35.1", gatewayMAC: "aa:bb:cc:11:22:33")
        let cafeSameSubnetDifferentMAC = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.35.1", gatewayMAC: "ff:ee:dd:44:55:66")

        var guardState = HomeWiFiGuard(allowHomeWiFi: false, homeSignature: nil)
        guardState.setAllowHomeWiFi(true, currentWiFi: homeRouter)
        XCTAssertTrue(guardState.allowHomeWiFi)
        XCTAssertEqual(guardState.homeSignature, homeRouter)

        // Same Wi-Fi -> stays enabled
        XCTAssertFalse(guardState.evaluateNetworkChange(currentWiFi: homeRouter))
        XCTAssertTrue(guardState.allowHomeWiFi)

        // Temporary Wi-Fi disconnect -> does not lose homeSignature
        XCTAssertFalse(guardState.evaluateNetworkChange(currentWiFi: nil))
        XCTAssertTrue(guardState.allowHomeWiFi)

        // Moves to another Wi-Fi (even with same 192.168.35.1 gateway IP, different router MAC!) -> auto-disables!
        XCTAssertTrue(guardState.evaluateNetworkChange(currentWiFi: cafeSameSubnetDifferentMAC))
        XCTAssertFalse(guardState.allowHomeWiFi)
    }

    // MARK: - Following the Mac's own addresses

    func testListenerChangesOnlyTouchAddressesThatDiffer() {
        let wanted = [(ip: "100.90.1.2", pathKind: TransportPathKind.tailscale), (ip: "192.168.35.30", pathKind: .homeWiFi)]
        let changes = HostBindPolicy.listenerChanges(open: ["192.168.35.27", "100.90.1.2"], wanted: wanted)
        XCTAssertEqual(changes.toOpen.map(\.ip), ["192.168.35.30"])
        XCTAssertEqual(changes.toClose, ["192.168.35.27"], "쓰던 Tailscale 수신은 그대로 두어야 합니다.")

        let same = HostBindPolicy.listenerChanges(open: ["192.168.35.30", "100.90.1.2"], wanted: wanted)
        XCTAssertTrue(same.toOpen.isEmpty && same.toClose.isEmpty)
        XCTAssertEqual(HostBindPolicy.listenerChanges(open: [], wanted: wanted).toOpen.count, 2, "스스로 죽은 리스너는 다시 열어야 합니다.")
    }

    func testRetriesAfterAFailureStartAtOnceAndThenSlowDown() {
        var backoff = RetryBackoff()
        XCTAssertEqual((0..<6).map { backoff.nextDelay(at: Double($0)) }, [0, 1, 2, 4, 5, 5])
        XCTAssertEqual(backoff.nextDelay(at: 5 + 31), 0, "한참 잘 돌다가 생긴 실패는 새로 셉니다.")
    }

    // MARK: - UDP-Only Gate (No Video Before UDP Path Verified)

    func testHostStreamGateBlocksVideoUntilUDPVerified() {
        let gate = HostStreamGate()
        XCTAssertFalse(gate.canSendVideoOverUDP)

        gate.markAuthenticatedAwaitingUDP()
        XCTAssertFalse(gate.canSendVideoOverUDP, "UDP 경로 확인 전에는 영상 전송이 차단되어야 합니다.")

        let firstTransition = gate.markUDPVerified()
        XCTAssertTrue(firstTransition)
        XCTAssertTrue(gate.canSendVideoOverUDP)

        // Second probe does not re-trigger start transition
        XCTAssertFalse(gate.markUDPVerified())

        gate.reset()
        XCTAssertFalse(gate.canSendVideoOverUDP)
    }

    // MARK: - Measurement HUD & Mac-side 1.5s No-Change Rule

    func testInputCaptureTrackerUsesOnlyMacCaptureWithin1_5Seconds() {
        let tracker = InputCaptureTracker(noChangeTimeoutSeconds: 1.5)

        // Click #1 gets a Mac frame 20ms later -> captured!
        tracker.recordInjectedInput(inputID: 1, at: 10.0)
        let cap1 = tracker.onFrameCaptured(at: 10.02)
        XCTAssertEqual(cap1.resolution.ackedInputID, 1)
        XCTAssertEqual(cap1.resolution.capturedInputIDs, [1])
        XCTAssertTrue(cap1.expiredNoChangeIDs.isEmpty)

        // Click #2 gets NO Mac frame for 1.51s -> excluded as no-change!
        tracker.recordInjectedInput(inputID: 2, at: 12.0)
        XCTAssertTrue(tracker.collectExpiredNoChange(at: 13.4).isEmpty)
        XCTAssertEqual(tracker.collectExpiredNoChange(at: 13.51), [2])
    }

    func testOnlyAPictureThatIsLateCountsAsAStall() {
        let metrics = LatencyMetricsTracker()
        func present(_ frameID: UInt32, at now: TimeInterval) {
            metrics.onFramePresented(
                frameID: frameID, ackedInputID: 0, encodeMs: 5, reassemblyMs: 1, decodeMs: 5, presentWaitMs: 20,
                hostTimestampUs: 0, frameCompletedAt: now - 0.03, presentedAt: now
            )
        }
        func stalls() -> Int {
            metrics.snapshot(pathKind: .tailscale, inFlightFrames: 0, fps: 0, bitrateMbps: 0, codec: .hevc, width: 0, height: 0).stallCount
        }
        present(1, at: 10)

        // A key after a pause of two seconds, visible after 0.15 s.
        metrics.recordInputSent(inputID: 1, at: 12)
        metrics.onInputCaptureResult(inputID: 1, captured: true, frameID: 2)
        present(2, at: 12.15)
        XCTAssertEqual(stalls(), 0, "화면이 바뀔 일이 없던 시간은 멈춤이 아닙니다.")

        metrics.recordInputSent(inputID: 2, at: 13)
        metrics.onInputCaptureResult(inputID: 2, captured: true, frameID: 3)
        present(3, at: 13.4)
        XCTAssertEqual(stalls(), 1)
    }

    func testLatencyMetricsNeverExcludesSlowIPadDisplayAndTracksPendingWait() {
        let metrics = LatencyMetricsTracker()

        // Clock skew test: Mac clock is 500s ahead of iPad clock; ping-pong locks offset cleanly
        metrics.updatePingPong(rttMs: 20.0, hostTimestampNs: 600_000_000_000, clientReceiveAt: 100.0)

        // Click #1: sent at t=100.0, Mac confirms captured into frame 10 at t=100.02
        metrics.recordInputSent(inputID: 1, at: 100.0)
        metrics.onInputCaptureResult(inputID: 1, captured: true, frameID: 10)

        // Click #2: sent at t=100.5, Mac reports NO capture within 1.5s -> excluded!
        metrics.recordInputSent(inputID: 2, at: 100.5)
        metrics.onInputCaptureResult(inputID: 2, captured: false, frameID: 0)

        // At t=103.5 (3.5 seconds later!), Click #1 has STILL not displayed on iPad -> live pending wait MUST show ~3500ms & stall!
        metrics.checkPendingStall(now: 103.5)
        let waitingSnap = metrics.snapshot(
            now: 103.5,
            pathKind: .homeWiFi,
            inFlightFrames: 12,
            fps: 60,
            bitrateMbps: 8.5,
            codec: .hevc,
            width: 2360,
            height: 1534
        )
        XCTAssertEqual(waitingSnap.noChangeExcludedCount, 1)
        XCTAssertEqual(waitingSnap.pendingCapturedClickCount, 1)
        XCTAssertEqual(waitingSnap.pendingCapturedClickWaitMs, 3500.0, accuracy: 1.0)
        XCTAssertEqual(waitingSnap.stallCount, 1)
        XCTAssertEqual(waitingSnap.inFlightFrames, 12)

        // At t=105.2 (5.2 seconds later — exact RustDesk symptom!), frame 10 finally presents -> MUST be recorded, NEVER excluded!
        metrics.recordBytes(rx: 2 * 1024 * 1024, tx: 1024 * 1024)
        metrics.onFramePresented(
            frameID: 10,
            ackedInputID: 1,
            encodeMs: 4.5,
            reassemblyMs: 3.2,
            decodeMs: 2.8,
            presentWaitMs: 6.1,
            hostTimestampUs: 605_180_000,
            frameCompletedAt: 105.19,
            presentedAt: 105.20
        )

        let finalSnap = metrics.snapshot(
            now: 105.21,
            pathKind: .homeWiFi,
            inFlightFrames: 0,
            fps: 60,
            bitrateMbps: 9.0,
            codec: .hevc,
            width: 2360,
            height: 1534
        )
        XCTAssertEqual(finalSnap.clickSampleCount, 1)
        XCTAssertEqual(finalSnap.clickToDisplayP50Ms ?? 0, 5200.0, accuracy: 1.0)
        XCTAssertEqual(finalSnap.clickToDisplayP95Ms ?? 0, 5200.0, accuracy: 1.0)
        XCTAssertEqual(finalSnap.pendingCapturedClickCount, 0)
        XCTAssertEqual(finalSnap.pendingCapturedClickWaitMs, 0)
        XCTAssertGreaterThanOrEqual(finalSnap.estimatedTransportMs, 0)
        XCTAssertEqual(finalSnap.sessionDataMB, 3.0, accuracy: 0.01)
    }

    func testTrackedInputAndVideoShardMeasurementFieldsRoundtrip() {
        let tracked = TrackedInputPacket(inputID: 42, event: .mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        let encoded = tracked.encodeInner()
        XCTAssertEqual(encoded.first, InnerPayloadType.inputBinary.rawValue)
        let decoded = TrackedInputPacket.decodeBody(encoded.subdata(in: 1..<encoded.count))
        XCTAssertEqual(decoded, tracked)

        let frame = EncodedVideoFrame(
            frameID: 7,
            timestampUs: 987_654,
            codec: .hevc,
            isKeyframe: true,
            width: 2360,
            height: 1534,
            ackedInputID: 42,
            encodeTimeUs: 4_250,
            payload: Data(repeating: 0x5A, count: 2500)
        )
        let shards = FrameChunker.chunk(frame: frame, fecEnabled: true, fecGroupSize: 4)
        let reassembler = FrameReassembler()
        var completed: ReassemblyResult?
        for (idx, shard) in shards.enumerated() {
            let wire = VideoShardPacket.decodeInner(shard.encodeInner())!
            XCTAssertEqual(wire.ackedInputID, 42)
            XCTAssertEqual(wire.encodeTimeUs, 4_250)
            let res = reassembler.ingest(wire, now: 10.0 + Double(idx) * 0.002)
            if res.completedFrame != nil { completed = res }
        }
        XCTAssertEqual(completed?.completedFrame?.ackedInputID, 42)
        XCTAssertEqual(completed?.completedFrame?.encodeTimeUs, 4_250)
        XCTAssertGreaterThan(completed?.completed.first?.reassemblyMs ?? 0, 0)
    }

    func testE2EEAndUDPProbeRoundtrip() throws {
        let cPriv = Curve25519.KeyAgreement.PrivateKey()
        let sPriv = Curve25519.KeyAgreement.PrivateKey()
        let cShared = try cPriv.sharedSecretFromKeyAgreement(with: sPriv.publicKey)
        let sShared = try sPriv.sharedSecretFromKeyAgreement(with: cPriv.publicKey)
        let transcript = E2EESession.buildTranscript(
            clientPubKey: cPriv.publicKey.rawRepresentation,
            serverPubKey: sPriv.publicKey.rawRepresentation,
            clientNonce: E2EESession.randomBytes(16),
            serverNonce: E2EESession.randomBytes(16),
            clientDeviceID: "ipad",
            hostID: "mac"
        )
        let host = E2EESession(role: .host, sharedSecret: sShared, transcriptSalt: transcript)
        let client = E2EESession(role: .client, sharedSecret: cShared, transcriptSalt: transcript)

        let probe = UDPProbeCodec.encodeProbe(nonce: 0x1234_5678_9ABC_DEF0)
        let encProbe = try client.encryptMedia(probe)
        let decProbe = try host.decryptMedia(encProbe)
        XCTAssertEqual(decProbe.first, InnerPayloadType.udpPathProbe.rawValue)
        XCTAssertEqual(UDPProbeCodec.decodeNonce(from: decProbe.subdata(in: 1..<decProbe.count)), 0x1234_5678_9ABC_DEF0)
    }
}
