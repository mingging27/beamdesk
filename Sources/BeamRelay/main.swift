import Foundation
import Darwin
import BeamCore

/// Zero-Knowledge E2EE Relay & STUN-style UDP Hole-Punching Rendezvous Server.
/// Never possesses any encryption keys or PINs; routes encrypted frames by Room Code only.
final class BeamRelayServer {
    private struct UDPEndpoint {
        var addr: sockaddr_in
        var host: String
        var port: UInt16
        var updatedAt: Date
    }

    private final class TCPPeer {
        let fd: Int32
        let role: RelayRole
        let deviceName: String
        let sendLock = NSLock()

        init(fd: Int32, role: RelayRole, deviceName: String) {
            self.fd = fd
            self.role = role
            self.deviceName = deviceName
        }

        func send(_ packet: OuterPacket) {
            let data = packet.encodeTCPFramed()
            sendLock.withLock {
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < data.count {
                        let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                        if n <= 0 { break }
                        sent += n
                    }
                }
            }
        }
    }

    private final class Room {
        let code: String
        var hostTCP: TCPPeer?
        var clientTCP: TCPPeer?
        var hostUDP: UDPEndpoint?
        var clientUDP: UDPEndpoint?

        init(code: String) {
            self.code = code
        }
    }

    private let port: UInt16
    private let lock = NSLock()
    private var rooms: [String: Room] = [:]
    private var udpSocketFD: Int32 = -1
    private var tcpSocketFD: Int32 = -1

    init(port: UInt16) {
        self.port = port
    }

    func run() -> Never {
        startUDPListener()
        startTCPListener()
        log("BeamRelay Zero-Knowledge 서버 실행 중 (TCP + UDP 포트 \(port))")
        dispatchMain()
    }

    private func startUDPListener() {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        precondition(fd >= 0, "UDP 소켓 생성 실패")
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = makeSockAddrIn(port: port)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindRes == 0, "UDP 포트 \(port) 바인딩 실패 (errno: \(errno))")
        self.udpSocketFD = fd

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.udpReceiveLoop(fd: fd)
        }
    }

    private func startTCPListener() {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        precondition(fd >= 0, "TCP 소켓 생성 실패")
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = makeSockAddrIn(port: port)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindRes == 0, "TCP 포트 \(port) 바인딩 실패 (errno: \(errno))")
        precondition(Darwin.listen(fd, 64) == 0, "TCP listen 실패")
        self.tcpSocketFD = fd

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.tcpAcceptLoop(listenFD: fd)
        }
    }

    private func udpReceiveLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            var senderAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &senderAddr) { ptr -> ssize_t in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &addrLen)
                }
            }
            guard n > 0 else { continue }
            let data = Data(buffer[0..<n])
            guard let pkt = OuterPacket.decode(data) else { continue }

            switch pkt.type {
            case .relayUDPBind:
                handleUDPBind(payload: pkt.payload, senderAddr: senderAddr)
            case .relayForwardUDP:
                handleUDPForward(payload: pkt.payload)
            default:
                break
            }
        }
    }

    private func handleUDPBind(payload: Data, senderAddr: sockaddr_in) {
        guard payload.count >= 3 else { return }
        let s = payload.startIndex
        let codeLen = Int(payload[s])
        guard payload.count >= 2 + codeLen else { return }
        let codeData = payload.subdata(in: (s + 1)..<(s + 1 + codeLen))
        guard let roomCode = String(data: codeData, encoding: .utf8) else { return }
        let roleByte = payload[s + 1 + codeLen]
        let role: RelayRole = (roleByte == 0x01) ? .host : .client

        let (ip, portNum) = extractIPAndPort(senderAddr)
        let endpoint = UDPEndpoint(addr: senderAddr, host: ip, port: portNum, updatedAt: Date())

        var notifyHost: (TCPPeer, String, UInt16)?
        var notifyClient: (TCPPeer, String, UInt16)?

        lock.withLock {
            let room = rooms[roomCode] ?? {
                let r = Room(code: roomCode)
                rooms[roomCode] = r
                return r
            }()

            if role == .host {
                room.hostUDP = endpoint
                if let clientTCP = room.clientTCP {
                    notifyClient = (clientTCP, ip, portNum)
                }
                if let hostTCP = room.hostTCP, let cUDP = room.clientUDP {
                    notifyHost = (hostTCP, cUDP.host, cUDP.port)
                }
            } else {
                room.clientUDP = endpoint
                if let hostTCP = room.hostTCP {
                    notifyHost = (hostTCP, ip, portNum)
                }
                if let clientTCP = room.clientTCP, let hUDP = room.hostUDP {
                    notifyClient = (clientTCP, hUDP.host, hUDP.port)
                }
            }
        }

        // Notify both peers of each other's public UDP endpoints to trigger direct UDP hole punching
        if let (peer, host, p) = notifyHost {
            sendRelayControl(.peerEndpoint(host: host, udpPort: p), to: peer)
        }
        if let (peer, host, p) = notifyClient {
            sendRelayControl(.peerEndpoint(host: host, udpPort: p), to: peer)
        }
    }

    private func handleUDPForward(payload: Data) {
        guard payload.count >= 3 else { return }
        let s = payload.startIndex
        let codeLen = Int(payload[s])
        guard payload.count > 2 + codeLen else { return }
        let codeData = payload.subdata(in: (s + 1)..<(s + 1 + codeLen))
        guard let roomCode = String(data: codeData, encoding: .utf8) else { return }
        let roleByte = payload[s + 1 + codeLen]
        let innerBytes = payload.subdata(in: (s + 2 + codeLen)..<payload.endIndex)

        let targetAddr: sockaddr_in? = lock.withLock {
            guard let room = rooms[roomCode] else { return nil }
            return (roleByte == 0x01) ? room.clientUDP?.addr : room.hostUDP?.addr
        }
        guard var dest = targetAddr else { return }

        let forwarded = OuterPacket(type: .relayForwardUDP, payload: innerBytes).encode()
        forwarded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &dest) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    _ = Darwin.sendto(udpSocketFD, base, forwarded.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func tcpAcceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(listenFD, saPtr, &len)
                }
            }
            guard clientFD >= 0 else { continue }

            var noDelay: Int32 = 1
            setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.handleTCPClient(fd: clientFD)
            }
        }
    }

    private func handleTCPClient(fd: Int32) {
        let deframer = TCPPacketDeframer()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var registeredRoomCode: String?
        var registeredRole: RelayRole?

        defer {
            Darwin.close(fd)
            if let code = registeredRoomCode, let role = registeredRole {
                cleanupTCPPeer(roomCode: code, role: role, fd: fd)
            }
        }

        while true {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { break }
            let packets = deframer.append(Data(buffer[0..<n]))
            for pkt in packets {
                if pkt.type == .relayControl {
                    if let msg = try? JSONDecoder().decode(RelayControlMessage.self, from: pkt.payload),
                       case let .register(role, roomCode, deviceName) = msg {
                        registeredRoomCode = roomCode
                        registeredRole = role
                        registerTCPPeer(fd: fd, role: role, roomCode: roomCode, deviceName: deviceName)
                    }
                } else if let code = registeredRoomCode, let role = registeredRole {
                    // Blindly forward E2EE handshake/control/media packets to opposite peer
                    let peer: TCPPeer? = lock.withLock {
                        guard let room = rooms[code] else { return nil }
                        return (role == .host) ? room.clientTCP : room.hostTCP
                    }
                    peer?.send(pkt)
                }
            }
        }
    }

    private func registerTCPPeer(fd: Int32, role: RelayRole, roomCode: String, deviceName: String) {
        let peer = TCPPeer(fd: fd, role: role, deviceName: deviceName)
        var otherPeer: TCPPeer?
        var otherUDP: UDPEndpoint?
        var selfUDP: UDPEndpoint?

        lock.withLock {
            let room = rooms[roomCode] ?? {
                let r = Room(code: roomCode)
                rooms[roomCode] = r
                return r
            }()
            if role == .host {
                room.hostTCP = peer
                otherPeer = room.clientTCP
                otherUDP = room.clientUDP
                selfUDP = room.hostUDP
            } else {
                room.clientTCP = peer
                otherPeer = room.hostTCP
                otherUDP = room.hostUDP
                selfUDP = room.clientUDP
            }
        }

        log("[\(roomCode)] \(role.rawValue.uppercased()) 등록됨: \(deviceName)")
        sendRelayControl(.registered(roomCode: roomCode, peerOnline: otherPeer != nil), to: peer)
        if let otherPeer {
            sendRelayControl(.peerJoined(role: role, deviceName: deviceName), to: otherPeer)
            if let otherUDP {
                sendRelayControl(.peerEndpoint(host: otherUDP.host, udpPort: otherUDP.port), to: peer)
            }
            if let selfUDP {
                sendRelayControl(.peerEndpoint(host: selfUDP.host, udpPort: selfUDP.port), to: otherPeer)
            }
        }
    }

    private func cleanupTCPPeer(roomCode: String, role: RelayRole, fd: Int32) {
        var remaining: TCPPeer?
        lock.withLock {
            guard let room = rooms[roomCode] else { return }
            if role == .host, room.hostTCP?.fd == fd {
                room.hostTCP = nil
                room.hostUDP = nil
                remaining = room.clientTCP
            } else if role == .client, room.clientTCP?.fd == fd {
                room.clientTCP = nil
                room.clientUDP = nil
                remaining = room.hostTCP
            }
            if room.hostTCP == nil && room.clientTCP == nil {
                rooms.removeValue(forKey: roomCode)
            }
        }
        log("[\(roomCode)] \(role.rawValue.uppercased()) 연결 종료")
        if let remaining {
            sendRelayControl(.peerDisconnected, to: remaining)
        }
    }

    private func sendRelayControl(_ msg: RelayControlMessage, to peer: TCPPeer) {
        if let data = try? JSONEncoder().encode(msg) {
            peer.send(OuterPacket(type: .relayControl, payload: data))
        }
    }

    private func makeSockAddrIn(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        return addr
    }

    private func extractIPAndPort(_ addr: sockaddr_in) -> (String, UInt16) {
        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sinAddr = addr.sin_addr
        inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
        return (String(cString: ipBuf), UInt16(bigEndian: addr.sin_port))
    }

    private func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        print("[\(ts)] \(msg)")
        fflush(stdout)
    }
}

// MARK: - CLI Entrypoint

var chosenPort: UInt16 = BeamWire.defaultRelayPort
if let envPort = ProcessInfo.processInfo.environment["BEAM_RELAY_PORT"], let parsed = UInt16(envPort) {
    chosenPort = parsed
}
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--port"), idx + 1 < args.count, let parsed = UInt16(args[idx + 1]) {
    chosenPort = parsed
}

let server = BeamRelayServer(port: chosenPort)
server.run()
