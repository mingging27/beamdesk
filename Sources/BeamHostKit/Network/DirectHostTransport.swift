import Foundation
import Network
import BeamCore

/// Reads the Mac's current Wi-Fi network signature (interface + default gateway IP + router ARP MAC)
/// without needing macOS Location Services permission.
public enum WiFiSignatureReader {
    public static func currentWiFiSignature(addresses: [NetworkAddressInfo] = NetworkDiscovery.localAddresses()) -> WiFiNetworkSignature? {
        guard let routeOut = runCommand("/sbin/route", arguments: ["-n", "get", "default"]) else {
            return nil
        }

        var gatewayIP: String?
        var interfaceName: String?
        for line in routeOut.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") {
                gatewayIP = trimmed.replacingOccurrences(of: "gateway:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("interface:") {
                interfaceName = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }

        guard let gw = gatewayIP, !gw.isEmpty,
              let iface = interfaceName, !iface.isEmpty else {
            return nil
        }

        // Only treat non-utun / non-Tailscale LAN interfaces (e.g. en0 Wi-Fi) as Wi-Fi signature
        let isLAN = addresses.contains { $0.interfaceName == iface && $0.kind == .lan }
        guard isLAN else { return nil }

        let gatewayMAC = lookupARPMAC(for: gw)
        return WiFiNetworkSignature(interfaceName: iface, gatewayIP: gw, gatewayMAC: gatewayMAC, ssid: nil)
    }

    private static func lookupARPMAC(for ip: String) -> String? {
        guard let out = runCommand("/usr/sbin/arp", arguments: ["-n", ip]) else { return nil }
        // Example: "? (192.168.35.1) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]"
        let tokens = out.split(separator: " ")
        if let atIdx = tokens.firstIndex(of: "at"), atIdx + 1 < tokens.count {
            let mac = String(tokens[atIdx + 1]).lowercased()
            if mac != "(incomplete)" && mac.contains(":") {
                return mac
            }
        }
        return nil
    }

    private static func runCommand(_ path: String, arguments: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

/// Separated macOS `Network.framework` host transport binding ONLY to allowed local addresses
/// (Tailscale + optional Home Wi-Fi) and verifying local destination IP on every connection.
public final class DirectHostTransport: HostTransportLayer, @unchecked Sendable {
    private let netQueue = DispatchQueue(label: "com.beamdesk.host.transport", qos: .userInteractive)
    private let lock = NSLock()

    private struct Listeners {
        let tcp: NWListener
        let udp: NWListener

        func start(on queue: DispatchQueue) {
            tcp.start(queue: queue)
            udp.start(queue: queue)
        }

        func cancel() {
            tcp.cancel()
            udp.cancel()
        }
    }

    /// By the local address they serve. `port` is set while the transport is started.
    private var listeners: [String: Listeners] = [:]
    private var port: NWEndpoint.Port?
    private var tcpConnections: [ObjectIdentifier: NWConnection] = [:]
    private var tcpDeframers: [ObjectIdentifier: TCPPacketDeframer] = [:]
    private var authenticatedTCPConnIDs: Set<ObjectIdentifier> = []
    private var udpConnections: [ObjectIdentifier: NWConnection] = [:]
    private let udpReaper = UDPConnectionReaper(idleTimeoutSeconds: 10.0)
    private var allowedByLocalIP: [String: TransportPathKind] = [:]

    public var onControlConnected: (@Sendable (ObjectIdentifier, TransportPathKind, String) -> Void)?
    public var onPreAuthBytesReceived: (@Sendable (ObjectIdentifier, Int) -> Bool)?
    public var onControlPacket: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)?
    public var onControlDisconnected: (@Sendable (ObjectIdentifier, String) -> Void)?
    public var onUDPDatagram: (@Sendable (OuterPacket, TransportPathKind, ObjectIdentifier) -> Void)?
    public var onProtocolVersionMismatch: (@Sendable (_ receivedVersion: UInt8, _ connectionID: ObjectIdentifier?) -> Void)?
    public var onLog: (@Sendable (String, BeamLogLevel) -> Void)?

    public init() {}

    public func start(port: UInt16, bindAddresses: [(ip: String, pathKind: TransportPathKind)]) throws {
        stop()

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "BeamHost.Transport", code: -1, userInfo: [NSLocalizedDescriptionKey: "잘못된 포트 번호: \(port)"])
        }
        guard !bindAddresses.isEmpty else {
            throw NSError(
                domain: "BeamHost.Transport",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "허용된 수신 주소가 없습니다. Tailscale을 켜거나 집 Wi-Fi 접속을 허용하세요."]
            )
        }

        applyAllowedBindAddresses(bindAddresses)
        do {
            let created = try ListenerStartTransaction.bindAll(
                bindAddresses.map(\.ip),
                create: { ip in (ip, try self.makeListeners(on: ip, port: nwPort)) },
                cancel: { $0.1.cancel() }
            )
            lock.withLock {
                self.port = nwPort
                listeners = Dictionary(uniqueKeysWithValues: created)
            }
            created.forEach { $0.1.start(on: netQueue) }
        } catch {
            lock.withLock { allowedByLocalIP.removeAll() }
            throw error
        }

        onLog?("접속을 받는 주소 (포트 \(port)): \(Self.summary(of: bindAddresses))", .info)
    }

    public func updateBindAddresses(_ addresses: [(ip: String, pathKind: TransportPathKind)]) {
        guard let port = lock.withLock({ self.port }) else { return }
        let (changes, isNews) = lock.withLock {
            (
                HostBindPolicy.listenerChanges(open: Set(listeners.keys), wanted: addresses),
                Set(allowedByLocalIP.keys) != Set(addresses.map(\.ip))
            )
        }
        applyAllowedBindAddresses(addresses)
        for ip in changes.toClose {
            lock.withLock { listeners.removeValue(forKey: ip) }?.cancel()
        }
        for address in changes.toOpen {
            // A failure is retried with the next call, a few seconds later.
            guard let opened = try? makeListeners(on: address.ip, port: port) else { continue }
            lock.withLock { listeners[address.ip] = opened }
            opened.start(on: netQueue)
        }
        if isNews {
            onLog?("맥의 주소가 바뀌어 접속을 받는 주소도 바꿈: \(addresses.isEmpty ? "없음" : Self.summary(of: addresses))", .info)
        }
    }

    private static func summary(of addresses: [(ip: String, pathKind: TransportPathKind)]) -> String {
        addresses.map { "\($0.pathKind.rawValue)(\($0.ip))" }.joined(separator: ", ")
    }

    private func makeListeners(on ip: String, port: NWEndpoint.Port) throws -> Listeners {
        let localEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: port)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let tcpParams = NWParameters(tls: nil, tcp: tcpOptions)
        tcpParams.allowLocalEndpointReuse = true
        tcpParams.requiredLocalEndpoint = localEndpoint
        let tcp = try NWListener(using: tcpParams)

        let udpParams = NWParameters.udp
        udpParams.allowLocalEndpointReuse = true
        udpParams.requiredLocalEndpoint = localEndpoint
        let udp: NWListener
        do {
            udp = try NWListener(using: udpParams)
        } catch {
            tcp.cancel()
            throw error
        }

        tcp.newConnectionHandler = { [weak self] conn in self?.handleIncomingTCP(conn, boundIP: ip) }
        udp.newConnectionHandler = { [weak self] conn in self?.handleIncomingUDP(conn, boundIP: ip) }
        for listener in [tcp, udp] {
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard case let .failed(error) = state, let self, let listener else { return }
                self.onLog?("수신 중단됨 (\(ip)): \(error.localizedDescription)", .warn)
                self.dropListeners(on: ip, containing: listener)
            }
        }
        return Listeners(tcp: tcp, udp: udp)
    }

    /// Forgets listeners that died by themselves, so that the next `updateBindAddresses` opens them again.
    private func dropListeners(on ip: String, containing listener: NWListener) {
        let dropped = lock.withLock { () -> Listeners? in
            guard let current = listeners[ip], current.tcp === listener || current.udp === listener else { return nil }
            return listeners.removeValue(forKey: ip)
        }
        dropped?.cancel()
    }

    public func stop() {
        let (open, udpConns) = lock.withLock { () -> ([Listeners], [NWConnection]) in
            defer {
                port = nil
                listeners.removeAll()
                udpConnections.removeAll()
                allowedByLocalIP.removeAll()
            }
            return (Array(listeners.values), Array(udpConnections.values))
        }
        open.forEach { $0.cancel() }
        disconnectControl(connectionID: nil)
        udpConns.forEach { $0.cancel() }
        udpReaper.reset()
    }

    public func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier?) {
        sendControl(packet, to: connectionID, completion: nil)
    }

    public func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier?, completion: (@Sendable () -> Void)?) {
        let conn: NWConnection? = lock.withLock {
            if let id = connectionID { return tcpConnections[id] }
            return tcpConnections.values.first
        }
        guard let conn else {
            completion?()
            return
        }
        if let completion {
            conn.send(content: packet.encodeTCPFramed(), completion: .contentProcessed { _ in
                completion()
            })
        } else {
            conn.send(content: packet.encodeTCPFramed(), completion: .idempotent)
        }
    }

    public func sendUDP(_ packet: OuterPacket, to udpConnectionID: ObjectIdentifier?) {
        let conn: NWConnection? = lock.withLock {
            if let id = udpConnectionID { return udpConnections[id] }
            return nil
        }
        conn?.send(content: packet.encode(), completion: .idempotent)
    }

    public func markUDPValidPacket(connectionID: ObjectIdentifier) {
        udpReaper.markValidPacket(id: connectionID)
    }

    public func sweepStaleUDPConnections(activeConnectionID: ObjectIdentifier?) {
        let staleIDs = udpReaper.drainStaleConnections(activeUDPConnectionID: activeConnectionID)
        guard !staleIDs.isEmpty else { return }
        let staleConns: [NWConnection] = lock.withLock {
            staleIDs.compactMap { udpConnections.removeValue(forKey: $0) }
        }
        staleConns.forEach { $0.cancel() }
    }

    public func markControlAuthenticated(connectionID: ObjectIdentifier) {
        lock.withLock {
            _ = authenticatedTCPConnIDs.insert(connectionID)
        }
    }

    public func disconnectControl(connectionID: ObjectIdentifier?) {
        let closed: [(id: ObjectIdentifier, conn: NWConnection)] = lock.withLock {
            let ids = connectionID.map { [$0] } ?? Array(tcpConnections.keys)
            return ids.compactMap { id in
                tcpDeframers.removeValue(forKey: id)
                authenticatedTCPConnIDs.remove(id)
                return tcpConnections.removeValue(forKey: id).map { (id, $0) }
            }
        }
        for entry in closed {
            entry.conn.cancel()
            onControlDisconnected?(entry.id, "맥에서 연결을 닫았습니다.")
        }
    }

    public func classifyAllowedBoundLocalIP(_ localIP: String) -> TransportPathKind? {
        let normalized = HostBindPolicy.stripInterfaceZone(localIP)
        return lock.withLock { allowedByLocalIP[normalized] }
    }

    internal func applyAllowedBindAddresses(_ bindAddresses: [(ip: String, pathKind: TransportPathKind)]) {
        lock.withLock {
            allowedByLocalIP = Dictionary(uniqueKeysWithValues: bindAddresses.map { ($0.ip, $0.pathKind) })
        }
    }

    // MARK: - Incoming Connections with Local Destination Address Verification

    private func handleIncomingTCP(_ conn: NWConnection, boundIP: String) {
        let connID = ObjectIdentifier(conn)
        let remoteDesc: String = {
            if case let .hostPort(host, _) = conn.endpoint {
                return HostBindPolicy.stripInterfaceZone("\(host)")
            }
            return HostBindPolicy.extractRemoteIP(from: "\(conn.endpoint)")
        }()

        lock.withLock {
            tcpConnections[connID] = conn
            tcpDeframers[connID] = TCPPacketDeframer()
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // Verify the Mac's actual local destination IP against allowed bind policy
                let actualLocalIP = self.extractLocalIP(from: conn) ?? boundIP
                let verifiedKind = self.classifyAllowedBoundLocalIP(actualLocalIP)
                guard let pathKind = verifiedKind else {
                    self.onLog?("허용되지 않은 로컬 주소(\(actualLocalIP))로 들어온 TCP 접속 차단", .warn)
                    self.disconnectControl(connectionID: connID)
                    return
                }
                self.onLog?("TCP 접속 수립 [\(pathKind.rawValue) · 수신 \(actualLocalIP)]", .info)
                self.onControlConnected?(connID, pathKind, remoteDesc)
                self.receiveTCPLoop(conn, connID: connID, pathKind: pathKind, remoteKey: remoteDesc)

            case let .failed(err):
                self.cleanupTCP(connID: connID, reason: "TCP 오류: \(err.localizedDescription)")
            case .cancelled:
                self.cleanupTCP(connID: connID, reason: "연결이 종료되었습니다.")
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    private func receiveTCPLoop(_ conn: NWConnection, connID: ObjectIdentifier, pathKind: TransportPathKind, remoteKey: String) {
        let isAuthedNow = lock.withLock { authenticatedTCPConnIDs.contains(connID) }
        let readLimit = isAuthedNow ? 65_536 : (BeamWire.maxPreAuthTCPBytes + 1)
        conn.receive(minimumIncompleteLength: 1, maximumLength: readLimit) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let isAuthed = self.lock.withLock { self.authenticatedTCPConnIDs.contains(connID) }
                if !isAuthed {
                    let allowed = self.onPreAuthBytesReceived?(connID, data.count) ?? (data.count <= BeamWire.maxPreAuthTCPBytes)
                    if !allowed {
                        self.onLog?("인증 전 수신 한도(4KB) 초과 연결 차단", .warn)
                        self.disconnectControl(connectionID: connID)
                        return
                    }
                }
                let maxFrameLen = isAuthed ? BeamWire.maxTCPFrameSize : BeamWire.maxPreAuthTCPBytes
                let result = self.lock.withLock {
                    self.tcpDeframers[connID]?.appendChecked(data, maxFrameLength: maxFrameLen)
                        ?? (packets: [], exceededLimit: false, versionMismatch: nil)
                }
                if let mismatch = result.versionMismatch {
                    self.onLog?("\(BeamWire.versionMismatchUserMessage) (수신 v\(mismatch.received) / 호스트 v\(mismatch.expected))", .error)
                    self.onProtocolVersionMismatch?(mismatch.received, connID)
                    // Reply using the peer's wire version so older clients can also decode and display the mismatch banner.
                    let notice = OuterPacket(type: .authError, payload: Data(BeamWire.versionMismatchUserMessage.utf8))
                        .encodeTCPFramed(protocolVersion: mismatch.received)
                    conn.send(content: notice, completion: .contentProcessed { [weak self] _ in
                        self?.disconnectControl(connectionID: connID)
                    })
                    return
                }
                if result.exceededLimit {
                    self.onLog?(isAuthed ? "비정상 크기 제어 프레임 차단" : "인증 전 프레임 크기(4KB) 초과 연결 차단", .warn)
                    self.disconnectControl(connectionID: connID)
                    return
                }
                for pkt in result.packets {
                    self.onControlPacket?(pkt, pathKind, remoteKey, connID)
                }
            }
            if isComplete || error != nil {
                self.cleanupTCP(connID: connID, reason: "클라이언트 TCP 연결이 종료되었습니다.")
                return
            }
            self.receiveTCPLoop(conn, connID: connID, pathKind: pathKind, remoteKey: remoteKey)
        }
    }

    private func cleanupTCP(connID: ObjectIdentifier, reason: String) {
        let existed: Bool = lock.withLock {
            let had = tcpConnections.removeValue(forKey: connID) != nil
            tcpDeframers.removeValue(forKey: connID)
            authenticatedTCPConnIDs.remove(connID)
            return had
        }
        if existed {
            onControlDisconnected?(connID, reason)
        }
    }

    private func handleIncomingUDP(_ conn: NWConnection, boundIP: String) {
        let udpID = ObjectIdentifier(conn)
        lock.withLock {
            udpConnections[udpID] = conn
        }
        udpReaper.register(id: udpID)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let actualLocalIP = self.extractLocalIP(from: conn) ?? boundIP
                let verifiedKind = self.classifyAllowedBoundLocalIP(actualLocalIP)
                guard let pathKind = verifiedKind else {
                    self.onLog?("허용되지 않은 로컬 주소(\(actualLocalIP))로 들어온 UDP 패킷 차단", .warn)
                    conn.cancel()
                    self.lock.withLock { _ = self.udpConnections.removeValue(forKey: udpID) }
                    self.udpReaper.remove(id: udpID)
                    return
                }
                self.receiveUDPLoop(conn, udpID: udpID, pathKind: pathKind)
            case .failed, .cancelled:
                self.lock.withLock { _ = self.udpConnections.removeValue(forKey: udpID) }
                self.udpReaper.remove(id: udpID)
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    private func receiveUDPLoop(_ conn: NWConnection, udpID: ObjectIdentifier, pathKind: TransportPathKind) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            // Anyone can send a datagram, so one from another app version is dropped silently.
            // A real mismatch is reported once, on the TCP connection.
            if let data, let pkt = OuterPacket.decode(data) {
                self.onUDPDatagram?(pkt, pathKind, udpID)
            }
            if error == nil {
                self.receiveUDPLoop(conn, udpID: udpID, pathKind: pathKind)
            } else {
                self.lock.withLock { _ = self.udpConnections.removeValue(forKey: udpID) }
                self.udpReaper.remove(id: udpID)
            }
        }
    }

    private func extractLocalIP(from conn: NWConnection) -> String? {
        guard let local = conn.currentPath?.localEndpoint else { return nil }
        if case let .hostPort(host, _) = local {
            return HostBindPolicy.stripInterfaceZone("\(host)")
        }
        return nil
    }
}
