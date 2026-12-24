import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// The real iPad connection code against the real Mac server, over an in-memory network.
@MainActor
final class ReconnectTests: XCTestCase {

    func testConnectingAtHomeShowsThePictureOverTheDirectRoute() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        XCTAssertEqual(rig.connection.status, .connected(.homeWiFi))
        XCTAssertEqual(rig.network.client.openedAddresses, [LoopbackRig.homeAddress])
        await rig.tearDown()
    }

    func testMovingFromHomeToAHotspotShowsAFreshPictureWithinThreeSeconds() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()

        // The Mac stays at home; the iPad now reaches it through a Tailscale relay with 300 ms per round trip.
        rig.network.setCut(true)
        rig.network.setReachable([LoopbackRig.tailscaleAddress: .tailscale])
        rig.network.setDelay(0.15)
        rig.network.setCut(false)
        rig.connection.networkChanged(LoopbackRig.hotspot)

        await rig.waitForPicture("전환 뒤 화면", atMost: 3)
        XCTAssertEqual(rig.connection.status, .connected(.tailscale))
        await rig.tearDown()
    }

    func testReconnectingAgainAndAgainAlwaysEndsWithALivePicture() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        for round in 1...6 {
            rig.connection.networkChanged(round.isMultiple(of: 2) ? LoopbackRig.home : LoopbackRig.hotspot)
            await rig.waitForPicture("\(round)번째 재연결", atMost: 3)
            if round.isMultiple(of: 3) {
                await rig.pause(0.3)
                await rig.waitForPicture("\(round)번째 재연결 뒤에도 계속 나오는 화면", atMost: 1)
            } // otherwise reconnect again while the Mac is still stopping the last stream
        }
        XCTAssertEqual(rig.screen.overlappingOperations, 0, "화면 캡처의 시작과 중지가 겹치면 옛 중지가 새 화면을 꺼 버립니다.")
        XCTAssertEqual(rig.network.host.openConnections, 1)
        await rig.tearDown()
        XCTAssertFalse(rig.screen.isRunning)
    }

    func testTheMacNoticesNothingLeftOverWhenTheOldConnectionClosesLate() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        // The old connection's goodbye is lost, so the Mac learns about the new login first.
        rig.network.setCut(true)
        rig.connection.networkChanged(LoopbackRig.hotspot)
        rig.network.setCut(false)
        await rig.waitForPicture("옛 연결이 남은 채 재연결", atMost: 8)
        await rig.pause(0.3)
        XCTAssertEqual(rig.network.host.openConnections, 1, "새 로그인이 확인되면 옛 연결은 닫혀야 합니다.")
        await rig.waitForPicture("계속 나오는 화면", atMost: 1)
        await rig.tearDown()
    }

    func testStallsMeasuredOnTheHotspotNeverReconnect() async throws {
        let rig = LoopbackRig()
        rig.network.setDelay(0.03)
        try await rig.startStreaming(on: LoopbackRig.hotspot)
        await rig.pause(5) // silence is only judged after the first five seconds
        for stall in [0.4, 0.8, 1.4, 0.7] {
            rig.network.stall(for: stall)
            await rig.pause(stall)
            await rig.waitForPicture("\(stall)초 멈춤 뒤 화면", atMost: 0.35)
            await rig.pause(0.4)
        }
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1, "잠깐 멈춘 것은 끊긴 것이 아닙니다.")
        await rig.tearDown()
    }

    func testPongsArriveTenTimesASecondEvenOnAStillScreen() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.screen.setStill(true)
        await rig.pause(0.2)
        let before = rig.viewer.pongs
        await rig.pause(1)
        XCTAssertGreaterThanOrEqual(rig.viewer.pongs - before, 8, "무선이 잠들지 않게 하고, 끊기면 바로 알 수 있어야 합니다.")
        await rig.tearDown()
    }

    func testTheMacLetsGoOfTheMouseWhenTheIPadDisappearsMidDrag() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        let press = TrackedInputPacket(event: .mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        XCTAssertTrue(rig.connection.secureSession.sendInputPacket(press.encodeInner(), overUDP: false))
        await rig.wait("드래그 시작") { rig.input.isMouseDown }

        rig.network.setUplinkCut(true)
        await rig.pause(2)
        XCTAssertTrue(rig.input.isMouseDown, "잠깐 멈춘 동안에는 드래그가 끊기면 안 됩니다.")
        await rig.wait("버튼 놓기와 캡처 중지", atMost: 2) { !rig.input.isMouseDown && !rig.screen.isRunning }
        await rig.tearDown()
    }

    func testAnUplinkGapOnTheSameConnectionEndsWithAFreshPicture() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming(on: LoopbackRig.hotspot)
        await rig.pause(5)
        // The Mac hears nothing and holds the stream, but the iPad has not given up yet.
        rig.network.setUplinkCut(true)
        await rig.wait("스트림 멈춤", atMost: 4) { !rig.screen.isRunning }
        await rig.pause(0.3)
        rig.network.setUplinkCut(false)
        await rig.waitForPicture("같은 연결에서 돌아온 화면", atMost: 1.5)
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1)
        await rig.tearDown()
    }

    func testLeavingTheAppStopsTheStreamAndComingBackShowsAPictureWithoutANewLogin() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.connection.enteredBackground()
        await rig.wait("화면 캡처 중지", atMost: 0.5) { !rig.screen.isRunning }
        await rig.pause(1)
        let shown = rig.viewer.framesShown
        await rig.pause(0.3)
        XCTAssertEqual(rig.viewer.framesShown, shown, "아무도 안 보는 동안 데이터를 쓰면 안 됩니다.")

        XCTAssertFalse(rig.connection.returnedToForeground())
        await rig.waitForPicture("돌아온 뒤 화면", atMost: 1)
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1)
        await rig.tearDown()
    }

    func testComingBackToAConnectionThatDiedMeanwhileShowsAPictureWithinTwoSeconds() async throws {
        for network in [LoopbackRig.home, LoopbackRig.hotspot] {
            let rig = LoopbackRig()
            rig.network.setDelay(0.03)
            try await rig.startStreaming(on: network)
            rig.connection.enteredBackground()
            await rig.pause(0.3)
            // iPadOS takes the sockets back without telling the Mac.
            rig.network.setCut(true)
            await rig.pause(0.3)
            rig.network.dropConnections()
            rig.network.setCut(false)
            XCTAssertFalse(rig.connection.returnedToForeground())
            await rig.waitForPicture("돌아온 뒤 화면", atMost: 2)
            XCTAssertEqual(rig.network.client.openedAddresses.count, 2)
            await rig.tearDown()
        }
    }

    func testTheIPadStopsTryingAfterTheMacSaysGoodbye() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.server.disconnectActiveClient()
        await rig.wait("맥의 종료 안내") { rig.connection.status == .failed("맥에서 연결을 끊었습니다") }
        await rig.pause(1)
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1, "맥에서 끊으면 iPad가 스스로 다시 접속하면 안 됩니다.")
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.pause(0.3)
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1)
        await rig.tearDown()
    }

    func testAfterTenMinutesAwayTheConnectionIsClosedUntilTouchID() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.connection.enteredBackground()
        rig.clock.advance(by: 500)
        XCTAssertFalse(rig.connection.returnedToForeground(), "10분 미만에서는 재인증이 필요 없어야 합니다.")
        await rig.waitForPicture("짧게 다녀온 뒤 화면", atMost: 2)

        rig.connection.enteredBackground()
        rig.clock.advance(by: 700)
        XCTAssertTrue(rig.connection.secureSession.isAuthenticated)
        XCTAssertTrue(rig.connection.returnedToForeground(), "10분 이상(잠자기 포함) 뒤에는 Touch ID가 먼저입니다.")
        XCTAssertEqual(rig.connection.status, .idle)
        XCTAssertFalse(rig.connection.secureSession.isAuthenticated)
        await rig.wait("맥 쪽 정리") { rig.network.host.openConnections == 0 }

        let attempts = rig.network.client.openedAddresses.count
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.pause(0.5)
        XCTAssertEqual(rig.network.client.openedAddresses.count, attempts, "재인증 전에 자동 재연결로 우회하면 안 됩니다.")
        await rig.tearDown()
    }

    // MARK: - Pairing

    func testPairingRegistersTheIPadAndLaterReconnectsWithItsOwnKey() async throws {
        let rig = LoopbackRig(isRegistered: false)
        try await rig.startHost()
        rig.connect(pairingKey: rig.server.beginPairing().keyData)
        await rig.waitForPicture("페어링 뒤 첫 화면")
        XCTAssertEqual(rig.hostDelegate.registeredDevice?.id, "ipad")

        // The QR code works only once, so coming back needs the key that the Mac issued.
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.waitForPicture("새 키로 돌아온 화면", atMost: 3)
        await rig.tearDown()
    }

    func testAnIPadThatTheMacDeclinesIsToldAndCutOff() async throws {
        let rig = LoopbackRig(isRegistered: false)
        rig.hostDelegate.setApproves(false)
        try await rig.startHost()
        rig.connect(pairingKey: rig.server.beginPairing().keyData)
        await rig.wait("거절 안내") { rig.connection.status == .failed("맥북 호스트에서 기기 등록을 거절했습니다.") }
        await rig.wait("맥 쪽 연결 닫기") { rig.network.host.openConnections == 0 }
        XCTAssertNil(rig.hostDelegate.registeredDevice)
        await rig.tearDown()
    }

    func testAnUnknownIPadIsToldAndCutOff() async throws {
        let rig = LoopbackRig(isRegistered: false)
        try await rig.startHost()
        rig.connect()
        await rig.wait("거절 안내") {
            if case let .failed(reason) = rig.connection.status { return reason.contains("QR 페어링을 다시") } else { return false }
        }
        await rig.wait("맥 쪽 연결 닫기") { rig.network.host.openConnections == 0 }
        await rig.tearDown()
    }

    // MARK: - The Mac's side

    func testQuittingTheMacAppIsExplainedAndNotRetried() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        await rig.server.stop(sayingGoodbye: "맥에서 BeamDesk를 껐습니다.")
        await rig.wait("종료 안내") { rig.connection.status == .failed("맥에서 BeamDesk를 껐습니다.") }
        await rig.pause(0.5)
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1)
    }

    func testRestartingTheMacServerBringsThePictureBackByItself() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        try await rig.startHost()
        await rig.waitForPicture("서버를 다시 켠 뒤 화면", atMost: 4)
        XCTAssertEqual(rig.connection.status, .connected(.homeWiFi))
        await rig.tearDown()
    }

    func testAnAddressThatAppearsLaterIsServedWithoutARestart() async throws {
        let rig = LoopbackRig()
        try await rig.server.start(port: 47920, config: .codingDefault(), bindAddresses: [LoopbackRig.bothAddresses[0]])
        rig.connect()
        await rig.waitForPicture("집 주소로 첫 화면")

        // Tailscale was started on the Mac only now.
        rig.server.updateBindAddresses(LoopbackRig.bothAddresses)
        await rig.pause(0.1)
        XCTAssertEqual(rig.connection.status, .connected(.homeWiFi), "주소가 늘어도 쓰던 연결은 그대로여야 합니다.")
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.waitForPicture("나중에 생긴 Tailscale 주소로 화면", atMost: 3)
        XCTAssertEqual(rig.connection.status, .connected(.tailscale))
        await rig.tearDown()
    }

    func testACaptureThatDiesStartsAgainByItself() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.screen.breakDown()
        await rig.waitForPicture("다시 시작된 화면", atMost: 1.5)

        // It may also fail to start for a while, for example while a display is being switched.
        rig.screen.failNextStart()
        rig.screen.breakDown()
        await rig.waitForPicture("두 번째 실패 뒤 화면", atMost: 4)
        XCTAssertEqual(rig.network.client.openedAddresses.count, 1, "맥 안의 문제로 연결까지 끊으면 안 됩니다.")
        await rig.tearDown()
    }

    func testStoppingTheSharingFromTheMacMenuBarEndsTheSession() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.screen.breakDown(userStopped: true)
        await rig.wait("공유 중지 안내") { rig.connection.status == .failed("맥에서 화면 공유를 멈췄습니다.") }
        await rig.pause(0.5)
        XCTAssertFalse(rig.screen.isRunning, "맥 주인이 멈춘 화면 공유를 스스로 다시 켜면 안 됩니다.")
        await rig.tearDown()
    }

    func testTheIPadIsToldWhyThereIsNoPicture() async throws {
        let rig = LoopbackRig()
        rig.screen.setFailsToStart(true)
        try await rig.startHost()
        rig.connect()
        await rig.wait("캡처 실패 안내") {
            rig.messages.contains { if case let .hostNotice(text?) = $0 { return text.contains("화면 기록") } else { return false } }
        }
        rig.screen.setFailsToStart(false)
        await rig.waitForPicture("권한을 준 뒤 화면", atMost: 6)
        XCTAssertTrue(rig.messages.contains(.hostNotice(nil)), "화면이 나오면 안내를 지워야 합니다.")
        await rig.tearDown()
    }

    func testTheIPadIsToldWhatAMacSettingKeepsFromWorking() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.input.onProblem?("맥의 한영 전환 단축키가 꺼져 있습니다.")
        await rig.wait("안내") { rig.messages.contains(.briefNotice("맥의 한영 전환 단축키가 꺼져 있습니다.")) }
        await rig.tearDown()
    }
}
