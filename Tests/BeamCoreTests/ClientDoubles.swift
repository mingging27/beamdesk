import Foundation
@testable import BeamCore

/// Records what the iPad side sends and does nothing else.
final class RecordingClientTransport: ClientTransportLayer, @unchecked Sendable {
    var onEvent: (@Sendable (ClientLinkID, ClientTransportEvent) -> Void)?
    var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
    var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)?

    private let lock = NSLock()
    private var _sentTCP: [OuterPacket] = []
    private var _sentUDP: [OuterPacket] = []
    private var _disconnectCount: Int = 0

    var sentTCPPackets: [OuterPacket] { lock.withLock { _sentTCP } }
    var sentUDPPackets: [OuterPacket] { lock.withLock { _sentUDP } }
    var disconnectCallCount: Int { lock.withLock { _disconnectCount } }

    func resetRecorded() {
        lock.withLock {
            _sentTCP.removeAll()
            _sentUDP.removeAll()
            _disconnectCount = 0
        }
    }

    func connect(link: ClientLinkID, address: String, port: UInt16) {}
    func startUDP(address: String, port: UInt16) {}
    func disconnect() { lock.withLock { _disconnectCount += 1 } }
    func sendTCP(_ packet: OuterPacket) { lock.withLock { _sentTCP.append(packet) } }
    func sendUDP(_ packet: OuterPacket) { lock.withLock { _sentUDP.append(packet) } }
}

/// An iPad that logs in one message at a time, so that a test can get in between.
struct SteppingIPad {
    private var handshake: NoiseHandshake
    private let introduction: Data

    init(key: Data, id: String = "ipad", name: String = "iPad") {
        handshake = NoiseHandshake(presharedKey: key)
        introduction = try! JSONEncoder().encode(DeviceIntroduction(id: id, name: name))
    }

    mutating func hello() throws -> Data { try handshake.hello(payload: DeviceIntroduction.commitment(to: introduction)) }

    /// Its second message, and its end of the session. Fails when whoever answered does not have the key.
    mutating func confirm(_ answer: Data) throws -> (message: Data, session: E2EESession) {
        let session = try handshake.finish(answer)
        return (try session.encryptControl(introduction), session)
    }
}
