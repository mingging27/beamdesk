import Foundation
import Network
import BeamCore

/// `Network.framework` sockets for the iPad: TCP for control, UDP for media. Never relays and never sends video over TCP.
final class DirectClientTransport: ClientTransportLayer, @unchecked Sendable {
    private let netQueue = DispatchQueue(label: "com.beamdesk.ipad.transport", qos: .userInteractive)
    private let lock = NSLock()

    private var link: ClientLinkID = 0
    private var tcpConn: NWConnection?
    private var udpConn: NWConnection?
    private let deframer = TCPPacketDeframer()

    var onEvent: (@Sendable (ClientLinkID, ClientTransportEvent) -> Void)?
    var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
    var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)?

    init() {}

    func connect(link: ClientLinkID, address: String, port: UInt16) {
        disconnect()
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let conn = NWConnection(
            host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(integerLiteral: port),
            using: NWParameters(tls: nil, tcp: options)
        )
        lock.withLock {
            self.link = link
            tcpConn = conn
            deframer.reset()
        }

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.isCurrentTCP(conn) else { return }
            switch state {
            case .ready:
                self.onEvent?(link, .tcpReady)
                self.receiveTCP(on: conn, link: link)
            case let .failed(error):
                self.closeTCP(conn, link: link, reason: "연결이 끊어졌습니다. (\(error.localizedDescription))")
            case .waiting(.posix(.ECONNREFUSED)):
                self.closeTCP(conn, link: link, reason: "맥에서 BeamDesk가 실행 중이 아닙니다.")
            case let .waiting(error):
                // It may still succeed, for example while iPadOS asks about local network access.
                // `ClientLinkMachine` decides how long that is worth waiting for.
                self.onEvent?(link, .tcpWaiting(reason: Self.explanation(of: error, on: conn)))
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    func startUDP(address: String, port: UInt16) {
        let conn = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(integerLiteral: port), using: .udp)
        let (link, previous) = lock.withLock { () -> (ClientLinkID, NWConnection?) in
            let previous = udpConn
            udpConn = conn
            return (self.link, previous)
        }
        previous?.cancel()

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.isCurrentUDP(conn), case let .failed(error) = state else { return }
            self.onEvent?(link, .udpFailed(reason: "영상용 UDP 연결이 끊어졌습니다. (\(error.localizedDescription))"))
        }
        conn.start(queue: netQueue)
        receiveUDP(on: conn, link: link)
    }

    func disconnect() {
        lock.withLock { takeConnections() }.forEach { $0.cancel() }
    }

    func sendTCP(_ packet: OuterPacket) {
        let framed = packet.encodeTCPFramed()
        onBytesTransferred?(0, framed.count)
        lock.withLock { tcpConn }?.send(content: framed, completion: .idempotent)
    }

    func sendUDP(_ packet: OuterPacket) {
        let raw = packet.encode()
        onBytesTransferred?(0, raw.count)
        lock.withLock { udpConn }?.send(content: raw, completion: .idempotent)
    }

    // MARK: - Receiving

    private func receiveTCP(on conn: NWConnection, link: ClientLinkID) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, isComplete, error in
            guard let self, self.isCurrentTCP(conn) else { return }
            if let data, !data.isEmpty {
                self.onBytesTransferred?(data.count, 0)
                let result = self.lock.withLock {
                    self.deframer.appendChecked(data, maxFrameLength: BeamWire.maxTCPFrameSize)
                }
                if result.versionMismatch != nil {
                    self.onEvent?(link, .versionMismatch)
                    return
                }
                if result.exceededLimit {
                    self.closeTCP(conn, link: link, reason: "맥이 보낸 내용을 읽을 수 없습니다.")
                    return
                }
                for packet in result.packets {
                    self.onEvent?(link, .tcpPacket(packet))
                }
            }
            if isComplete || error != nil {
                self.closeTCP(conn, link: link, reason: "맥과의 연결이 끊어졌습니다.")
                return
            }
            self.receiveTCP(on: conn, link: link)
        }
    }

    private func receiveUDP(on conn: NWConnection, link: ClientLinkID) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.isCurrentUDP(conn) else { return }
            if let data, !data.isEmpty {
                self.onBytesTransferred?(data.count, 0)
                // Anyone can send a datagram, so one from another app version must not end the session.
                // A real mismatch is reported on the TCP connection.
                if let packet = OuterPacket.decode(data) {
                    self.onUDPDatagram?(packet)
                }
            }
            if let error {
                self.onEvent?(link, .udpFailed(reason: "영상용 UDP 연결이 끊어졌습니다. (\(error.localizedDescription))"))
                return
            }
            self.receiveUDP(on: conn, link: link)
        }
    }

    // MARK: - Helpers

    private static func explanation(of error: NWError, on conn: NWConnection) -> String {
        if conn.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return "iPad 설정의 BeamDesk에서 [로컬 네트워크]를 켜 주세요."
        }
        switch error {
        case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTDOWN), .posix(.EHOSTUNREACH):
            return "iPad가 지금 있는 네트워크에서는 맥까지 가는 길이 없습니다."
        default:
            return "응답이 없습니다. (\(error.localizedDescription))"
        }
    }

    private func isCurrentTCP(_ conn: NWConnection) -> Bool {
        lock.withLock { tcpConn === conn }
    }

    private func isCurrentUDP(_ conn: NWConnection) -> Bool {
        lock.withLock { udpConn === conn }
    }

    /// Does nothing when `conn` has already been replaced, so a dying connection cannot take the new one with it.
    private func closeTCP(_ conn: NWConnection, link: ClientLinkID, reason: String) {
        let closed = lock.withLock { tcpConn === conn ? takeConnections() : [] }
        guard !closed.isEmpty else { return }
        closed.forEach { $0.cancel() }
        onEvent?(link, .tcpClosed(reason: reason))
    }

    /// Call with `lock` held.
    private func takeConnections() -> [NWConnection] {
        let current = [tcpConn, udpConn].compactMap { $0 }
        tcpConn = nil
        udpConn = nil
        deframer.reset()
        return current
    }
}
