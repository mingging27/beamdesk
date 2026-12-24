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
