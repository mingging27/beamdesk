import Foundation
@testable import BeamCore
@testable import BeamHostKit

/// Connects a real `ClientConnection` to a real `HostServer` in memory: packets take `delay` seconds each way, and the
/// network can stall, disappear, or have addresses where nobody answers.
final class LoopbackNetwork: @unchecked Sendable {
    /// Something on the way. Every direction keeps its order, like TCP and, almost always, UDP do.
    private struct InFlight {
        let dueAt: TimeInterval
        let deliver: () -> Void
    }

    final class Socket {}

    let client = LoopbackClientTransport()
    let host = LoopbackHostTransport()

    private let queue = DispatchQueue(label: "test.loopback")
    private let lock = NSLock()
    private let pump: DispatchSourceTimer
    private var lanes: [[InFlight]] = [[], [], [], []]
    private var delay: TimeInterval = 0.005
    private var stalledUntil: TimeInterval = 0
    private var isCut = false
    private var isUplinkCut = false
    private var downlinkPacketsToLose = 0
    private var uplinkPacketsToLose = 0
    private var laneToTakeOneFrom: Lane?
    private var tcpHeldUntil: TimeInterval = 0
    private var uplinkPacketsPerSecond: Double?
    private var uplinkFreeAt: TimeInterval = 0
    private var reachable: [String: TransportPathKind] = [:]
    private var refusing: Set<String> = []

    enum Lane: Int { case tcpUp, tcpDown, udpUp, udpDown }

    init(reachable: [String: TransportPathKind]) {
        self.reachable = reachable
        pump = DispatchSource.makeTimerSource(queue: queue)
        client.network = self
        host.network = self
        pump.schedule(deadline: .now(), repeating: 0.001, leeway: .microseconds(100))
        pump.setEventHandler { [weak self] in self?.deliverDue() }
        pump.resume()
    }

    deinit { pump.cancel() }

    // MARK: - Controls

    func setDelay(_ seconds: TimeInterval) { lock.withLock { delay = seconds } }

    /// Holds everything back, then delivers it at once, as measured on a phone hotspot.
    func stall(for seconds: TimeInterval) { lock.withLock { stalledUntil = Self.now + seconds } }

    /// `true`: every packet disappears and neither side is told.
    func setCut(_ cut: Bool) {
        lock.withLock {
            isCut = cut
            if cut { lanes = [[], [], [], []] }
        }
    }

    /// The Mac hears nothing from the iPad, but not the other way round.
    func setUplinkCut(_ cut: Bool) { lock.withLock { isUplinkCut = cut } }

    /// Only so many packets a second get to the Mac. The others wait in one line, as behind a phone with a weak signal.
    func narrowUplink(toPacketsPerSecond rate: Double?) { lock.withLock { uplinkPacketsPerSecond = rate } }

    /// The next UDP packets to the iPad disappear.
    func loseDownlink(packets: Int) { lock.withLock { downlinkPacketsToLose = packets } }

    /// The next UDP packets to the Mac disappear.
    func loseUplink(packets: Int) { lock.withLock { uplinkPacketsToLose = packets } }

    /// Somebody on the way removes the next thing from `lane`. Over TCP that never happens by accident.
    func takeOut(oneFrom lane: Lane) { lock.withLock { laneToTakeOneFrom = lane } }

    /// What TCP does after losing a packet: nothing that was sent later arrives before that one.
    func holdTCP(for seconds: TimeInterval) { lock.withLock { tcpHeldUntil = Self.now + seconds } }

    /// Existing connections never deliver anything again, and nobody is told.
    func dropConnections() {
        client.forgetConnections()
        host.stopDelivering()
    }

    func setReachable(_ addresses: [String: TransportPathKind]) { lock.withLock { reachable = addresses } }
    func setRefusing(_ addresses: Set<String>) { lock.withLock { refusing = addresses } }

    func pathKind(of address: String) -> TransportPathKind? { lock.withLock { reachable[address] } }
    func isRefusing(_ address: String) -> Bool { lock.withLock { refusing.contains(address) } }

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - Transport

    func send(_ lane: Lane, _ deliver: @escaping () -> Void) {
        lock.withLock {
            guard !isCut, !(isUplinkCut && (lane == .tcpUp || lane == .udpUp)) else { return }
            if lane == .udpDown, downlinkPacketsToLose > 0 {
                downlinkPacketsToLose -= 1
                return
            }
            if lane == .udpUp, uplinkPacketsToLose > 0 {
                uplinkPacketsToLose -= 1
                return
            }
            if lane == laneToTakeOneFrom {
                laneToTakeOneFrom = nil
                return
            }
            var leavesAt = Self.now
            if let rate = uplinkPacketsPerSecond, lane == .tcpUp || lane == .udpUp {
                uplinkFreeAt = max(uplinkFreeAt, leavesAt) + 1 / rate
                leavesAt = uplinkFreeAt
            }
            lanes[lane.rawValue].append(InFlight(dueAt: leavesAt + delay, deliver: deliver))
        }
    }

    private func deliverDue() {
        let due: [InFlight] = lock.withLock {
            let now = Self.now
            guard now >= stalledUntil else { return [] }
            var out: [InFlight] = []
            for index in lanes.indices where now >= tcpHeldUntil || ![Lane.tcpUp, .tcpDown].map(\.rawValue).contains(index) {
                let count = lanes[index].prefix { $0.dueAt <= now }.count
                out += lanes[index].prefix(count)
                lanes[index].removeFirst(count)
            }
            return out
        }
        due.forEach { $0.deliver() }
    }
}

final class LoopbackClientTransport: ClientTransportLayer, @unchecked Sendable {
    weak var network: LoopbackNetwork?
    var onEvent: (@Sendable (ClientLinkID, ClientTransportEvent) -> Void)?
    var onUDPDatagram: (@Sendable (OuterPacket) -> Void)?
    var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)?

    private let lock = NSLock()
    private var link: ClientLinkID = 0
    private var tcp: LoopbackNetwork.Socket?
    private var udp: (socket: LoopbackNetwork.Socket, kind: TransportPathKind)?
    private var _opened: [String] = []

    /// Every address the iPad tried, in order.
    var openedAddresses: [String] { lock.withLock { _opened } }

    func connect(link: ClientLinkID, address: String, port: UInt16) {
        disconnect()
        let socket = LoopbackNetwork.Socket()
        lock.withLock {
            self.link = link
            tcp = socket
            _opened.append(address)
        }
        guard let network else { return }
        if network.isRefusing(address) {
            onEvent?(link, .tcpClosed(reason: "거절"))
            return
        }
        guard let kind = network.pathKind(of: address) else { return }
        network.send(.tcpUp) { [weak self, weak network] in
            network?.host.accept(socket, from: address, kind: kind)
            network?.send(.tcpDown) {
                guard let self, self.isCurrent(socket) else { return }
                self.onEvent?(link, .tcpReady)
            }
        }
    }

    func startUDP(address: String, port: UInt16) {
        guard let kind = network?.pathKind(of: address) else { return }
        lock.withLock { udp = (LoopbackNetwork.Socket(), kind) }
    }

    func disconnect() {
        let socket = lock.withLock { () -> LoopbackNetwork.Socket? in
            defer { tcp = nil; udp = nil }
            return tcp
        }
        guard let socket, let network else { return }
        network.send(.tcpUp) { [weak network] in network?.host.peerClosed(socket) }
    }

    func sendTCP(_ packet: OuterPacket) {
        guard let network, let socket = lock.withLock({ tcp }) else { return }
        network.send(.tcpUp) { [weak network] in network?.host.receivedTCP(packet, on: socket) }
    }

    func sendUDP(_ packet: OuterPacket) {
        guard let network, let udp = lock.withLock({ udp }) else { return }
        network.send(.udpUp) { [weak network] in network?.host.receivedUDP(packet, on: udp.socket, kind: udp.kind) }
    }

    fileprivate func forgetConnections() { lock.withLock { tcp = nil; udp = nil } }

    fileprivate func isCurrent(_ socket: LoopbackNetwork.Socket) -> Bool { lock.withLock { tcp === socket } }

    fileprivate func receivedTCP(_ packet: OuterPacket, on socket: LoopbackNetwork.Socket) {
        guard isCurrent(socket) else { return }
        onEvent?(lock.withLock { link }, .tcpPacket(packet))
    }

    fileprivate func receivedUDP(_ packet: OuterPacket, on socket: LoopbackNetwork.Socket) {
        guard lock.withLock({ udp?.socket === socket }) else { return }
        onUDPDatagram?(packet)
    }

    fileprivate func hostClosed(_ socket: LoopbackNetwork.Socket) {
        let link: ClientLinkID? = lock.withLock {
            guard tcp === socket else { return nil }
            tcp = nil
            udp = nil
            return self.link
        }
        if let link { onEvent?(link, .tcpClosed(reason: "맥이 연결을 닫음")) }
    }
}

final class LoopbackHostTransport: HostTransportLayer, @unchecked Sendable {
    static let iPadAddress = "192.168.35.40"

    weak var network: LoopbackNetwork?
    var onControlConnected: (@Sendable (ObjectIdentifier, String) -> Void)?
    var onPreAuthBytesReceived: (@Sendable (ObjectIdentifier, Int) -> Bool)?
    var onControlPacket: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)?
    var onControlDisconnected: (@Sendable (ObjectIdentifier, String) -> Void)?
    var onUDPDatagram: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)?
    var onProtocolVersionMismatch: (@Sendable () -> Void)?
    var onLog: (@Sendable (String, BeamLogLevel) -> Void)?

    private let lock = NSLock()
    private var tcp: [ObjectIdentifier: (socket: LoopbackNetwork.Socket, kind: TransportPathKind)] = [:]
    /// Keeps every UDP socket alive so an `ObjectIdentifier` is never reused.
    private var udp: [ObjectIdentifier: LoopbackNetwork.Socket] = [:]
    /// Connections that lead nowhere, although this side still believes in them.
    private var dead: Set<ObjectIdentifier> = []

    var openConnections: Int { lock.withLock { tcp.count } }

    func start(port: UInt16, bindAddresses: [(ip: String, pathKind: TransportPathKind)]) throws {
        updateBindAddresses(bindAddresses)
    }

    func updateBindAddresses(_ addresses: [(ip: String, pathKind: TransportPathKind)]) {
        network?.setReachable(Dictionary(uniqueKeysWithValues: addresses.map { ($0.ip, $0.pathKind) }))
        network?.setRefusing([])
    }

    func stop() {
        network?.setRefusing([LoopbackRig.homeAddress, LoopbackRig.tailscaleAddress])
        lock.withLock { Array(tcp.keys) }.forEach { disconnectControl(connectionID: $0) }
    }

    func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier, completion: (@Sendable () -> Void)?) {
        defer { completion?() }
        guard let network, let socket = lock.withLock({ dead.contains(connectionID) ? nil : tcp[connectionID]?.socket }) else { return }
        network.send(.tcpDown) { [weak network] in network?.client.receivedTCP(packet, on: socket) }
    }

    func sendUDP(_ packet: OuterPacket, to connectionID: ObjectIdentifier) {
        guard let network, let socket = lock.withLock({ dead.contains(connectionID) ? nil : udp[connectionID] }) else { return }
        network.send(.udpDown) { [weak network] in network?.client.receivedUDP(packet, on: socket) }
    }

    func markControlAuthenticated(connectionID: ObjectIdentifier) {}
    func markUDPValidPacket(connectionID: ObjectIdentifier) {}
    func sweepStaleUDPConnections(activeConnectionID: ObjectIdentifier?) {}

    func disconnectControl(connectionID: ObjectIdentifier) {
        guard let socket = lock.withLock({ tcp.removeValue(forKey: connectionID)?.socket }) else { return }
        network?.send(.tcpDown) { [weak network] in network?.client.hostClosed(socket) }
        onControlDisconnected?(connectionID, "맥에서 연결을 닫았습니다.")
    }

    fileprivate func stopDelivering() {
        lock.withLock { dead.formUnion(Array(tcp.keys) + Array(udp.keys)) }
    }

    fileprivate func accept(_ socket: LoopbackNetwork.Socket, from address: String, kind: TransportPathKind) {
        lock.withLock { tcp[ObjectIdentifier(socket)] = (socket, kind) }
        onControlConnected?(ObjectIdentifier(socket), Self.iPadAddress)
    }

    fileprivate func receivedTCP(_ packet: OuterPacket, on socket: LoopbackNetwork.Socket) {
        let id = ObjectIdentifier(socket)
        guard let kind = lock.withLock({ tcp[id]?.kind }) else { return }
        guard onPreAuthBytesReceived?(id, packet.encodedSize) ?? true else {
            disconnectControl(connectionID: id)
            return
        }
        onControlPacket?(packet, kind, Self.iPadAddress, id)
    }

    fileprivate func receivedUDP(_ packet: OuterPacket, on socket: LoopbackNetwork.Socket, kind: TransportPathKind) {
        lock.withLock { udp[ObjectIdentifier(socket)] = socket }
        onUDPDatagram?(packet, kind, Self.iPadAddress, ObjectIdentifier(socket))
    }

    fileprivate func peerClosed(_ socket: LoopbackNetwork.Socket) {
        guard lock.withLock({ tcp.removeValue(forKey: ObjectIdentifier(socket)) }) != nil else { return }
        onControlDisconnected?(ObjectIdentifier(socket), "클라이언트 TCP 연결이 종료되었습니다.")
    }
}
