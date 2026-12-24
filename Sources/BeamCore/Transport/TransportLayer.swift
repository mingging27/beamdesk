import Foundation

/// Strictly enforces UDP-only video streaming:
/// - Video streaming cannot start until encrypted UDP path probe is verified.
/// - Never falls back to sending video over TCP.
public final class HostStreamGate: @unchecked Sendable {
    private enum State {
        case idle
        case awaitingUDP
        case streaming
    }

    private let lock = NSLock()
    private var state: State = .idle

    public init() {}

    public var canSendVideoOverUDP: Bool {
        lock.withLock { state == .streaming }
    }

    public func markAuthenticatedAwaitingUDP() {
        lock.withLock { state = .awaitingUDP }
    }

    /// Call after a `.udpPathProbe` could be decrypted with the active session.
    /// Returns `true` only the first time after a login, which is when the capture has to start.
    @discardableResult
    public func markUDPVerified() -> Bool {
        lock.withLock {
            guard state == .awaitingUDP else { return false }
            state = .streaming
            return true
        }
    }

    public func reset() {
        lock.withLock { state = .idle }
    }
}

/// The Mac's side of the connections: TCP for control and UDP for media. The tests plug in a simulated network.
public protocol HostTransportLayer: AnyObject, Sendable {
    /// With the address on the other side.
    var onControlConnected: (@Sendable (ObjectIdentifier, String) -> Void)? { get set }
    /// Returns whether a connection that has not logged in may stay after sending this many more bytes.
    var onPreAuthBytesReceived: (@Sendable (ObjectIdentifier, Int) -> Bool)? { get set }
    var onControlPacket: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)? { get set }
    /// Called exactly once per control connection, whichever side closed it, so the receiver has a single place
    /// to release everything tied to that connection.
    var onControlDisconnected: (@Sendable (ObjectIdentifier, String) -> Void)? { get set }
    var onUDPDatagram: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)? { get set }
    var onProtocolVersionMismatch: (@Sendable () -> Void)? { get set }
    var onLog: (@Sendable (String, BeamLogLevel) -> Void)? { get set }

    func start(port: UInt16, bindAddresses: [(ip: String, pathKind: TransportPathKind)]) throws
    /// Serves exactly these addresses from now on, without touching connections on addresses that stay.
    func updateBindAddresses(_ addresses: [(ip: String, pathKind: TransportPathKind)])
    func stop()
    /// `completion` is called once the packet has left the Mac, or when it cannot any more.
    func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier, completion: (@Sendable () -> Void)?)
    func sendUDP(_ packet: OuterPacket, to connectionID: ObjectIdentifier)
    func markControlAuthenticated(connectionID: ObjectIdentifier)
    func disconnectControl(connectionID: ObjectIdentifier)
    /// Only the iPad that is logged in can send a valid packet.
    func markUDPValidPacket(connectionID: ObjectIdentifier)
    /// Closes those that have sent nothing valid for a while, except the active one.
    func sweepStaleUDPConnections(activeConnectionID: ObjectIdentifier?)
}

public extension HostTransportLayer {
    func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier) {
        sendControl(packet, to: connectionID, completion: nil)
    }
}

/// Transactional multi-listener binder: if creating any listener fails midway, every previously created listener is cancelled before rethrowing.
public enum ListenerStartTransaction {
    public static func bindAll<Item, Resource>(
        _ items: [Item],
        create: (Item) throws -> Resource,
        cancel: (Resource) -> Void
    ) throws -> [Resource] {
        var created: [Resource] = []
        created.reserveCapacity(items.count)
        do {
            for item in items {
                let res = try create(item)
                created.append(res)
            }
            return created
        } catch {
            for res in created {
                cancel(res)
            }
            throw error
        }
    }
}

/// Decides which UDP connections of the Mac to close: those without a valid packet for ten seconds, and the oldest ones
/// when more than 32 have never sent one. Every new port that somebody sends a datagram from opens another connection.
public final class UDPConnectionReaper: @unchecked Sendable {
    private struct Entry {
        var lastValidAt: TimeInterval
        var hasBeenValid = false
    }

    private static let mostStrangers = 32

    private let lock = NSLock()
    private let idleTimeoutSeconds: TimeInterval
    private var entries: [ObjectIdentifier: Entry] = [:]

    public init(idleTimeoutSeconds: TimeInterval = 10.0) {
        self.idleTimeoutSeconds = max(1.0, idleTimeoutSeconds)
    }

    var trackedCount: Int {
        lock.withLock { entries.count }
    }

    /// - Returns: the connection that has to be closed when there are too many.
    @discardableResult
    public func register(id: ObjectIdentifier, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ObjectIdentifier? {
        lock.withLock {
            if entries[id] == nil { entries[id] = Entry(lastValidAt: now) }
            let strangers = entries.filter { !$0.value.hasBeenValid }
            guard strangers.count > Self.mostStrangers,
                  let oldest = strangers.filter({ $0.key != id }).min(by: { $0.value.lastValidAt < $1.value.lastValidAt })?.key else { return nil }
            entries.removeValue(forKey: oldest)
            return oldest
        }
    }

    public func markValidPacket(id: ObjectIdentifier, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            entries[id] = Entry(lastValidAt: now, hasBeenValid: true)
        }
    }

    public func remove(id: ObjectIdentifier) {
        lock.withLock {
            _ = entries.removeValue(forKey: id)
        }
    }

    public func reset() {
        lock.withLock {
            entries.removeAll()
        }
    }

    /// Returns and untrack every non-active UDP connection that has had no valid packet for >= `idleTimeoutSeconds`.
    public func drainStaleConnections(
        activeUDPConnectionID: ObjectIdentifier?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [ObjectIdentifier] {
        lock.withLock {
            let stale = entries.filter { $0.key != activeUDPConnectionID && now - $0.value.lastValidAt >= idleTimeoutSeconds }.map(\.key)
            stale.forEach { entries.removeValue(forKey: $0) }
            return stale
        }
    }
}

/// Encrypts the Mac's control messages and hands them on, one after the other. The iPad counts them, so it can only read them in
/// the order in which they were encrypted, and only on the connection that they were encrypted for.
public final class SerializedControlSender: @unchecked Sendable {
    public typealias Target = (session: E2EESession, connID: ObjectIdentifier)

    private let queue: DispatchQueue

    public init(label: String = "com.beamdesk.control.tx") {
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    /// - Parameter target: asked when it is the turn of this message. `nil` means that nobody is connected.
    public func encryptAndSend(
        _ innerData: Data,
        to target: @escaping @Sendable () -> Target?,
        send: @escaping @Sendable (OuterPacket, ObjectIdentifier) -> Void,
        onSkipped: (@Sendable () -> Void)? = nil
    ) {
        queue.async {
            guard let (session, connID) = target(), let encrypted = try? session.encryptControl(innerData) else {
                onSkipped?()
                return
            }
            send(OuterPacket(type: .encryptedControl, payload: encrypted), connID)
        }
    }

    internal func flushForTesting() {
        queue.sync {}
    }
}

public enum ClientTransportEvent: Sendable, Equatable {
    /// The system cannot send anything to the Mac for now, but keeps trying.
    case tcpWaiting(reason: String)
    case tcpReady
    case tcpPacket(OuterPacket)
    /// Sent at most once per link: the connection failed, was closed, or could not reach the Mac.
    case tcpClosed(reason: String)
    case udpFailed(reason: String)
    /// The other side runs a different protocol version, so nothing it sends can be understood.
    case versionMismatch(received: UInt8)
}

/// Separated connection-layer abstraction for the iPad Client (TCP control + UDP media).
public protocol ClientTransportLayer: AnyObject, Sendable {
    var onEvent: (@Sendable (ClientLinkID, ClientTransportEvent) -> Void)? { get set }
    /// Hot path, called for every datagram. A datagram from an old link cannot be decrypted with the current
    /// session key, so it needs no link ID.
    var onUDPDatagram: (@Sendable (OuterPacket) -> Void)? { get set }
    var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)? { get set }

    /// Drops the previous link, if any, and opens TCP to `address`.
    func connect(link: ClientLinkID, address: String, port: UInt16)
    /// Adds the UDP path of the current link. Packets sent before it is ready are queued.
    func startUDP(address: String, port: UInt16)
    func disconnect()
    func sendTCP(_ packet: OuterPacket)
    func sendUDP(_ packet: OuterPacket)
}
