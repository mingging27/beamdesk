import Foundation

/// Strictly enforces UDP-only video streaming:
/// - Video streaming cannot start until encrypted UDP path probe is verified.
/// - Never falls back to sending video over TCP.
public final class HostStreamGate: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case authenticatedAwaitingUDP
        case udpVerifiedStreaming(path: TransportPathKind)
    }

    private let lock = NSLock()
    private var _state: State = .idle

    public init() {}

    public var state: State {
        lock.withLock { _state }
    }

    public var canSendVideoOverUDP: Bool {
        lock.withLock {
            if case .udpVerifiedStreaming = _state { return true }
            return false
        }
    }

    public func markAuthenticatedAwaitingUDP() {
        lock.withLock {
            _state = .authenticatedAwaitingUDP
        }
    }

    /// Marks UDP path verified after decrypting a valid `.udpPathProbe` with the active E2EE session.
    /// Returns `true` on the transition from awaiting -> verified (triggering capture start once).
    @discardableResult
    public func markUDPVerified(path: TransportPathKind) -> Bool {
        lock.withLock {
            let wasAlreadyVerified: Bool
            if case .udpVerifiedStreaming = _state {
                wasAlreadyVerified = true
            } else {
                wasAlreadyVerified = false
            }
            guard _state == .authenticatedAwaitingUDP || wasAlreadyVerified else {
                return false
            }
            _state = .udpVerifiedStreaming(path: path)
            return !wasAlreadyVerified
        }
    }

    public func reset() {
        lock.withLock {
            _state = .idle
        }
    }
}

/// Separated connection-layer abstraction for the Host (TCP control + UDP media).
/// Allows injecting real `NWListener` transport in production or a fake link simulator in tests.
public protocol HostTransportLayer: AnyObject, Sendable {
    var onControlConnected: (@Sendable (ObjectIdentifier, TransportPathKind, String) -> Void)? { get set }
    var onPreAuthBytesReceived: (@Sendable (ObjectIdentifier, Int) -> Bool)? { get set }
    var onControlPacket: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)? { get set }
    /// Called exactly once per control connection, whichever side closed it, so the receiver has a single place
    /// to release everything tied to that connection.
    var onControlDisconnected: (@Sendable (ObjectIdentifier, String) -> Void)? { get set }
    var onUDPDatagram: (@Sendable (OuterPacket, TransportPathKind, ObjectIdentifier) -> Void)? { get set }
    var onProtocolVersionMismatch: (@Sendable (_ receivedVersion: UInt8, _ connectionID: ObjectIdentifier?) -> Void)? { get set }
    var onLog: (@Sendable (String, BeamLogLevel) -> Void)? { get set }

    func start(port: UInt16, bindAddresses: [(ip: String, pathKind: TransportPathKind)]) throws
    /// Serves exactly these addresses from now on, without touching connections on addresses that stay.
    func updateBindAddresses(_ addresses: [(ip: String, pathKind: TransportPathKind)])
    func stop()
    func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier?)
    func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier?, completion: (@Sendable () -> Void)?)
    func sendUDP(_ packet: OuterPacket, to udpConnectionID: ObjectIdentifier?)
    func markControlAuthenticated(connectionID: ObjectIdentifier)
    func disconnectControl(connectionID: ObjectIdentifier?)
    func markUDPValidPacket(connectionID: ObjectIdentifier)
    func sweepStaleUDPConnections(activeConnectionID: ObjectIdentifier?)
}

public extension HostTransportLayer {
    var onProtocolVersionMismatch: (@Sendable (_ receivedVersion: UInt8, _ connectionID: ObjectIdentifier?) -> Void)? {
        get { nil }
        set {}
    }
    func sendControl(_ packet: OuterPacket, to connectionID: ObjectIdentifier?, completion: (@Sendable () -> Void)?) {
        sendControl(packet, to: connectionID)
        completion?()
    }

    func markUDPValidPacket(connectionID: ObjectIdentifier) {}
    func sweepStaleUDPConnections(activeConnectionID: ObjectIdentifier?) {}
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

/// Tracks incoming UDP connections and identifies stale unauthenticated or previous-session connections
/// that have received no valid authenticated packet for `idleTimeoutSeconds` (default 10s).
public final class UDPConnectionReaper: @unchecked Sendable {
    private let lock = NSLock()
    private let idleTimeoutSeconds: TimeInterval
    private var lastValidAt: [ObjectIdentifier: TimeInterval] = [:]

    public init(idleTimeoutSeconds: TimeInterval = 10.0) {
        self.idleTimeoutSeconds = max(1.0, idleTimeoutSeconds)
    }

    public var trackedCount: Int {
        lock.withLock { lastValidAt.count }
    }

    public func register(id: ObjectIdentifier, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if lastValidAt[id] == nil {
                lastValidAt[id] = now
            }
        }
    }

    public func markValidPacket(id: ObjectIdentifier, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            lastValidAt[id] = now
        }
    }

    public func remove(id: ObjectIdentifier) {
        lock.withLock {
            _ = lastValidAt.removeValue(forKey: id)
        }
    }

    public func reset() {
        lock.withLock {
            lastValidAt.removeAll()
        }
    }

    /// Returns and untrack every non-active UDP connection that has had no valid packet for >= `idleTimeoutSeconds`.
    public func drainStaleConnections(
        activeUDPConnectionID: ObjectIdentifier?,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [ObjectIdentifier] {
        lock.withLock {
            var stale: [ObjectIdentifier] = []
            for (id, lastTs) in lastValidAt {
                if id == activeUDPConnectionID { continue }
                if (now - lastTs) >= idleTimeoutSeconds {
                    stale.append(id)
                }
            }
            for id in stale {
                lastValidAt.removeValue(forKey: id)
            }
            return stale
        }
    }
}

/// Serializes E2EE control-channel encryption (monotonic nonce allocation) and TCP send on a single FIFO queue
/// so concurrent senders can never invert wire order and trigger receiver replay-window rejections.
public final class SerializedControlSender: @unchecked Sendable {
    private let queue: DispatchQueue

    public init(label: String = "com.beamdesk.control.tx") {
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    public func encryptAndSend(
        sessionProvider: @escaping @Sendable () -> E2EESession?,
        innerData: Data,
        send: @escaping @Sendable (OuterPacket) -> Void,
        onSkipped: (@Sendable () -> Void)? = nil
    ) {
        queue.async {
            guard let session = sessionProvider(),
                  let encrypted = try? session.encryptControl(innerData) else {
                onSkipped?()
                return
            }
            send(OuterPacket(type: .encryptedControl, payload: encrypted))
        }
    }

    internal func flushForTesting() {
        queue.sync {}
    }
}

public enum ClientTransportEvent: Sendable, Equatable {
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
