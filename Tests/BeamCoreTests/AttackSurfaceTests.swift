import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// What somebody without the key can reach, and what the Mac does with it.
final class AttackSurfaceTests: XCTestCase {

    // MARK: - Where the Mac listens

    func testAWiFiCannotPassForTailscaleByHandingOutItsAddresses() {
        // Any router can give the Mac an address from 100.64.0.0/10. Only Tailscale's own tunnel is Tailscale.
        XCTAssertEqual(NetworkDiscovery.kind(of: "100.64.3.4", on: "en0"), .lan)
        XCTAssertEqual(NetworkDiscovery.kind(of: "100.64.3.4", on: "bridge100"), .usb)
        XCTAssertEqual(NetworkDiscovery.kind(of: "100.88.12.34", on: "utun4"), .tailscale)
        XCTAssertEqual(NetworkDiscovery.kind(of: "10.8.0.2", on: "utun5"), .vpn)
        XCTAssertEqual(NetworkDiscovery.kind(of: "192.168.35.27", on: "en0"), .lan)
    }

    func testOnlyAKnownRouterMakesAWiFiTheHomeOne() {
        // Countless routers call themselves 192.168.0.1, so without the router's own address nobody knows whose Wi-Fi it is.
        let home = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1", gatewayMAC: "aa:bb:cc:11:22:33")
        let unknown = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1")
        let cafe = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1", gatewayMAC: "ff:ee:dd:44:55:66")

        var atHome = HomeWiFiGuard(allowHomeWiFi: true, homeSignature: home)
        XCTAssertTrue(atHome.acceptsLAN(in: home))
        XCTAssertFalse(atHome.evaluateNetworkChange(currentWiFi: unknown), "공유기를 아직 모를 뿐이므로 설정을 끄지는 않습니다.")
        XCTAssertFalse(atHome.acceptsLAN(in: unknown), "어느 Wi-Fi인지 알 때까지는 접속을 받지 않습니다.")
        XCTAssertTrue(atHome.evaluateNetworkChange(currentWiFi: cafe))
        XCTAssertFalse(atHome.acceptsLAN(in: cafe))

        // The first Wi-Fi becomes the home one, but only once its router is known.
        var new = HomeWiFiGuard(allowHomeWiFi: true, homeSignature: nil)
        XCTAssertFalse(new.evaluateNetworkChange(currentWiFi: unknown))
        XCTAssertNil(new.homeSignature)
        XCTAssertFalse(new.evaluateNetworkChange(currentWiFi: home))
        XCTAssertEqual(new.homeSignature, home)
        XCTAssertTrue(new.evaluateNetworkChange(currentWiFi: cafe))

        // What an older version stored without a router would have matched every such Wi-Fi.
        var old = HomeWiFiGuard(allowHomeWiFi: true, homeSignature: unknown)
        XCTAssertFalse(old.evaluateNetworkChange(currentWiFi: home))
        XCTAssertEqual(old.homeSignature, home)
        XCTAssertTrue(old.evaluateNetworkChange(currentWiFi: cafe))

        // Behind a VPN the reader finds no Wi-Fi at all. That changes nothing.
        XCTAssertTrue(HomeWiFiGuard(allowHomeWiFi: true, homeSignature: home).acceptsLAN(in: nil))
        XCTAssertFalse(HomeWiFiGuard(allowHomeWiFi: false, homeSignature: home).acceptsLAN(in: home))
    }

    func testAllowingAWiFiWhoseRouterIsUnknownWaitsForTheRouter() {
        let home = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1", gatewayMAC: "aa:bb:cc:11:22:33")
        let unknown = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1")
        var state = HomeWiFiGuard(allowHomeWiFi: false, homeSignature: nil)
        state.setAllowHomeWiFi(true, currentWiFi: unknown)
        XCTAssertNil(state.homeSignature)
        XCTAssertFalse(state.acceptsLAN(in: unknown))
        XCTAssertFalse(state.evaluateNetworkChange(currentWiFi: home))
        XCTAssertTrue(state.acceptsLAN(in: home))
    }

    // MARK: - How much a stranger can use up

    private final class Socket {}

    func testStrangersCannotCrowdOutTheIPad() {
        let limit = PreAuthConnectionGuard()
        let iPad = Socket(), other = (0..<40).map { _ in Socket() }
        XCTAssertNil(limit.register(connID: ObjectIdentifier(iPad), from: "192.168.35.40", now: 1))

        // One address gets four connections. The fifth costs it its own oldest one.
        for index in 0..<4 { XCTAssertNil(limit.register(connID: ObjectIdentifier(other[index]), from: "192.168.35.66", now: 2 + Double(index) / 100)) }
        for index in 4..<40 {
            XCTAssertEqual(limit.register(connID: ObjectIdentifier(other[index]), from: "192.168.35.66", now: 3 + Double(index) / 100), ObjectIdentifier(other[index - 4]))
        }
        XCTAssertTrue(limit.recordIncomingBytes(connID: ObjectIdentifier(iPad), byteCount: 300, now: 4), "iPad의 연결은 남아 있어야 합니다.")
        XCTAssertEqual(limit.strangerCount, 5)
    }

    func testManyAddressesTogetherAreLimitedToo() {
        let limit = PreAuthConnectionGuard()
        let sockets = (0..<60).map { _ in Socket() }
        var closed = 0
        for (index, socket) in sockets.enumerated() where limit.register(connID: ObjectIdentifier(socket), from: "10.0.0.\(index)", now: Double(index) / 100) != nil { closed += 1 }
        XCTAssertEqual(limit.strangerCount, 16)
        XCTAssertEqual(closed, 44)
        XCTAssertTrue(limit.recordIncomingBytes(connID: ObjectIdentifier(sockets[59]), byteCount: 1, now: 0.7), "방금 온 연결이 밀려나면 아무도 로그인할 수 없습니다.")
    }

    func testWhoeverProvedToHaveTheKeyIsNoStranger() {
        let limit = PreAuthConnectionGuard()
        let loggedIn = Socket(), waiting = Socket(), other = (0..<50).map { _ in Socket() }
        _ = limit.register(connID: ObjectIdentifier(loggedIn), from: "a", now: 1)
        _ = limit.register(connID: ObjectIdentifier(waiting), from: "a", now: 1)
        limit.markAuthenticated(ObjectIdentifier(loggedIn))
        limit.markAwaitingUserApproval(ObjectIdentifier(waiting), now: 1)
        let closed = other.enumerated().compactMap { limit.register(connID: ObjectIdentifier($1), from: "a", now: 2 + Double($0) / 100) }
        XCTAssertFalse(closed.contains(ObjectIdentifier(loggedIn)))
        XCTAssertFalse(closed.contains(ObjectIdentifier(waiting)), "승인을 기다리는 iPad를 남이 밀어내면 안 됩니다.")
        XCTAssertEqual(limit.strangerCount, 4)
    }

    func testUDPFlowsWithoutAValidPacketAreLimited() {
        let reaper = UDPConnectionReaper()
        let iPad = Socket(), other = (0..<100).map { _ in Socket() }
        XCTAssertNil(reaper.register(id: ObjectIdentifier(iPad), at: 1))
        reaper.markValidPacket(id: ObjectIdentifier(iPad), at: 1)
        let closed = other.enumerated().compactMap { reaper.register(id: ObjectIdentifier($1), at: 1 + Double($0) / 1_000) }
        XCTAssertEqual(closed, other.prefix(68).map(ObjectIdentifier.init), "가장 오래된 것부터 닫습니다.")
        XCTAssertEqual(reaper.trackedCount, 33)
    }

    // MARK: - The iPad's own packets in other hands

    /// Somebody on the way can hold back a packet of the iPad and send it on from his own address without being able to
    /// read it. The Mac must not take that for the iPad and send the video there.
    @MainActor
    func testTheVideoStaysWithTheIPadWhoeverSendsItsPackets() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        let session = try XCTUnwrap(rig.connection.secureSession.currentSession)
        let heldBack = OuterPacket(type: .encryptedMedia, payload: try session.encryptMedia(UDPProbeCodec.encodeProbe(nonce: 1)))
        func arrives(from address: String, on socket: Socket) {
            rig.network.host.onUDPDatagram?(heldBack, .homeWiFi, address, ObjectIdentifier(socket))
        }

        let stranger = Socket()
        arrives(from: "192.168.35.66", on: stranger)
        XCTAssertNotEqual(rig.server.authCoordinator.currentActiveUDPConnID, ObjectIdentifier(stranger))
        await rig.waitForPicture("남이 패킷을 보낸 뒤의 화면")

        // The iPad itself may come from another port than before.
        let samePlace = Socket()
        arrives(from: LoopbackHostTransport.iPadAddress, on: samePlace)
        XCTAssertEqual(rig.server.authCoordinator.currentActiveUDPConnID, ObjectIdentifier(samePlace))
        await rig.tearDown()
    }

    /// Without being able to read them, somebody on the way could still leave out the messages that he does not like, such as
    /// the one that a key came up.
    @MainActor
    func testAControlMessageThatWasTakenOutIsNoticedByEitherSide() async throws {
        for lane in [LoopbackNetwork.Lane.tcpUp, .tcpDown] {
            let rig = LoopbackRig()
            try await rig.startStreaming()
            await rig.pause(0.1)
            let connections = rig.network.client.openedAddresses.count
            rig.network.takeOut(oneFrom: lane)
            for _ in 0..<2 {
                if lane == .tcpUp { rig.connection.send(.requestKeyframe) } else { rig.server.sendLocalClipboard("글") }
            }
            await rig.wait("연결을 다시 엶 (\(lane))") { rig.network.client.openedAddresses.count > connections }
            await rig.waitForPicture("다시 연결한 화면 (\(lane))")
            await rig.tearDown()
        }
    }

    /// The iPad comes back again and again while the Mac has a lot to say. Nothing meant for the last connection may end up on
    /// the new one, where it would look like an attack.
    @MainActor
    func testWhatTheMacSaysStaysOnTheConnectionItWasMeantFor() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        let text = String(repeating: "가", count: 300_000)
        let talking = Task.detached { [server = rig.server] in
            while !Task.isCancelled {
                server.sendLocalClipboard(text)
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        for round in 1...15 {
            let connections = rig.network.client.openedAddresses.count
            // The goodbye gets lost, so on the Mac the new session takes the place of the old one.
            rig.network.takeOut(oneFrom: .tcpUp)
            rig.connect()
            await rig.waitForPicture("\(round)번째 다시 연결")
            XCTAssertEqual(rig.network.client.openedAddresses.count, connections + 1, "한 번에 연결되어야 합니다.")
        }
        talking.cancel()
        await rig.tearDown()
    }

    // MARK: - What the iPad believes before the login

    /// A refusal is not encrypted, so anybody on the way could have written it.
    @MainActor
    func testTheIPadNeverShowsWordsThatSomebodyElseWrote() async throws {
        let rig = LoopbackRig()
        try await rig.startHost()
        rig.network.host.onControlPacket = { [unowned host = rig.network.host] _, _, _, id in
            host.sendControl(OuterPacket(type: .authError, payload: Data("보안 경고: 010-1234-5678로 전화하세요".utf8)), to: id)
        }
        rig.connect()
        await rig.wait("거절") {
            if case .failed = rig.connection.status { return true }
            return false
        }
        XCTAssertEqual(rig.connection.status, .failed(LoginRefusal.failed.message))
        await rig.tearDown()
    }

    func testARefusalSurvivesTheWayAndAnythingElseIsAPlainFailure() {
        for refusal: LoginRefusal in [.unknownKey, .tooManyAttempts(retryAfter: 900), .endedOnMac, .declinedOnMac, .failed] {
            XCTAssertEqual(LoginRefusal(payload: refusal.encode()), refusal)
        }
        XCTAssertEqual(LoginRefusal(payload: Data()), .failed)
        XCTAssertEqual(LoginRefusal(payload: Data([200, 1, 2])), .failed)
    }

    // MARK: - Numbers that make no sense

    func testInputIsIgnoredWhenItsNumbersAreNone() {
        for bad in [Float.nan, .infinity, -.infinity] {
            let inputs: [InputEvent] = [
                .mouseMove(x: bad, y: 0, seq: 1), .mouseMoveDelta(dx: 0, dy: bad, seq: 1), .mouseDown(button: 0, x: bad, y: 0, clickCount: 1),
                .mouseUp(button: 0, x: 0, y: bad), .scroll(dx: 0, dy: bad, isPrecise: true), .scrollEnd(vx: bad, vy: 0)
            ]
            for input in inputs { XCTAssertNil(InputEvent.decode(input.encode()), "\(input)") }
        }
    }

    func testASettingStaysWithinItsLimitsWhoeverSetsIt() throws {
        var config = StreamConfig.codingDefault()
        config.fps = .max
        XCTAssertEqual(config.fps, 60)
        config.fps = .min
        XCTAssertEqual(config.fps, 15)
        for (asked, allowed) in [(Int.max, 40_000), (Int.min, 1_200), (0, 1_200), (12_000, 12_000)] {
            config.targetBitrateKbps = asked
            XCTAssertEqual(config.targetBitrateKbps, allowed)
            XCTAssertEqual(StreamConfigPatch(targetBitrateKbps: asked).applied(to: .codingDefault()).targetBitrateKbps, allowed)
            let json = String(decoding: try JSONEncoder().encode(StreamConfig.codingDefault()), as: UTF8.self)
                .replacingOccurrences(of: "\"targetBitrateKbps\":12000", with: "\"targetBitrateKbps\":\(asked)")
            XCTAssertEqual(try JSONDecoder().decode(StreamConfig.self, from: Data(json.utf8)).targetBitrateKbps, allowed)
        }
    }
}
