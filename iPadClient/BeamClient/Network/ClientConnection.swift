import Foundation
import UIKit
import Network
import BeamCore

/// Owns iPad TCP/UDP transport routing, E2EE handshake orchestration, UDP path verification,
/// auto-reconnect backoff, and `NWPathMonitor` network-change recovery.
@MainActor
public final class ClientConnection {
    private final class ProbeHotState: @unchecked Sendable {
        let lock = NSLock()
        var e2eeSession: E2EESession?
        var expectedUDPProbeNonce: UInt64 = 0
        var udpPathVerified: Bool = false
        var onEncryptedMedia: (@Sendable (Data) -> Void)?
        var onBytesTransferred: (@Sendable (Int, Int) -> Void)?
    }

    public nonisolated let transport: any ClientTransportLayer
    public nonisolated let secureSession: ClientSecureSessionController

    private nonisolated let probeState = ProbeHotState()
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.beamdesk.ipad.pathmonitor", qos: .utility)

    public private(set) var activeHost: SavedHost?
    public private(set) var activeTargetAddress: String = ""
    public private(set) var activePathKind: TransportPathKind = .homeWiFi
    public private(set) var currentState: ClientConnectionState = .idle

    internal var activeAuthKeyData: Data? = nil
    internal var activeAuthMode: HandshakeAuthMode = .registered
    private var clientDeviceID: String = ""
    private var autoReconnectEnabled: Bool = true
    private var userRequestedDisconnect: Bool = false
    private var authAborted: Bool = false
    private var reconnectAttempt: Int = 0
    private var udpVerifyTask: Task<Void, Never>?

    public var onStateChanged: ((ClientConnectionState) -> Void)?
    public var onResetMediaPipeline: (() -> Void)?
    public var onControlMessage: ((ControlMessage) -> Void)?
    public var onUDPVerifiedConnected: (() -> Void)?
    public var requiresReauthentication: (() -> Bool)?
    public var onRequestReauthentication: ((SavedHost) -> Void)?

    public func setHotPathHandlers(
        onEncryptedMedia: @escaping @Sendable (Data) -> Void,
        onBytesTransferred: @escaping @Sendable (Int, Int) -> Void
    ) {
        probeState.lock.withLock {
            probeState.onEncryptedMedia = onEncryptedMedia
            probeState.onBytesTransferred = onBytesTransferred
        }
    }

    public init(
        transport: any ClientTransportLayer = DirectClientTransport(),
        keyStore: any ClientDeviceKeyStorage = iOSClientKeychainAdapter()
    ) {
        self.transport = transport
        self.secureSession = ClientSecureSessionController(transport: transport, keyStore: keyStore)
        setupTransportCallbacks()
        setupNetworkPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
    }

    public nonisolated var currentE2EESession: E2EESession? {
        probeState.lock.withLock { probeState.e2eeSession }
    }

    public nonisolated var isUDPPathVerified: Bool {
        probeState.lock.withLock { probeState.udpPathVerified }
    }

    public func beginConnect(
        host: SavedHost,
        clientDeviceID: String,
        autoReconnect: Bool,
        authMode: HandshakeAuthMode,
        authKeyData: Data
    ) {
        self.userRequestedDisconnect = false
        self.authAborted = false
        self.activeHost = host
        self.clientDeviceID = clientDeviceID
        self.autoReconnectEnabled = autoReconnect
        self.reconnectAttempt = 0
        self.activeAuthMode = authMode
        self.activeAuthKeyData = authKeyData
        startConnectionAttempt(host: host)
    }

    public func resetReconnectAttempts() {
        reconnectAttempt = 0
    }

    public func setActivePathKind(_ kind: TransportPathKind) {
        activePathKind = kind
    }

    public func updateRegisteredAuthKey(_ keyData: Data) {
        activeAuthKeyData = keyData
        activeAuthMode = .registered
    }

    public func clearCachedAuthKey() {
        activeAuthKeyData = nil
    }

    public func markAuthAborted() {
        authAborted = true
    }

    public func startUDP(port: UInt16, pathKind: TransportPathKind) {
        activePathKind = pathKind
        updateState(.verifyingUDP("\(pathKind.rawValue) UDP 경로 확인 중..."))
        transport.startUDP(address: activeTargetAddress, port: port)
    }

    public func disconnect(userInitiated: Bool) {
        if userInitiated {
            userRequestedDisconnect = true
            sendControlMessage(.disconnect(reason: "iPad 사용자가 연결을 종료했습니다."))
        }

        udpVerifyTask?.cancel()
        udpVerifyTask = nil

        transport.disconnect()
        secureSession.reset()
        probeState.lock.withLock {
            probeState.e2eeSession = nil
            probeState.udpPathVerified = false
            probeState.expectedUDPProbeNonce = 0
        }
        onResetMediaPipeline?()

        if userInitiated {
            updateState(.idle)
        }
    }

    public func handleHostDisconnectMessage(reason: String) {
        authAborted = true
        secureSession.handleHostRejectionOrDisconnect(reason: reason)
        updateState(.failed(reason))
        disconnect(userInitiated: false)
    }

    public nonisolated func handleUDPPathAckNonce(_ ackNonce: UInt64) {
        let matched = probeState.lock.withLock { () -> Bool in
            guard !probeState.udpPathVerified, ackNonce == probeState.expectedUDPProbeNonce else { return false }
            probeState.udpPathVerified = true
            return true
        }
        if matched {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.udpVerifyTask?.cancel()
                self.udpVerifyTask = nil
                self.updateState(.connected)
                self.onUDPVerifiedConnected?()
            }
        }
    }

    public func sendControlMessage(_ msg: ControlMessage) {
        guard let inner = try? msg.encodeInner() else { return }
        sendEncryptedControl(inner)
    }

    public func sendEncryptedControl(_ inner: Data) {
        let session = probeState.lock.withLock { probeState.e2eeSession }
        guard let session, let encrypted = try? session.encryptControl(inner) else { return }
        transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
    }

    public func sendEncryptedUDP(_ inner: Data) {
        let session = probeState.lock.withLock { probeState.e2eeSession }
        guard let session, let encrypted = try? session.encryptMedia(inner) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    // MARK: - Direct Routing (Home Wi-Fi / Tailscale)

    private func startConnectionAttempt(host: SavedHost) {
        if activeAuthMode == .registered && (activeAuthKeyData == nil || (requiresReauthentication?() ?? false)) {
            onRequestReauthentication?(host)
            return
        }
        switch host.connectionMode {
        case .homeWiFi:
            guard !host.directHost.isEmpty else {
                updateState(.failed("집 Wi-Fi 주소가 설정되지 않았습니다."))
                return
            }
            connectToAddress(host.directHost, port: host.port, pathKind: .homeWiFi)

        case .tailscale:
            guard !host.tailscaleHost.isEmpty else {
                updateState(.failed("Tailscale 주소가 설정되지 않았습니다."))
                return
            }
            connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)

        case .auto:
            if !host.directHost.isEmpty {
                connectToAddress(host.directHost, port: host.port, pathKind: .homeWiFi)
            } else if !host.tailscaleHost.isEmpty {
                connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
            } else {
                updateState(.failed("연결할 집 Wi-Fi 또는 Tailscale 주소가 없습니다."))
            }
        }
    }

    private func connectToAddress(_ address: String, port: UInt16, pathKind: TransportPathKind) {
        activeTargetAddress = address
        activePathKind = NetworkDiscovery.isTailscaleCGNAT(address) ? .tailscale : pathKind
        updateState(.connecting("\(activePathKind.rawValue) 연결 중 (\(address))..."))
        probeState.lock.withLock {
            probeState.udpPathVerified = false
            probeState.expectedUDPProbeNonce = 0
        }
        transport.connect(address: address, port: port, timeoutSeconds: 3)
    }

    // MARK: - Transport Callbacks

    private func setupTransportCallbacks() {
        let hot = self.probeState
        transport.onBytesTransferred = { rx, tx in
            let cb = hot.lock.withLock { hot.onBytesTransferred }
            cb?(rx, tx)
        }

        transport.onTCPReady = { [weak self] in
            Task { @MainActor [weak self] in
                self?.beginE2EEHandshake()
            }
        }

        transport.onTCPPacket = { [weak self] pkt in
            self?.dispatchIncomingTCPPacket(pkt)
        }

        transport.onTCPClosed = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .connecting = self.currentState,
                   let host = self.activeHost,
                   host.connectionMode == .auto,
                   self.activePathKind == .homeWiFi,
                   !host.tailscaleHost.isEmpty {
                    self.connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
                    return
                }
                self.handleConnectionDropped(reason)
            }
        }

        transport.onUDPReady = { [weak self] in
            Task { @MainActor [weak self] in
                self?.startUDPVerificationLoop()
            }
        }

        transport.onUDPDatagram = { pkt in
            if pkt.type == .encryptedMedia {
                let cb = hot.lock.withLock { hot.onEncryptedMedia }
                cb?(pkt.payload)
            }
        }

        transport.onUDPFailed = { [weak self] errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.probeState.lock.withLock({ self.probeState.udpPathVerified }) {
                    self.updateState(.failed("UDP 경로 확인 실패: \(errMsg)"))
                    self.disconnect(userInitiated: false)
                }
            }
        }
    }

    // MARK: - E2EE Handshake & UDP Path Verification

    private func beginE2EEHandshake() {
        guard let keyData = activeAuthKeyData else {
            authAborted = true
            updateState(.failed("등록된 256비트 접속 키가 없습니다."))
            disconnect(userInitiated: false)
            return
        }
        updateState(.authenticating)
        probeState.lock.withLock {
            probeState.e2eeSession = nil
            probeState.udpPathVerified = false
            probeState.expectedUDPProbeNonce = 0
        }
        onResetMediaPipeline?()
        _ = secureSession.beginHandshake(
            clientDeviceID: clientDeviceID,
            authMode: activeAuthMode,
            authKeyData: keyData
        )
    }

    private func handleServerHello(_ payload: Data) {
        switch secureSession.handleServerHello(payload, clientDeviceName: UIDevice.current.name) {
        case let .abortedKeepStoredKey(reason):
            // Never delete stored Keychain key on authentication failure; move to next path or abort safely.
            probeState.lock.withLock { probeState.e2eeSession = nil }
            if let host = activeHost,
               host.connectionMode == .auto,
               activePathKind == .homeWiFi,
               !host.tailscaleHost.isEmpty {
                connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
                return
            }
            authAborted = true
            updateState(.failed("\(reason) (저장된 키는 안전하게 유지됩니다)"))
            disconnect(userInitiated: false)

        case let .sentAuthConfirm(session):
            probeState.lock.withLock {
                probeState.udpPathVerified = false
                probeState.expectedUDPProbeNonce = 0
            }
            onResetMediaPipeline?()
            probeState.lock.withLock { probeState.e2eeSession = session }
        }
    }

    private func startUDPVerificationLoop() {
        udpVerifyTask?.cancel()
        let nonce = E2EESession.randomNonZeroUInt64()
        probeState.lock.withLock {
            probeState.expectedUDPProbeNonce = nonce
            probeState.udpPathVerified = false
        }

        udpVerifyTask = Task { [weak self] in
            guard let self else { return }
            let probeInner = UDPProbeCodec.encodeProbe(nonce: nonce)
            for _ in 0..<12 {
                if Task.isCancelled { return }
                if self.probeState.lock.withLock({ self.probeState.udpPathVerified }) { return }
                self.sendEncryptedUDP(probeInner)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            guard !Task.isCancelled else { return }
            let verified = self.probeState.lock.withLock { self.probeState.udpPathVerified }
            if !verified {
                let addr = self.activeTargetAddress
                let port = self.activeHost?.port ?? BeamWire.defaultDirectPort
                self.updateState(.failed("UDP 경로 확인 실패 (\(addr):\(port) 응답 없음). 영상은 UDP 전용이므로 방화벽·Wi-Fi/Tailscale UDP 도달 여부를 확인하세요."))
                self.disconnect(userInitiated: false)
            }
        }
    }

    // MARK: - Packet Dispatch & Reconnect

    nonisolated private func dispatchIncomingTCPPacket(_ pkt: OuterPacket) {
        switch pkt.type {
        case .serverHello:
            Task { @MainActor in self.handleServerHello(pkt.payload) }
        case .authError:
            let errText = String(data: pkt.payload, encoding: .utf8) ?? "인증 오류"
            Task { @MainActor in
                self.handleHostDisconnectMessage(reason: errText)
            }
        case .encryptedControl:
            handleEncryptedControl(pkt.payload)
        default:
            break
        }
    }

    nonisolated private func handleEncryptedControl(_ ciphertext: Data) {
        let session = probeState.lock.withLock { probeState.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptControl(ciphertext),
              let first = plaintext.first,
              InnerPayloadType(rawValue: first) == .controlJSON else {
            return
        }
        let json = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
        guard let msg = try? ControlMessage.decodeJSON(json) else { return }

        Task { @MainActor in
            self.onControlMessage?(msg)
        }
    }

    private func handleConnectionDropped(_ reason: String) {
        guard !userRequestedDisconnect, !authAborted,
              secureSession.shouldAutoReconnectOnUnexpectedClose(
                autoReconnectSettingEnabled: autoReconnectEnabled,
                userRequestedDisconnect: userRequestedDisconnect
              ) else {
            return
        }
        if autoReconnectEnabled, let host = activeHost, reconnectAttempt < 5 {
            reconnectAttempt += 1
            let attempt = reconnectAttempt
            updateState(.reconnecting(attempt: attempt))
            let delaySec = min(8.0, pow(1.8, Double(attempt - 1)))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                guard let self, !self.userRequestedDisconnect else { return }
                self.startConnectionAttempt(host: host)
            }
        } else {
            updateState(.failed(reason))
            disconnect(userInitiated: false)
        }
    }

    private func setupNetworkPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .reconnecting = self.currentState, let host = self.activeHost, !self.userRequestedDisconnect {
                    self.startConnectionAttempt(host: host)
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func updateState(_ newState: ClientConnectionState) {
        currentState = newState
        onStateChanged?(newState)
    }
}
