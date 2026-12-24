import Foundation
import Network
import BeamCore

/// Separated iPadOS `Network.framework` transport (Direct TCP control + UDP media only; zero relay, zero TCP video fallback).
public final class DirectClientTransport: ClientTransportLayer, @unchecked Sendable {
    private let netQueue = DispatchQueue(label: "com.beamdesk.ipad.transport", qos: .userInteractive)
    private let lock = NSLock()

    private var tcpConn: NWConnection?
    private var udpConn: NWConnection?
    private let deframer = TCPPacketDeframer()

    public var onTCPReady: (@Sendable () -> Void)?
    public var onTCPPacket: (@Sendable (OuterPacket) -> Void)?
    public var onTCPClosed: (@Sendable (String) -> Void)?
    public var onUDPReady: (@Sendable () -> Void)?
    public var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
    public var onUDPFailed: (@Sendable (String) -> Void)?
    public var onProtocolVersionMismatch: (@Sendable (_ receivedVersion: UInt8) -> Void)?
    public var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)?

    public init() {}

    public func connect(address: String, port: UInt16, timeoutSeconds: Int = 3) {
        disconnect()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onTCPClosed?("잘못된 포트 번호: \(port)")
            return
        }

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.connectionTimeout = timeoutSeconds
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        let conn = NWConnection(host: NWEndpoint.Host(address), port: nwPort, using: params)

        lock.withLock {
            tcpConn = conn
            deframer.reset()
        }

        conn.stateUpdateHandler = { [weak self] nwState in
            guard let self else { return }
            let isCurrent = self.lock.withLock { self.tcpConn === conn }
            guard isCurrent else { return }

            switch nwState {
            case .ready:
                self.onTCPReady?()
                self.receiveTCPLoop(conn)
            case let .failed(err):
                self.onTCPClosed?("TCP 연결 실패: \(err.localizedDescription)")
            case let .waiting(err):
                self.onTCPClosed?("호스트 도달 불가 (\(address):\(port)): \(err.localizedDescription)")
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    public func startUDP(address: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onUDPFailed?("잘못된 UDP 포트 번호: \(port)")
            return
        }
        let udp = NWConnection(host: NWEndpoint.Host(address), port: nwPort, using: .udp)
        let prevUDP = lock.withLock { () -> NWConnection? in
            let old = udpConn
            udpConn = udp
            return old
        }
        prevUDP?.cancel()

        udp.stateUpdateHandler = { [weak self] nwState in
            guard let self else { return }
            let isCurrent = self.lock.withLock { self.udpConn === udp }
            guard isCurrent else { return }

            switch nwState {
            case .ready:
                self.onUDPReady?()
                self.receiveUDPLoop(udp)
            case let .failed(err):
                self.onUDPFailed?("UDP 소켓 오류: \(err.localizedDescription)")
            case let .waiting(err):
                self.onUDPFailed?("UDP 경로 대기 실패: \(err.localizedDescription)")
            default:
                break
            }
        }
        udp.start(queue: netQueue)
    }

    public func disconnect() {
        let (t, u) = lock.withLock { () -> (NWConnection?, NWConnection?) in
            let res = (tcpConn, udpConn)
            tcpConn = nil
            udpConn = nil
            deframer.reset()
            return res
        }
        t?.cancel()
        u?.cancel()
    }

    public func sendTCP(_ packet: OuterPacket) {
        let framed = packet.encodeTCPFramed()
        onBytesTransferred?(0, framed.count)
        let conn = lock.withLock { tcpConn }
        conn?.send(content: framed, completion: .idempotent)
    }

    public func sendUDP(_ packet: OuterPacket) {
        let raw = packet.encode()
        onBytesTransferred?(0, raw.count)
        let conn = lock.withLock { udpConn }
        conn?.send(content: raw, completion: .idempotent)
    }

    private func receiveTCPLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let isCurrent = self.lock.withLock { self.tcpConn === conn }
            guard isCurrent else { return }

            if let data, !data.isEmpty {
                self.onBytesTransferred?(data.count, 0)
                let res = self.lock.withLock {
                    self.deframer.appendChecked(data, maxFrameLength: BeamWire.maxTCPFrameSize)
                }
                if let mismatch = res.versionMismatch {
                    self.onProtocolVersionMismatch?(mismatch.received)
                    return
                }
                for pkt in res.packets {
                    self.onTCPPacket?(pkt)
                }
            }
            if isComplete || error != nil {
                self.onTCPClosed?("호스트와의 제어 연결이 종료되었습니다.")
                return
            }
            self.receiveTCPLoop(conn)
        }
    }

    private func receiveUDPLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            let isCurrent = self.lock.withLock { self.udpConn === conn }
            guard isCurrent else { return }

            if let data, !data.isEmpty {
                self.onBytesTransferred?(data.count, 0)
                switch OuterPacket.decodeDetailed(data) {
                case let .packet(outer):
                    self.onUDPDatagram?(outer)
                case let .versionMismatch(received, _):
                    self.onProtocolVersionMismatch?(received)
                case .invalid:
                    break
                }
            }
            if error == nil {
                self.receiveUDPLoop(conn)
            }
        }
    }
}
