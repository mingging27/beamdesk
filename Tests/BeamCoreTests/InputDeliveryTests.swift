import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// Clicks and keys travel over TCP and UDP at the same time. The Mac uses whichever copy comes first.
final class InputOrderTests: XCTestCase {
    private var order = InputOrder()

    func testEachInputIsCarriedOutOnceAndInOrder() {
        XCTAssertEqual(received(1...1), [1])
        XCTAssertEqual(received(1...1), [], "다른 길로 온 같은 입력을 두 번 넣으면 안 됩니다.")
        XCTAssertEqual(received(1...3), [2, 3])
        XCTAssertEqual(received(5...6), [], "빠진 4를 앞지르면 안 됩니다.")
        XCTAssertEqual(received(4...4), [4, 5, 6])
        XCTAssertEqual(received(3...6), [])
    }

    func testNumberedInputsSurviveTheWire() {
        let inputs = NumberedInputs(first: 70_000, inputs: [
            TrackedInputPacket(inputID: 9, event: .keyDown(macKeyCode: 36, modifiers: [.shift, .control])),
            TrackedInputPacket(event: .unicodeText("한글")),
            TrackedInputPacket(event: .mouseUp(button: 1, x: 0.5, y: 0.25))
        ])
        let wire = inputs.encodeInner()
        XCTAssertEqual(wire.first, InnerPayloadType.numberedInputs.rawValue)
        XCTAssertEqual(NumberedInputs(body: wire.dropFirst()), inputs)
        XCTAssertNil(NumberedInputs(body: wire.dropFirst().dropLast()))
        XCTAssertNil(NumberedInputs(body: Data([0, 0, 0, 1])))
    }

    /// Each input is a key whose code is its number.
    private func received(_ numbers: ClosedRange<UInt32>) -> [UInt16] {
        order.received(NumberedInputs(first: numbers.lowerBound, inputs: numbers.map(key))).map(code)
    }
}

private func key(_ number: UInt32) -> TrackedInputPacket {
    TrackedInputPacket(event: .keyDown(macKeyCode: UInt16(number)))
}

private func code(_ input: TrackedInputPacket) -> UInt16 {
    guard case let .keyDown(code, _) = input.event else { return 0 }
    return code
}

/// The same with the real connection code of both sides.
@MainActor
final class InputDeliveryTests: XCTestCase {
    private var rig: LoopbackRig!

    override func setUp() async throws {
        rig = LoopbackRig()
        rig.network.setDelay(0.02)
        try await rig.startStreaming()
    }

    override func tearDown() async throws {
        await rig.tearDown()
    }

    private var pressedKeys: [UInt16] {
        rig.input.events.compactMap { if case let .keyDown(code, _) = $0 { return code } else { return nil } }
    }

    private func press(_ numbers: ClosedRange<UInt32>, every interval: TimeInterval = 0) async {
        for number in numbers {
            rig.connection.send(key(number))
            await rig.pause(interval)
        }
    }

    func testKeysDoNotWaitForALostTCPPacket() async {
        rig.network.holdTCP(for: 0.6)
        await press(1...5)
        let took = await rig.wait("키 입력", atMost: 1) { pressedKeys.count == 5 }
        XCTAssertLessThan(took, 0.2, "TCP가 잃은 조각을 다시 보내는 동안에도 키는 들어가야 합니다.")
        await rig.pause(0.8)
        XCTAssertEqual(pressedKeys, [1, 2, 3, 4, 5], "늦게 온 TCP 쪽 입력이 또 들어가면 안 됩니다.")
    }

    func testKeysArriveInOrderWhenManyUDPPacketsAreLost() async {
        for number in UInt32(1)...12 {
            if !number.isMultiple(of: 4) { rig.network.loseUplink(packets: 1) }
            await press(number...number, every: 0.02)
        }
        await rig.wait("키 입력", atMost: 1) { pressedKeys.count == 12 }
        XCTAssertEqual(pressedKeys, Array(1...12))
    }

    /// Nothing comes after the last key that could reveal its loss.
    func testTheLastKeyIsRepeatedOverUDP() async {
        await press(1...1)
        await rig.pause(0.1)
        rig.network.holdTCP(for: 0.6)
        rig.network.loseUplink(packets: 1)
        await press(2...2)
        let took = await rig.wait("마지막 키", atMost: 1) { pressedKeys == [1, 2] }
        XCTAssertLessThan(took, 0.2)
    }

    func testNumbersStartOverAfterAReconnect() async {
        await press(1...3)
        await rig.wait("첫 접속의 키") { pressedKeys.count == 3 }
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.waitForPicture("다시 접속", atMost: 3)
        await press(4...6)
        await rig.wait("다시 접속한 뒤의 키", atMost: 1) { pressedKeys == [1, 2, 3, 4, 5, 6] }
    }

    /// ⌘V must not overtake the text that it is supposed to paste.
    func testAKeyAfterAClipboardUpdateWaitsForIt() async {
        rig.network.holdTCP(for: 0.4)
        XCTAssertTrue(rig.connection.send(.clipboardUpdate(text: "붙여넣을 글", originID: "ipad")))
        await press(1...3)
        await rig.pause(0.2)
        XCTAssertEqual(pressedKeys, [])
        await rig.wait("클립보드 뒤의 키", atMost: 1) { pressedKeys == [1, 2, 3] }
    }

    /// Behind a phone with a weak signal a click once waited 14 s for all the movements and pings before it.
    func testAClickDoesNotWaitBehindOldMovements() async {
        rig.network.narrowUplink(toPacketsPerSecond: 40)
        for step in UInt32(1)...240 {
            rig.connection.send(TrackedInputPacket(event: .mouseMove(x: Float(step) / 240, y: 0.5, seq: step)))
            await rig.pause(1.0 / 60)
        }
        rig.connection.send(TrackedInputPacket(event: .mouseDown(button: 0, x: 1, y: 0.5, clickCount: 1)))
        let isPressed = { [rig] in rig!.input.events.contains { if case .mouseDown = $0 { return true } else { return false } } }
        let took = await rig.wait("클릭", atMost: 12, until: isPressed)
        XCTAssertLessThan(took, 0.8)

        let beforeClick = rig.input.events.prefix { if case .mouseDown = $0 { return false } else { return true } }
        XCTAssertEqual(beforeClick.last, .mouseMove(x: 1, y: 0.5, seq: 240), "클릭하기 전에 포인터가 손이 멈춘 곳까지 가 있어야 합니다.")
    }

    /// A weak signal loses packets too, and TCP then holds back everything that follows the lost one.
    func testAClickDoesNotWaitForALostTCPPacketWhenTheSignalIsWeak() async {
        rig.network.narrowUplink(toPacketsPerSecond: 40)
        for step in UInt32(1)...120 {
            rig.connection.send(TrackedInputPacket(event: .mouseMove(x: Float(step) / 120, y: 0.5, seq: step)))
            await rig.pause(1.0 / 60)
        }
        XCTAssertGreaterThan(rig.connection.uplinkPause(at: ProcessInfo.processInfo.systemUptime), 0, "길이 밀린 상태여야 합니다.")
        rig.network.holdTCP(for: 2)
        rig.connection.send(TrackedInputPacket(event: .mouseDown(button: 0, x: 1, y: 0.5, clickCount: 1)))
        let isPressed = { [rig] in rig!.input.events.contains { if case .mouseDown = $0 { return true } else { return false } } }
        let took = await rig.wait("클릭", atMost: 3, until: isPressed)
        XCTAssertLessThan(took, 1)
    }

    func testKeysDoNotWaitBehindTheirOwnCopies() async {
        rig.network.narrowUplink(toPacketsPerSecond: 25)
        await press(1...50, every: 0.08)
        let took = await rig.wait("마지막 키", atMost: 12) { pressedKeys.count == 50 }
        XCTAssertLessThan(took, 1.4)
        XCTAssertEqual(pressedKeys, Array(1...50))
    }

    /// Over another network everything may take longer from the start, without anything waiting in line.
    func testALongerWayIsNotMistakenForALine() async {
        await press(1...1)
        rig.network.setDelay(0.25)
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.waitForPicture("더 먼 길로 다시 접속")
        await press(2...2)
        await rig.pause(0.6)
        let before = rig.viewer.pongs
        await rig.pause(0.5)
        XCTAssertGreaterThanOrEqual(rig.viewer.pongs - before, 14, "먼 길에서도 평소처럼 자주 보내야 합니다.")
    }

    func testTheMacKnowsHowLongTheWayIs() async {
        await press(1...1)
        await rig.pause(0.3)
        XCTAssertGreaterThan(rig.input.roundTrip, 0.04)
        XCTAssertLessThan(rig.input.roundTrip, 0.5)
    }

    func testTheRadioIsKeptAwakeWhileTheIPadIsUsed() async {
        await press(1...1)
        let before = rig.viewer.pongs
        await rig.pause(0.5)
        XCTAssertGreaterThanOrEqual(rig.viewer.pongs - before, 14, "쓰는 동안에는 신호를 더 자주 보내 무선이 잠들지 않게 해야 합니다.")

        await rig.pause(1.5)
        let whenIdle = rig.viewer.pongs
        await rig.pause(0.5)
        XCTAssertLessThanOrEqual(rig.viewer.pongs - whenIdle, 7, "안 쓰는 동안에는 데이터와 배터리를 아껴야 합니다.")
    }
}
