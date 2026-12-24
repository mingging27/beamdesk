import Foundation
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// A registered iPad and its Mac, both running the real connection code over a `LoopbackNetwork`.
@MainActor
final class LoopbackRig {
    nonisolated static let homeAddress = "192.168.35.27"
    nonisolated static let tailscaleAddress = "100.90.1.2"
    nonisolated static let home = NetworkSnapshot(localAddresses: ["192.168.35.40"], hasTailscaleAddress: true)
    nonisolated static let hotspot = NetworkSnapshot(isMetered: true, localAddresses: ["172.20.10.3"], hasTailscaleAddress: true)
    static let bothAddresses = [(ip: homeAddress, pathKind: TransportPathKind.homeWiFi), (ip: tailscaleAddress, pathKind: TransportPathKind.tailscale)]

    let network: LoopbackNetwork
    let screen = FakeScreen()
    let input = FakeInput()
    let hostDelegate = RecordingHostDelegate()
    let server: HostServer
    let connection: ClientConnection
    let viewer: FakeViewer
    let clock = TestClock()

    private let hostID = UUID()
    private let key = PairingKeyCodec.generate256BitKey()
    private(set) var statuses: [ClientLinkMachine.Status] = []
    private(set) var messages: [ControlMessage] = []

    init(isRegistered: Bool = true, connectionLog: ConnectionLog? = nil) {
        network = LoopbackNetwork(reachable: [:])
        server = HostServer(
            hostID: hostID.uuidString,
            hostName: "테스트 맥",
            registeredDevice: isRegistered ? RegisteredDevice(id: "ipad", name: "iPad", authKeyBase64URL: key.base64URL) : nil,
            transport: network.host,
            captureEngine: screen,
            inputInjector: input,
            connectionLog: connectionLog
        )
        server.delegate = hostDelegate
        let clock = self.clock
        let unlockPolicy = BiometricUnlockPolicy(nowProvider: { clock.now })
        unlockPolicy.markUnlocked()
        connection = ClientConnection(transport: network.client, keyStore: MemoryKeyStore(), unlockPolicy: unlockPolicy, deviceName: "테스트 iPad")
        viewer = FakeViewer(connection: connection)
        connection.onStatusChanged = { [weak self] in self?.statuses.append($0) }
        connection.onControlMessage = { [weak self] in self?.messages.append($0) }
        connection.onSessionReset = { [viewer] in viewer.reset() }
    }

    func startHost() async throws {
        try await server.start(port: 47920, config: .codingDefault(), bindAddresses: Self.bothAddresses)
    }

    func connect(on snapshot: NetworkSnapshot = home, pairingKey: Data? = nil) {
        connection.networkChanged(snapshot)
        connection.connect(
            to: ConnectTarget(directHost: Self.homeAddress, tailscaleHost: Self.tailscaleAddress, port: 47920, isPairing: pairingKey != nil),
            hostID: hostID,
            clientDeviceID: "ipad",
            authKey: pairingKey ?? key.raw
        )
    }

    /// Starts both sides and waits for the first picture.
    func startStreaming(on snapshot: NetworkSnapshot = home, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await startHost()
        connect(on: snapshot)
        await waitForPicture("첫 화면", file: file, line: line)
    }

    func tearDown() async {
        connection.stop()
        await server.stop()
    }

    // MARK: - Waiting

    /// Polls until `condition` holds and returns how long that took.
    @discardableResult
    func wait(
        _ what: String,
        atMost limit: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: () -> Bool
    ) async -> TimeInterval {
        let start = LoopbackNetwork.now
        while !condition() {
            if LoopbackNetwork.now - start > limit {
                XCTFail("\(what): \(limit)초 안에 되지 않았습니다. 상태 \(connection.status), 기록 \(statuses)", file: file, line: line)
                return LoopbackNetwork.now - start
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return LoopbackNetwork.now - start
    }

    /// Waits for frames captured from now on, which is what the person would call "the picture is back".
    @discardableResult
    func waitForPicture(_ what: String, atMost limit: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line) async -> TimeInterval {
        let start = LoopbackNetwork.now
        return await wait(what, atMost: limit, file: file, line: line) {
            connection.status.isConnected && viewer.newestFrameCapturedAt > start
        }
    }

    func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}

/// Reassembles and acknowledges video like the iPad does, without decoding it.
final class FakeViewer: @unchecked Sendable {
    private let lock = NSLock()
    private let reassembler = FrameReassembler()
    private let acks = ClientAckAccumulator()
    private var _newestFrameCapturedAt: TimeInterval = 0
    private var _framesShown = 0
    private var _keyframesShown = 0
    private var _pongs = 0

    /// When the Mac captured the newest frame that arrived complete.
    var newestFrameCapturedAt: TimeInterval { lock.withLock { _newestFrameCapturedAt } }
    var framesShown: Int { lock.withLock { _framesShown } }
    var keyframesShown: Int { lock.withLock { _keyframesShown } }
    var framesRepaired: Int { lock.withLock { reassembler.totalFramesRepaired } }
    var pongs: Int { lock.withLock { _pongs } }

    @MainActor
    init(connection: ClientConnection) {
        connection.transport.onUDPDatagram = { [weak self, weak connection] packet in
            if let self, let connection { self.received(packet, for: connection) }
        }
    }

    func reset() {
        lock.withLock { reassembler.reset() }
        acks.reset()
    }

    private func received(_ packet: OuterPacket, for connection: ClientConnection) {
        guard packet.type == .encryptedMedia,
              let plaintext = try? connection.secureSession.currentSession?.decryptMedia(packet.payload),
              let type = plaintext.first.flatMap(InnerPayloadType.init(rawValue:)) else { return }
        let now = LoopbackNetwork.now
        connection.heardFromMac(at: now)
        switch type {
        case .udpPathAck:
            if let nonce = UDPProbeCodec.decodeNonce(from: Data(plaintext.dropFirst())) { connection.udpProbeAnswered(nonce: nonce) }
        case .videoShard:
            guard let shard = VideoShardPacket.decodeInner(plaintext) else { return }
            act(on: lock.withLock { reassembler.ingest(shard, now: now) }, for: connection)
        case .latestFrameNotice:
            guard let notice = LatestFrameNoticePacket.decodeBody(plaintext.dropFirst()) else { return }
            act(on: lock.withLock { reassembler.hostAnnounced(latestFrameID: notice.latestFrameID, now: now) }, for: connection)
        case .linkPong:
            guard let pong = LinkPong(body: plaintext.dropFirst()) else { return }
            _ = connection.linkPongReceived(pong, at: now)
            lock.withLock { _pongs += 1 }
            act(on: lock.withLock { reassembler.somethingElseArrived(now: now) }, for: connection)
        default:
            break
        }
    }

    private func act(on result: ReassemblyResult, for connection: ClientConnection) {
        if let dropped = result.abandonedFrameIDs.last { acknowledge(dropped, flags: .abandoned, on: connection) }
        if !result.missing.isEmpty {
            connection.secureSession.sendDatagram(RepairRequest(frames: result.missing).encodeInner())
        }
        for frame in result.completed.map(\.frame) {
            lock.withLock {
                _framesShown += 1
                if frame.isKeyframe { _keyframesShown += 1 }
                _newestFrameCapturedAt = Double(frame.timestampUs) / 1_000_000
            }
            acknowledge(frame.frameID, on: connection)
        }
        if result.shouldRequestKeyframe {
            onMainQueue { connection.send(.requestKeyframe) }
        }
    }

    private func acknowledge(_ frameID: UInt32, flags: FrameAckFlags = [], on connection: ClientConnection) {
        guard let ack = acks.markProcessed(frameID: frameID, flags: flags) else { return }
        connection.secureSession.sendDatagram(ack.encodeInner())
    }
}

final class MemoryKeyStore: ClientDeviceKeyStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [UUID: String] = [:]
    func key(for hostID: UUID) -> String? { lock.withLock { keys[hostID] } }
    func saveDeviceKey(_ keyBase64URL: String, for hostID: UUID) -> KeychainUpsertResult {
        lock.withLock { keys[hostID] = keyBase64URL }
        return .added
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval { lock.withLock { value } }
    func advance(by seconds: TimeInterval) { lock.withLock { value += seconds } }
}
