import Foundation

/// Encodes/decodes encrypted UDP path verification probes (`InnerPayloadType.udpPathProbe` / `.udpPathAck`).
public enum UDPProbeCodec {
    public static func encodeProbe(nonce: UInt64) -> Data {
        var out = Data(capacity: 9)
        out.append(InnerPayloadType.udpPathProbe.rawValue)
        out.appendBigEndian(nonce)
        return out
    }

    public static func encodeAck(nonce: UInt64) -> Data {
        var out = Data(capacity: 9)
        out.append(InnerPayloadType.udpPathAck.rawValue)
        out.appendBigEndian(nonce)
        return out
    }

    public static func decodeNonce(from body: Data) -> UInt64? {
        guard body.count >= 8 else { return nil }
        return body.readBigEndianUInt64(at: 0)
    }
}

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
    private var verifiedUDPConnectionID: ObjectIdentifier?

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
            verifiedUDPConnectionID = nil
        }
    }

    /// Marks UDP path verified after decrypting a valid `.udpPathProbe` with the active E2EE session.
    /// Returns `true` on the transition from awaiting -> verified (triggering capture start once).
    @discardableResult
    public func markUDPVerified(path: TransportPathKind, connectionID: ObjectIdentifier) -> Bool {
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
            verifiedUDPConnectionID = connectionID
            return !wasAlreadyVerified
        }
    }

    public func reset() {
        lock.withLock {
            _state = .idle
            verifiedUDPConnectionID = nil
        }
    }
}

/// Separated connection-layer abstraction for the Host (TCP control + UDP media).
/// Allows injecting real `NWListener` transport in production or a fake link simulator in tests.
public protocol HostTransportLayer: AnyObject, Sendable {
    var onControlConnected: (@Sendable (ObjectIdentifier, TransportPathKind, String) -> Void)? { get set }
    var onPreAuthBytesReceived: (@Sendable (ObjectIdentifier, Int) -> Bool)? { get set }
    var onControlPacket: (@Sendable (OuterPacket, TransportPathKind, String, ObjectIdentifier) -> Void)? { get set }
    var onControlDisconnected: (@Sendable (ObjectIdentifier, String) -> Void)? { get set }
    var onUDPDatagram: (@Sendable (OuterPacket, TransportPathKind, ObjectIdentifier) -> Void)? { get set }
    var onLog: (@Sendable (String, String) -> Void)? { get set }

    func start(port: UInt16, bindAddresses: [(ip: String, pathKind: TransportPathKind)]) throws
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

/// Separated connection-layer abstraction for the iPad Client (TCP control + UDP media).
public protocol ClientTransportLayer: AnyObject, Sendable {
    var onTCPReady: (@Sendable () -> Void)? { get set }
    var onTCPPacket: (@Sendable (OuterPacket) -> Void)? { get set }
    var onTCPClosed: (@Sendable (String) -> Void)? { get set }
    var onUDPReady: (@Sendable () -> Void)? { get set }
    var onUDPDatagram: (@Sendable (OuterPacket) -> Void)? { get set }
    var onUDPFailed: (@Sendable (String) -> Void)? { get set }
    var onBytesTransferred: (@Sendable (_ rx: Int, _ tx: Int) -> Void)? { get set }

    func connect(address: String, port: UInt16, timeoutSeconds: Int)
    func startUDP(address: String, port: UInt16)
    func disconnect()
    func sendTCP(_ packet: OuterPacket)
    func sendUDP(_ packet: OuterPacket)
}
