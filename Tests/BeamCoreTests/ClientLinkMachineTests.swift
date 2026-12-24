import XCTest
@testable import BeamCore

final class ClientLinkMachineTests: XCTestCase {

    private static let home = NetworkSnapshot(localAddresses: ["192.168.35.40"], hasTailscaleAddress: true)
    private static let hotspot = NetworkSnapshot(isMetered: true, localAddresses: ["172.20.10.3"], hasTailscaleAddress: true)
    private static let offline = NetworkSnapshot(isReachable: false, localAddresses: [], hasTailscaleAddress: false)
    private static let target = ConnectTarget(directHost: "192.168.35.27", tailscaleHost: "100.90.1.2", port: 47920)

    /// Drives the machine on a fake clock and keeps every action with the time it was issued.
    private struct Rig {
        var machine = ClientLinkMachine()
        var now: TimeInterval = 1_000
        var lastHeardAt: TimeInterval?
        var log: [(at: TimeInterval, action: ClientLinkMachine.Action)] = []

        @discardableResult
        mutating func send(_ event: ClientLinkMachine.Event) -> [ClientLinkMachine.Action] {
            let actions = machine.handle(event, at: now)
            log.append(contentsOf: actions.map { (now, $0) })
            return actions
        }

        /// Advances in 0.1 s ticks. `hearing` keeps packets arriving from the Mac.
        @discardableResult
        mutating func run(_ seconds: TimeInterval, hearing: Bool = false) -> [ClientLinkMachine.Action] {
            var all: [ClientLinkMachine.Action] = []
            for _ in 0..<Int((seconds / 0.1).rounded()) {
                now += 0.1
                if hearing { lastHeardAt = now }
                all += send(.tick(lastHeardAt: lastHeardAt))
            }
            return all
        }

        var link: ClientLinkID { machine.currentLink }

        var opened: [ConnectRoute] {
            log.compactMap { if case let .open(_, route) = $0.action { return route }; return nil }
        }

        /// Completes login and the UDP check of the current link.
        mutating func finishConnecting() {
            send(.tcpReady(link))
            send(.hostProved(link))
            send(.sessionAccepted(link))
            send(.udpAnswered(link))
            lastHeardAt = now
        }

        mutating func start(on network: NetworkSnapshot, target: ConnectTarget = ClientLinkMachineTests.target) {
            send(.start(target, network))
        }

        mutating func startConnected(on network: NetworkSnapshot) {
            start(on: network)
            finishConnecting()
            log.removeAll()
        }
    }

    private func openedKinds(_ rig: Rig) -> [TransportPathKind] { rig.opened.map(\.pathKind) }

    // MARK: - Choosing a route

    func testHomeAddressThatDoesNotAnswerFallsBackToTailscaleAfterOneLostPacketCouldHaveBeenRepeated() {
        var rig = Rig()
        rig.start(on: Self.home)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi])
        rig.run(1.3)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi], "TCP는 첫 패킷을 잃으면 1초 뒤에 다시 보내므로 그 답까지는 기다려야 합니다.")
        rig.run(0.3)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale])
    }

    func testHotspotTriesTailscaleFirstAndGivesItTimeToWakeUp() {
        var rig = Rig()
        rig.start(on: Self.hotspot)
        rig.run(4.0)
        XCTAssertEqual(openedKinds(rig), [.tailscale], "중계를 거치는 첫 응답은 1.7초까지 걸렸으므로 기다려야 합니다.")
    }

    func testSomeoneElseAtTheHomeAddressMovesOnToTailscaleAtOnce() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.send(.tcpReady(rig.link))
        rig.send(.routeFailed(rig.link, .notOurMac("증명 실패")))
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale])
    }

    func testLoginStepsRunInOrder() throws {
        var rig = Rig()
        rig.start(on: Self.home)
        let route = try XCTUnwrap(rig.opened.first)
        XCTAssertEqual(rig.send(.tcpReady(rig.link)), [.beginHandshake])
        XCTAssertEqual(rig.send(.hostProved(rig.link)), [])
        let started = rig.send(.sessionAccepted(rig.link))
        XCTAssertEqual(started, [.startUDP(route), .sendUDPProbe])
        XCTAssertTrue(rig.run(0.5).contains(.sendUDPProbe), "UDP 확인 패킷은 답이 올 때까지 다시 보내야 합니다.")
        XCTAssertEqual(rig.send(.udpAnswered(rig.link)), [])
        XCTAssertEqual(rig.machine.status, .connected(.homeWiFi))
        XCTAssertFalse(rig.run(0.5, hearing: true).contains(.sendUDPProbe))
    }

    func testBlockedUDPMovesOnToTheNextRoute() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.send(.tcpReady(rig.link))
        rig.send(.hostProved(rig.link))
        rig.send(.sessionAccepted(rig.link))
        rig.run(3.0)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale])
    }

    func testPairingWaitsForTheApprovalClickOnTheMac() {
        var rig = Rig()
        var target = Self.target
        target.isPairing = true
        rig.start(on: Self.home, target: target)
        rig.send(.tcpReady(rig.link))
        rig.send(.hostProved(rig.link))
        XCTAssertEqual(rig.machine.status, .connecting(.homeWiFi, .waitingForApproval))
        rig.run(58)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi], "맥에서 승인을 누르는 60초 동안 기다려야 합니다.")
        rig.send(.sessionAccepted(rig.link))
        XCTAssertEqual(rig.machine.status, .connecting(.homeWiFi, .checkingUDP))
    }

    func testFirstPairingLeavesTimeToAllowLocalNetworkAccess() {
        var rig = Rig()
        var target = Self.target
        target.isPairing = true
        rig.start(on: Self.home, target: target)
        rig.run(7)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi], "iPadOS의 로컬 네트워크 허용 창을 누르는 동안 기다려야 합니다.")
    }

    func testReconnectingAfterPairingNoLongerWaitsForAnApproval() {
        var rig = Rig()
        var target = Self.target
        target.isPairing = true
        rig.start(on: Self.home, target: target)
        rig.finishConnecting()
        rig.run(10, hearing: true)
        rig.send(.routeFailed(rig.link, .unreachable("끊김")))
        rig.log.removeAll()
        rig.run(1.7)
        XCTAssertEqual(openedKinds(rig), [.tailscale], "등록이 끝났으면 평소의 짧은 제한 시간을 써야 합니다.")
    }

    // MARK: - Events of an old connection

    func testLateEventsOfAnOldLinkNeverTouchTheNewOne() {
        var rig = Rig()
        rig.start(on: Self.home)
        let old = rig.link
        rig.run(1.6)
        let new = rig.link
        XCTAssertNotEqual(old, new)
        for event: ClientLinkMachine.Event in [
            .routeFailed(old, .unreachable("늦은 종료")), .tcpReady(old), .hostProved(old), .sessionAccepted(old),
            .udpAnswered(old), .hostEndedSession(old, reason: "늦은 안내")
        ] {
            XCTAssertEqual(rig.send(event), [], "\(event)")
        }
        rig.finishConnecting()
        XCTAssertEqual(rig.machine.status, .connected(.tailscale))
        XCTAssertEqual(rig.send(.routeFailed(old, .unreachable("더 늦은 종료"))), [])
        XCTAssertEqual(rig.machine.status, .connected(.tailscale))
    }

    // MARK: - Silence

    func testSilenceIsNotJudgedDuringTheFirstFiveSeconds() {
        var rig = Rig()
        rig.startConnected(on: Self.hotspot)
        rig.run(4.8)
        XCTAssertEqual(openedKinds(rig), [])
    }

    func testSilenceLimitIsOneAndAHalfSecondsAtHomeAndThreeOnTailscale() {
        for (network, limit, first) in [(Self.home, 1.5, TransportPathKind.homeWiFi), (Self.hotspot, 3.0, .tailscale)] {
            var rig = Rig()
            rig.startConnected(on: network)
            rig.run(10, hearing: true)
            rig.run(limit - 0.2)
            XCTAssertEqual(openedKinds(rig), [], "\(first): \(limit)초 전에는 끊긴 것으로 보면 안 됩니다.")
            rig.run(0.4)
            XCTAssertEqual(openedKinds(rig), [first], "\(first): 무응답이면 곧바로 다시 접속해야 합니다.")
        }
    }

    func testMeasuredHotspotStallsNeverCauseAReconnect() {
        for network in [Self.home, Self.hotspot] {
            var rig = Rig()
            rig.startConnected(on: network)
            rig.run(6, hearing: true)
            for stall in [0.4, 0.8, 1.4, 0.7] {
                rig.run(stall)
                rig.run(0.6, hearing: true)
            }
            rig.run(5, hearing: true)
            XCTAssertEqual(openedKinds(rig), [], "0.4/0.8/1.4/0.7초 멈춤은 끊김이 아닙니다.")
        }
    }

    func testTimeTheAppWasFrozenIsNotCountedAsSilence() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        rig.now += 8 // the main thread was stuck; packets that arrived meanwhile have not been counted yet
        rig.send(.tick(lastHeardAt: rig.lastHeardAt))
        XCTAssertEqual(openedKinds(rig), [])
        rig.run(1.7)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi], "그 뒤에도 조용하면 다시 접속해야 합니다.")
    }

    // MARK: - Network changes

    func testSwitchingFromHomeToHotspotReconnectsAtOnceAndWithinThreeSeconds() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(20, hearing: true)

        let switchedAt = rig.now
        rig.send(.networkChanged(Self.hotspot))
        XCTAssertEqual(openedKinds(rig), [.tailscale], "주소가 바뀌면 무응답을 기다리지 말고 바로 다시 접속해야 합니다.")

        // Tailscale answers through a relay at first: 300 ms per round trip.
        rig.run(0.3); rig.send(.tcpReady(rig.link))
        rig.run(0.3); rig.send(.hostProved(rig.link))
        rig.run(0.3); rig.send(.sessionAccepted(rig.link))
        rig.run(0.3); rig.send(.udpAnswered(rig.link))
        XCTAssertEqual(rig.machine.status, .connected(.tailscale))
        XCTAssertLessThan(rig.now - switchedAt, 3.0)
    }

    func testComingHomeGoesBackToTheDirectRoute() {
        var rig = Rig()
        rig.startConnected(on: Self.hotspot)
        rig.run(20, hearing: true)
        rig.send(.networkChanged(Self.home))
        XCTAssertEqual(openedKinds(rig), [.homeWiFi])
    }

    func testTheSameNetworkReportedAgainChangesNothing() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(6, hearing: true)
        XCTAssertEqual(rig.send(.networkChanged(Self.home)), [])
        // Tailscale going on or off does not move the iPad to another network.
        var withoutTailscale = Self.home
        withoutTailscale.hasTailscaleAddress = false
        XCTAssertEqual(rig.send(.networkChanged(withoutTailscale)), [])
        XCTAssertEqual(rig.machine.status, .connected(.homeWiFi))
    }

    func testAShortWiFiDropThatReturnsToTheSameNetworkKeepsTheConnection() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        rig.send(.networkChanged(Self.offline))
        rig.run(1.0)
        rig.send(.networkChanged(Self.home))
        rig.run(3.0, hearing: true)
        XCTAssertEqual(openedKinds(rig), [])
        XCTAssertEqual(rig.machine.status, .connected(.homeWiFi))
    }

    func testNothingIsTriedWithoutANetworkAndTheReturnStartsAtOnce() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        rig.send(.networkChanged(Self.offline))
        rig.run(30)
        XCTAssertEqual(openedKinds(rig), [], "네트워크가 없을 때 계속 시도하면 배터리만 씁니다.")
        XCTAssertEqual(rig.machine.status, .waitingForNetwork)
        rig.send(.networkChanged(Self.hotspot))
        XCTAssertEqual(openedKinds(rig), [.tailscale])
    }

    func testRepeatedNetworkReportsNeverLeaveTwoAttemptsRunning() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.send(.networkChanged(Self.hotspot))
        rig.send(.networkChanged(Self.hotspot))
        rig.send(.networkChanged(Self.hotspot))
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale])
        rig.finishConnecting()
        XCTAssertEqual(rig.machine.status, .connected(.tailscale))
        rig.run(20, hearing: true)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale])
    }

    // MARK: - Reconnecting

    func testALostConnectionStartsWithTheRouteThatWorked() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.run(1.6) // the direct address does not answer
        rig.finishConnecting()
        rig.log.removeAll()
        rig.run(10, hearing: true)
        rig.send(.routeFailed(rig.link, .unreachable("끊김")))
        XCTAssertEqual(openedKinds(rig), [.tailscale], "같은 네트워크에서는 되던 길부터 시도해야 1초를 버리지 않습니다.")
    }

    func testALostConnectionKeepsRetryingForTwoMinutesWithoutHammering() {
        var rig = Rig()
        rig.startConnected(on: Self.hotspot)
        rig.run(10, hearing: true)
        rig.send(.routeFailed(rig.link, .unreachable("끊김")))
        let lostAt = rig.now
        while rig.now - lostAt < 110 {
            rig.run(0.1)
            rig.send(.routeFailed(rig.link, .unreachable("거절")))
        }
        guard case .reconnecting = rig.machine.status else {
            return XCTFail("2분 동안은 계속 다시 시도해야 합니다: \(rig.machine.status)")
        }
        XCTAssertLessThan(rig.opened.count, 100, "바로 실패하는 주소에 쉬지 않고 붙으면 안 됩니다.")
        while rig.now - lostAt < 130 {
            rig.run(0.1)
            rig.send(.routeFailed(rig.link, .unreachable("거절")))
        }
        guard case .failed = rig.machine.status else {
            return XCTFail("2분이 지나면 멈추고 알려야 합니다: \(rig.machine.status)")
        }
        let count = rig.opened.count
        rig.run(30)
        XCTAssertEqual(rig.opened.count, count)
    }

    func testAFirstConnectionThatNeverWorksFailsQuicklyWithAnExplanation() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.run(15)
        guard case let .failed(text) = rig.machine.status else {
            return XCTFail("처음 접속은 오래 기다리게 하지 말고 이유를 알려야 합니다: \(rig.machine.status)")
        }
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale, .homeWiFi, .tailscale])
        XCTAssertTrue(text.contains("집 Wi-Fi") && text.contains("Tailscale"), text)
    }

    func testTheExplanationPointsOutThatTailscaleIsOff() {
        var rig = Rig()
        rig.start(on: NetworkSnapshot(isMetered: true, localAddresses: ["172.20.10.3"], hasTailscaleAddress: false))
        rig.run(20)
        guard case let .failed(text) = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
        XCTAssertTrue(text.contains("Tailscale 앱"), text)
    }

    func testTheExplanationSaysWhatHeldTheIPadBack() {
        var rig = Rig()
        rig.start(on: Self.home)
        while case .connecting = rig.machine.status {
            if rig.opened.last?.pathKind == .homeWiFi { rig.send(.waiting(rig.link, reason: "로컬 네트워크가 꺼져 있습니다.")) }
            rig.run(0.1)
        }
        guard case let .failed(text) = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
        XCTAssertTrue(text.contains("집 Wi-Fi: 로컬 네트워크가 꺼져 있습니다."), text)
        XCTAssertTrue(text.contains("Tailscale: 응답이 없습니다."), "앞 주소의 이유를 다음 주소에 쓰면 안 됩니다: \(text)")
    }

    func testTheReasonOfAnOldLinkIsNotUsedForTheNewOne() {
        var rig = Rig()
        rig.start(on: Self.home)
        let old = rig.link
        rig.run(1.5)
        XCTAssertNotEqual(rig.link, old)
        rig.send(.waiting(old, reason: "옛 연결의 이유"))
        rig.run(20)
        guard case let .failed(text) = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
        XCTAssertFalse(text.contains("옛 연결의 이유"), text)
    }

    func testAwayFromHomeTheExplanationSaysWhyTheHomeAddressCannotWork() {
        var rig = Rig()
        rig.start(on: Self.hotspot)
        rig.run(20)
        guard case let .failed(text) = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
        XCTAssertTrue(text.contains("집 Wi-Fi: iPad가 지금 다른 네트워크에 있습니다."), text)
        XCTAssertTrue(text.contains("Tailscale: 응답이 없습니다."), text)
        XCTAssertTrue(text.contains("맥에서도 Tailscale이 켜져 있는지"), "밖에서는 양쪽 다 켜져 있어야 합니다: \(text)")
    }

    func testAMacWhoseAppIsOffIsNotBlamedOnTailscale() {
        var rig = Rig()
        rig.start(on: Self.hotspot)
        while case .connecting = rig.machine.status {
            if rig.opened.last?.pathKind == .tailscale { rig.send(.routeFailed(rig.link, .unreachable("맥에서 BeamDesk가 실행 중이 아닙니다."))) }
            rig.run(0.1)
        }
        guard case let .failed(text) = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
        XCTAssertTrue(text.contains("[호스트 시작]"), text)
        XCTAssertFalse(text.contains("맥에서도 Tailscale이 켜져 있는지"), text)
    }

    func testAtHomeSilenceOnBothRoutesPointsToTheMac() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.run(20)
        guard case let .failed(text) = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
        XCTAssertTrue(text.contains("[호스트 시작]"), text)
        XCTAssertFalse(text.contains("맥에서도 Tailscale이 켜져 있는지"), text)
    }

    // MARK: - The Mac says no

    func testTheMacEndingTheSessionStopsEverything() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        XCTAssertEqual(rig.send(.hostEndedSession(rig.link, reason: "맥에서 연결을 끊었습니다")), [.close])
        XCTAssertEqual(rig.machine.status, .failed("맥에서 연결을 끊었습니다"))
        rig.run(60)
        rig.send(.networkChanged(Self.hotspot))
        XCTAssertEqual(openedKinds(rig), [])
    }

    func testARefusalTriesTheOtherRouteOnceThenStopsWithTheReason() {
        var rig = Rig()
        rig.start(on: Self.home)
        rig.send(.tcpReady(rig.link))
        // Anyone could sit at the home address and refuse, so the other route still gets its chance.
        rig.send(.routeFailed(rig.link, .refused("등록되지 않은 기기입니다.")))
        XCTAssertEqual(openedKinds(rig), [.homeWiFi, .tailscale])
        rig.send(.tcpReady(rig.link))
        rig.send(.routeFailed(rig.link, .refused("등록되지 않은 기기입니다.")))
        XCTAssertEqual(rig.machine.status, .failed("등록되지 않은 기기입니다."))
        rig.run(30)
        XCTAssertEqual(rig.opened.count, 2, "맥이 거절했는데 계속 두드리면 안 됩니다.")
    }

    func testAPairingThatTheMacDeclinedStopsWithItsReason() {
        var rig = waitingForApproval()
        rig.send(.routeFailed(rig.link, .refused("맥에서 거절했습니다.")))
        XCTAssertEqual(rig.machine.status, .failed("맥에서 거절했습니다."), "이미 쓴 QR로 다른 경로를 두드리면 진짜 이유가 'QR 만료'로 덮입니다.")
        XCTAssertEqual(openedKinds(rig), [.homeWiFi])
        XCTAssertEqual(rig.run(5), [])
    }

    func testAPairingCutOffDuringTheApprovalAsksForANewCode() {
        var rig = waitingForApproval()
        rig.send(.routeFailed(rig.link, .unreachable("연결이 끊어졌습니다.")))
        XCTAssertEqual(rig.machine.status, .failed("연결이 끊어졌습니다.\n맥에서 QR을 새로 띄워 다시 스캔해 주세요."))
        XCTAssertEqual(openedKinds(rig), [.homeWiFi])
    }

    private func waitingForApproval() -> Rig {
        var rig = Rig()
        var target = Self.target
        target.isPairing = true
        rig.start(on: Self.home, target: target)
        rig.send(.tcpReady(rig.link))
        rig.send(.hostProved(rig.link))
        return rig
    }

    func testARouteThatRefusedIsNotTriedAgainWhileTheOtherOneIsRetried() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        rig.send(.routeFailed(rig.link, .unreachable("끊김")))
        rig.send(.routeFailed(rig.link, .refused("거절")))
        for _ in 0..<200 {
            rig.run(0.1)
            rig.send(.routeFailed(rig.link, .unreachable("응답 없음")))
        }
        XCTAssertEqual(openedKinds(rig).filter { $0 == .homeWiFi }.count, 1, "계속 두드리면 맥이 이 iPad를 1분 동안 막습니다.")
        XCTAssertGreaterThan(openedKinds(rig).filter { $0 == .tailscale }.count, 5)
    }

    func testDifferentAppVersionsStopWithTheVersionMessage() {
        var rig = Rig()
        rig.start(on: Self.hotspot, target: ConnectTarget(directHost: "", tailscaleHost: "100.90.1.2", port: 47920))
        rig.send(.routeFailed(rig.link, .versionMismatch))
        XCTAssertEqual(rig.machine.status, .failed(BeamWire.versionMismatchUserMessage))
    }

    // MARK: - Leaving the app and coming back

    func testLeavingPausesTheStreamAndAQuickReturnKeepsTheSameConnection() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        XCTAssertEqual(rig.send(.enteredBackground), [.pauseStream])
        XCTAssertEqual(rig.machine.status, .paused)
        rig.now += 45
        XCTAssertEqual(rig.send(.returnedToForeground), [.resumeStream])
        rig.run(0.2)
        rig.run(1.0, hearing: true)
        XCTAssertEqual(rig.machine.status, .connected(.homeWiFi))
        XCTAssertEqual(openedKinds(rig), [])
    }

    func testReturningToADeadConnectionReconnectsWithinTwoSeconds() {
        for network in [Self.home, Self.hotspot] {
            var rig = Rig()
            rig.startConnected(on: network)
            rig.run(10, hearing: true)
            rig.send(.enteredBackground)
            rig.now += 200
            let returnedAt = rig.now
            rig.send(.returnedToForeground)
            while rig.opened.isEmpty, rig.now - returnedAt < 3 { rig.run(0.1) }
            for step: (ClientLinkID) -> ClientLinkMachine.Event in [{ .tcpReady($0) }, { .hostProved($0) }, { .sessionAccepted($0) }, { .udpAnswered($0) }] {
                rig.run(0.1) // one round trip each
                rig.send(step(rig.link))
            }
            guard case .connected = rig.machine.status else { return XCTFail("\(rig.machine.status)") }
            XCTAssertLessThanOrEqual(rig.now - returnedAt, 1.7, "화면이 다시 나오는 시간까지 2초 안이어야 합니다.")
        }
    }

    func testAConnectionTheSystemClosedWhileAwayReopensImmediatelyOnReturn() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        rig.send(.enteredBackground)
        rig.send(.routeFailed(rig.link, .unreachable("소켓 회수")))
        XCTAssertEqual(openedKinds(rig), [], "화면에 없을 때 다시 접속하면 안 됩니다.")
        rig.now += 60
        rig.send(.returnedToForeground)
        XCTAssertEqual(openedKinds(rig), [.homeWiFi])
    }

    func testReturningOnAnotherNetworkDoesNotWaitForTheOldConnection() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        rig.run(10, hearing: true)
        rig.send(.enteredBackground)
        rig.send(.networkChanged(Self.hotspot))
        XCTAssertEqual(openedKinds(rig), [])
        rig.now += 300
        rig.send(.returnedToForeground)
        XCTAssertEqual(openedKinds(rig), [.tailscale])
    }

    func testLeavingWhileConnectingStopsTheAttemptAndResumesItOnReturn() {
        var rig = Rig()
        rig.start(on: Self.home)
        XCTAssertEqual(rig.send(.enteredBackground), [.close])
        rig.run(20)
        XCTAssertEqual(rig.opened.count, 1)
        rig.send(.returnedToForeground)
        XCTAssertEqual(rig.opened.count, 2)
    }

    func testTheUserStoppingEndsEverything() {
        var rig = Rig()
        rig.startConnected(on: Self.home)
        XCTAssertEqual(rig.send(.stop), [.close])
        XCTAssertEqual(rig.machine.status, .idle)
        rig.run(20)
        rig.send(.networkChanged(Self.hotspot))
        rig.send(.enteredBackground)
        rig.send(.returnedToForeground)
        XCTAssertEqual(openedKinds(rig), [])
    }

    func testStartingAgainReplacesTheRunningAttempt() {
        var rig = Rig()
        rig.start(on: Self.home)
        let first = rig.link
        let actions = rig.send(.start(Self.target, Self.home))
        XCTAssertEqual(actions.first, .close)
        XCTAssertNotEqual(rig.link, first)
        XCTAssertEqual(rig.send(.routeFailed(first, .unreachable("늦은 종료"))), [])
    }

    // MARK: - Any order of events

    func testNoOrderOfEventsLeavesTwoLinksOpenOrReusesALinkNumber() {
        var rng = SeededGenerator(seed: 20_261_224)
        for _ in 0..<400 {
            var rig = Rig()
            var openLink: ClientLinkID?
            var seen: Set<ClientLinkID> = []
            rig.start(on: Self.home)
            var checked = 0
            func check(_ rig: Rig) {
                for entry in rig.log[checked...] {
                    switch entry.action {
                    case let .open(link, _):
                        XCTAssertNil(openLink, "앞 연결을 닫지 않고 새 연결을 열었습니다.")
                        XCTAssertTrue(seen.insert(link).inserted, "연결 번호를 다시 썼습니다.")
                        openLink = link
                    case .close:
                        openLink = nil
                    default:
                        XCTAssertNotNil(openLink, "열린 연결이 없는데 \(entry.action)을 요청했습니다.")
                    }
                }
                checked = rig.log.count
            }
            check(rig)
            for _ in 0..<60 {
                let link = Bool.random(using: &rng) ? rig.link : ClientLinkID.random(in: 1...6, using: &rng)
                switch Int.random(in: 0...13, using: &rng) {
                case 0: rig.send(.tcpReady(link))
                case 1: rig.send(.hostProved(link))
                case 2: rig.send(.sessionAccepted(link))
                case 3: rig.send(.udpAnswered(link))
                case 4: rig.send(.routeFailed(link, .unreachable("x")))
                case 5: rig.send(.networkChanged(Self.hotspot))
                case 6: rig.send(.networkChanged(Self.home))
                case 7: rig.send(.networkChanged(Self.offline))
                case 8: rig.send(.enteredBackground)
                case 9: rig.send(.returnedToForeground)
                case 10: rig.send(.routeFailed(link, .refused("x")))
                case 11 where Int.random(in: 0...9, using: &rng) == 0: rig.send(.start(Self.target, Self.home))
                default: rig.run(Double.random(in: 0.1...2.5, using: &rng), hearing: Bool.random(using: &rng))
                }
                check(rig)
            }
        }
    }
}

/// Small deterministic generator so a failing order of events can be replayed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
