import Foundation
import Network
import BeamCore

/// Maintains an outbound connection to a `BeamRelay` server for Internet access behind NAT/CGNAT.
/// Supports STUN-like UDP hole punching discovery AND zero-knowledge E2EE UDP/TCP packet forwarding.
public final class RelayHostBridge: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case disconnected
        case connecting
        case registered(roomCode: String)
        case error(String)
    }

    private let queue = DispatchQueue(label: "com.beamdesk.relay.host", qos: .userInitiated)
    private var tcpConn: NWConnection?
    private var udpConn: NWConnection?
    private let deframer = TCPPacketDeframer()
    private var keepaliveTimer: DispatchSourceTimer?

    private var relayHost: String = ""
    private var relayPort: UInt16 = BeamWire.defaultRelayPort
    private var roomCode: String = ""
    private var hostName: String = ""

    public var onStateChanged: (@Sendable (State) -> Void)?
    public var onControlPacket: (@Sendable (OuterPacket) -> Void)?
    public var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
    public var onPeerUDPEndpoint: (@Sendable (String, UInt16) -> Void)?
    public var onPeerDisconnected: (@Sendable () -> Void)?

    public init() {}

    public func connect(relayHost: String, relayPort: UInt16, roomCode: String, hostName: String) {
        disconnect()
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.roomCode = roomCode
        self.hostName = hostName
        onStateChanged?(.connecting)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        let tcpParams = NWParameters(tls: nil, tcp: tcpOptions)

        guard let nwPort = NWEndpoint.Port(rawValue: relayPort) else {
            onStateChanged?(.error("잘못된 릴레이 포트"))
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(relayHost), port: nwPort, using: tcpParams)
        self.tcpConn = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendRegistration()
                self.startUDPBridge()
                self.startKeepalive()
                self.receiveTCPLoop(conn)
            case let .failed(err):
                self.onStateChanged?(.error("릴레이 연결 실패: \(err.localizedDescription)"))
            case let .waiting(err):
                self.onStateChanged?(.error("릴레이 대기 중: \(err.localizedDescription)"))
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    public func disconnect() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        tcpConn?.cancel()
        tcpConn = nil
        udpConn?.cancel()
        udpConn = nil
        deframer.reset()
        onStateChanged?(.disconnected)
    }

    public func sendTCPPacket(_ packet: OuterPacket) {
        let framed = packet.encodeTCPFramed()
        tcpConn?.send(content: framed, completion: .idempotent)
    }

    public func sendUDPForward(_ packet: OuterPacket) {
        let payload = packet.encode()
        var relayPayload = Data(capacity: 2 + roomCode.utf8.count + payload.count)
        let codeBytes = Data(roomCode.utf8)
        relayPayload.append(UInt8(min(codeBytes.count, 255)))
        relayPayload.append(codeBytes.prefix(255))
        relayPayload.append(0x01) // role = host
        relayPayload.append(payload)
        let outer = OuterPacket(type: .relayForwardUDP, payload: relayPayload).encode()
        udpConn?.send(content: outer, completion: .idempotent)
    }

    private func sendRegistration() {
        let msg = RelayControlMessage.register(role: .host, roomCode: roomCode, deviceName: hostName)
        if let json = try? JSONEncoder().encode(msg) {
            sendTCPPacket(OuterPacket(type: .relayControl, payload: json))
        }
    }

    private func startUDPBridge() {
        guard let nwPort = NWEndpoint.Port(rawValue: relayPort) else { return }
        let udp = NWConnection(host: NWEndpoint.Host(relayHost), port: nwPort, using: .udp)
        self.udpConn = udp
        udp.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.sendUDPBind()
                self?.receiveUDPLoop(udp)
            }
        }
        udp.start(queue: queue)
    }

    private func sendUDPBind() {
        let codeBytes = Data(roomCode.utf8)
        var payload = Data(capacity: 2 + codeBytes.count)
        payload.append(UInt8(min(codeBytes.count, 255)))
        payload.append(codeBytes.prefix(255))
        payload.append(0x01) // host
        let pkt = OuterPacket(type: .relayUDPBind, payload: payload).encode()
        udpConn?.send(content: pkt, completion: .idempotent)
    }

    private func startKeepalive() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 12, repeating: 12)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.sendUDPBind()
            if let json = try? JSONEncoder().encode(RelayControlMessage.keepalive) {
                self.sendTCPPacket(OuterPacket(type: .relayControl, payload: json))
            }
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func receiveTCPLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let packets = self.deframer.append(data)
                for pkt in packets {
                    if pkt.type == .relayControl {
                        self.handleRelayControl(pkt.payload)
                    } else {
                        self.onControlPacket?(pkt)
                    }
                }
            }
            if isComplete || error != nil {
                self.onStateChanged?(.error("릴레이 서버 연결 종료"))
                return
            }
            self.receiveTCPLoop(conn)
        }
    }

    private func receiveUDPLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let outer = OuterPacket.decode(data) {
                if outer.type == .relayForwardUDP {
                    // Strip relay header to unwrap inner E2EE packet
                    if let inner = OuterPacket.decode(outer.payload) {
                        self.onUDPDatagram?(inner)
                    }
                } else {
                    self.onUDPDatagram?(outer)
                }
            }
            if error == nil {
                self.receiveUDPLoop(conn)
            }
        }
    }

    private func handleRelayControl(_ payload: Data) {
        guard let msg = try? JSONDecoder().decode(RelayControlMessage.self, from: payload) else { return }
        switch msg {
        case let .registered(code, _):
            onStateChanged?(.registered(roomCode: code))
        case let .peerEndpoint(host, port):
            onPeerUDPEndpoint?(host, port)
        case .peerDisconnected:
            onPeerDisconnected?()
        case let .error(reason):
            onStateChanged?(.error(reason))
        default:
            break
        }
    }
}
