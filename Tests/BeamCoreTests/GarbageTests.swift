import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// Whatever arrives from the network, neither app crashes. The damage is the same in every run, so a crash can be repeated.
final class GarbageTests: XCTestCase {
    /// SplitMix64
    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    private var random = SeededRandom(state: 20_261_225)

    // MARK: - Correct packets of every kind

    private let inputs: [InputEvent] = [
        .mouseMove(x: 0.5, y: 0.5, seq: 1), .mouseMoveDelta(dx: 1, dy: 2, seq: 2), .mouseDown(button: 0, x: 0, y: 0, clickCount: 1), .mouseUp(button: 0, x: 0, y: 0),
        .scroll(dx: 1, dy: 2, isPrecise: true), .scrollEnd(vx: 3_000, vy: 4_000), .keyDown(macKeyCode: 1, modifiers: .command), .keyUp(macKeyCode: 1),
        .unicodeText("한글"), .systemShortcut(.spotlight), .keyHoldKeepAlive(macKeyCode: 55)
    ]

    private var fromIPad: [Data] {
        let messages: [ControlMessage] = [
            .clientDisplayMetrics(widthPx: 2360, heightPx: 1640), .requestKeyframe, .pauseStream, .resumeStream, .releaseAllInputs,
            .updateConfigPatch(StreamConfigPatch(displayID: 1, codec: .h264, fps: 30, resolutionPreset: .p720, targetBitrateKbps: 5_000, adaptiveBitrate: true, fecEnabled: false, audioEnabled: true, clipboardSyncEnabled: false, showCursor: false, remoteQuality: .high)),
            .abrFeedback(lossRate: 0.1, lossSampleCount1s: 100, receivedFPS: 30), .connectionReport(ConnectionReport(seconds: 5, measured: [.roundTrip: [1, 2]])),
            .clipboardUpdate(text: "글", originID: "ipad"), .pasteText(id: UUID(), text: "글", pressReturn: true)
        ]
        return messages.compactMap { try? $0.encodeInner() } + inputs.map { TrackedInputPacket(inputID: 3, event: $0).encodeInner() } + [
            NumberedInputs(first: 1, inputs: inputs.map { TrackedInputPacket(inputID: 3, event: $0) }).encodeInner(),
            RepairRequest(frames: [MissingShards(frameID: 3, dataIndexes: [1, 2]), MissingShards(frameID: 4)]).encodeInner(),
            FrameAckPacket(latestProcessedFrameID: 5).encodeInner(), LinkPing(sentAtUs: 5, lastRTTUs: 6).encodeInner(), UDPProbeCodec.encodeProbe(nonce: 7)
        ]
    }

    private var fromMac: [Data] {
        let picture = EncodedVideoFrame(frameID: 1, timestampUs: 5, codec: .hevc, isKeyframe: true, width: 2360, height: 1534, payload: Data(repeating: 3, count: 3_000))
        let messages: [ControlMessage] = [
            .hostInfo(hostName: "맥", displays: [DisplayInfo(id: 1, name: "내장", width: 2560, height: 1664, scaleFactor: 2, isMain: true)], activeConfig: .codingDefault(), audioSampleRate: 48_000, audioChannels: 2, grantedDeviceKey: "abc"),
            .configSync(activeConfig: .codingDefault(), audioSampleRate: 1, audioChannels: 1), .inputCaptureResult(inputID: 1, captured: true, frameID: 2, injectedAtUs: 3),
            .hostNotice("x"), .briefNotice("y"), .pasteResult(id: UUID(), failure: "z"), .disconnect(reason: "끝")
        ]
        return messages.compactMap { try? $0.encodeInner() } + FrameChunker.chunk(frame: picture, fecEnabled: true, fecGroupSize: 2).map { $0.encodeInner() } + [
            AudioFramePacket(sequence: 1, timestampUs: 2, payload: Data(count: 30)).encodeInner(), LinkPong(echoedSentAtUs: 1, hostTimeUs: 2, inFlightFrames: 3).encodeInner(),
            LatestFrameNoticePacket(latestFrameID: 9).encodeInner(), UDPProbeCodec.encodeAck(nonce: 7)
        ]
    }

    // MARK: - Damage

    private func damaged(_ packet: Data) -> Data {
        // Half of the messages stay correct JSON, but one of their numbers is as odd as it can be.
        if packet.first == InnerPayloadType.controlJSON.rawValue, Bool.random(using: &random), let odd = withOddNumber(packet) { return odd }
        var bytes = packet
        for _ in 0..<Int.random(in: 1...4, using: &random) where !bytes.isEmpty {
            let index = Int.random(in: 0..<bytes.count, using: &random)
            switch Int.random(in: 0..<5, using: &random) {
            case 0: bytes[index] = UInt8.random(in: 0...255, using: &random)
            case 1: bytes[index] = [0, 1, 0x7F, 0x80, 0xFF].randomElement(using: &random)!
            case 2: bytes = Data(bytes.prefix(index))
            case 3: bytes.insert(contentsOf: (0..<8).map { _ in UInt8.random(in: 0...255, using: &random) }, at: index)
            default: bytes.replaceSubrange(index..., with: Data(repeating: 0xFF, count: bytes.count - index))
            }
        }
        return bytes
    }

    private func withOddNumber(_ packet: Data) -> Data? {
        let json = String(decoding: packet.dropFirst(), as: UTF8.self)
        let numbers = json.ranges(ofPattern: #"(?<=[:\[,])-?[0-9.]+(?=[,}\]])"#)
        guard let number = numbers.randomElement(using: &random) else { return nil }
        let odd = ["0", "-1", "255", "65536", "4294967295", "9223372036854775807", "-9223372036854775808", "1e308", "-1e308", "1e-308", "0.5"].randomElement(using: &random)!
        return packet.prefix(1) + Data(json.replacingCharacters(in: number, with: odd).utf8)
    }

    // MARK: - Tests

    func testDamagedPacketsAreIgnoredByWhateverReadsThem() throws {
        let host = HostAuthCoordinator(rateLimiter: AuthRateLimiter(maxFailuresBeforeLock: .max))
        let key = host.pairingManager.beginPairing().keyData
        var reassembler = FrameReassembler(), order = InputOrder(), now = 1.0
        let packets = fromIPad + fromMac
        for round in 0..<6_000 {
            let packet = damaged(packets[round % packets.count])
            let body = packet.dropFirst()
            now += 0.01

            // Before the login
            _ = TCPPacketDeframer().appendChecked(damaged(OuterPacket(type: .clientHello, payload: packet).encodeTCPFramed()), maxFrameLength: 4_096)
            _ = OuterPacket.decode(packet)
            _ = LoginRefusal(payload: packet)
            _ = PairingPayload.fromURI("beamdesk://pair?v=3&d=" + PairingKeyCodec.encodeBase64URL(packet))
            if round % 10 == 0 {
                let connection = ObjectIdentifier(host)
                var iPad = SteppingIPad(key: key)
                XCTAssertThrowsError(try iPad.confirm(damaged(Data(count: 48))))
                guard case .reject = host.handleClientHello(damaged(try iPad.hello()), pathKind: .homeWiFi, remoteKey: "1.2.3.4", connID: connection),
                      case .reject = host.verifyAuthConfirm(packet, connID: connection) else { return XCTFail("망가진 로그인이 통과하면 안 됩니다.") }
            }

            // After it
            if let shard = VideoShardPacket.decodeInner(packet) { _ = reassembler.ingest(shard, now: now) }
            if let notice = LatestFrameNoticePacket.decodeBody(body) { _ = reassembler.hostAnnounced(latestFrameID: notice.latestFrameID, now: now) }
            _ = reassembler.poll(now: now)
            _ = reassembler.recentLossStats(now: now)
            if round % 50 == 0 { reassembler = FrameReassembler() }
            if let numbered = NumberedInputs(body: body) { _ = order.received(numbered) }
            _ = AudioFramePacket.decodeInner(packet)
            _ = VideoPayload.split(packet)
            _ = LinkPong(body: body)
            _ = try? ControlMessage.decodeJSON(body)
        }
    }

    /// Found by a fuzzer: the frame after the last one that has a number.
    func testTheHighestFrameNumberIsNoProblem() {
        let last = EncodedVideoFrame(frameID: .max, timestampUs: 1, codec: .hevc, isKeyframe: true, width: 100, height: 100, payload: Data(count: 10))
        let shard = FrameChunker.chunk(frame: last, fecEnabled: false)[0]
        for isAnnouncedFirst in [false, true] {
            let reassembler = FrameReassembler()
            if isAnnouncedFirst { _ = reassembler.hostAnnounced(latestFrameID: .max, now: 1) }
            _ = reassembler.ingest(shard, now: 1)
            _ = reassembler.hostAnnounced(latestFrameID: .max, now: 1.1)
            _ = reassembler.ingest(shard, now: 1.2)
        }
    }

    /// Everything here is encrypted correctly, so it does reach the server, the flow control and the quality control.
    @MainActor
    func testTheMacKeepsRunningWhateverThePairedIPadSends() async throws {
        let rig = LoopbackRig()
        rig.network.setDelay(0.001)
        try await rig.startStreaming()
        for round in 1...8 {
            for packet in (0..<150).map({ damaged(fromIPad[$0 % fromIPad.count]) }) {
                if Bool.random(using: &random) { rig.connection.secureSession.sendControl(packet) } else { rig.connection.secureSession.sendDatagram(packet) }
            }
            await rig.pause(0.15)
            // It may have paused the stream or ended the session, but a new login has to put everything right.
            rig.connect()
            await rig.waitForPicture("\(round)번째 새 연결의 화면")
        }
        await rig.tearDown()
    }

    func testDamagedInputNeverStopsWhatMovesThePointerAndTypes() {
        let injector = InputInjector(hotKeySettings: { [:] }, windows: ClosingWindows(), post: { _ in })
        // A shortcut takes its time, and has no numbers in it.
        let some = inputs.filter { if case .systemShortcut = $0 { false } else { true } }
        for round in 0..<5_000 {
            if let input = InputEvent.decode(damaged(some[round % some.count].encode())) { injector.handle(input) }
        }
        injector.releaseAllAndReset()
    }
}

private extension String {
    func ranges(ofPattern pattern: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = [], start = startIndex
        while let next = range(of: pattern, options: .regularExpression, range: start..<endIndex) {
            found.append(next)
            start = next.upperBound
        }
        return found
    }
}
