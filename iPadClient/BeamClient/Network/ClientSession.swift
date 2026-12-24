import Foundation
import UIKit
import Network
import CryptoKit
import LocalAuthentication
import BeamCore
import BeamMedia

public enum ClientConnectionState: Equatable {
    case idle
    case connecting(String)
    case authenticating
    case verifyingUDP(String)
    case connected
    case reconnecting(attempt: Int)
    case failed(String)
}

/// Lock-protected hot-path state shared safely between background UDP/TCP network threads and `@MainActor` UI.
private final class ClientHotPathState: @unchecked Sendable {
    let lock = NSLock()
    let reassembler = FrameReassembler(maxBufferedFrames: 20)
    let ackAccumulator = ClientAckAccumulator()
    let keyframeScheduler = KeyframeRequestScheduler(minIntervalSeconds: 0.25)
    var e2eeSession: E2EESession?
    var expectedUDPProbeNonce: UInt64 = 0
    var udpPathVerified: Bool = false
    var framesPresentedWindow: Int = 0
    var bytesReceivedWindow: Int = 0
    var hostReportedInFlightFrames: Int = 0
    var latestWidth: Int = 0
    var latestHeight: Int = 0
}

/// Separate observable HUD model so 10Hz measurement updates re-render ONLY the HUD & telemetry views
/// (never RemoteSessionView, RemoteInputView, or HomeView).
@MainActor
public final class ClientHUDState: ObservableObject {
    @Published public var snapshot: MeasurementHUDSnapshot = MeasurementHUDSnapshot()
    public init() {}
}

/// iPadOS Client Session cleanly separated from `ClientTransportLayer`.
/// - UDP-only video streaming (verifies encrypted UDP probe/ack before entering `.connected`; zero TCP video fallback).
/// - Full Step 1 Measurement HUD (`LatencyMetricsTracker`: click->display p50/p95, no-change exclusions, live pending click wait, stage breakdown, stalls, data usage).
@MainActor
public final class ClientSession: ObservableObject {
    @Published public var state: ClientConnectionState = .idle
    @Published public var hostName: String = ""
    @Published public var displays: [DisplayInfo] = []
    @Published public var activeConfig: StreamConfig = StreamConfig.codingDefault()
    @Published public var isAudioMuted: Bool = false {
        didSet { audioPlayer.setMuted(isAudioMuted) }
    }
    @Published public var clipboardNotice: String? = nil
    @Published public var securityAlertBanner: String? = nil
    @Published public private(set) var metalRendererError: String? = nil

    public let hudState = ClientHUDState()
    public nonisolated let transformState = ViewportTransformState()
    public let metalRenderer: MetalVideoRenderer?
    /// Synchronous hook invoked before non-text input (click, drag, arrow, shortcut, virtual bar)
    /// so `RemoteInputSurfaceView` commits and resets any active Korean soft-keyboard IME buffer first ([A]#4).
    public var onBeforeNonTextInput: (() -> Void)?

    private nonisolated let transport: any ClientTransportLayer
    private nonisolated let secureSession: ClientSecureSessionController
    private nonisolated let unlockPolicy = BiometricUnlockPolicy()
    private nonisolated let videoDecoder = VideoDecoder()
    private nonisolated let audioPlayer = AudioDecoderPlayer()
    private nonisolated let metrics = LatencyMetricsTracker()
    private nonisolated let hot = ClientHotPathState()
    private nonisolated let inputRoutePolicy = InputRoutePolicy()

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.beamdesk.ipad.pathmonitor", qos: .utility)

    private var activeHost: SavedHost?
    private weak var activeSettings: ClientSettingsStore?
    private var activeTargetAddress: String = ""
    private var activePathKind: TransportPathKind = .homeWiFi
    private var activeAuthKeyData: Data? = nil
    private var activeAuthMode: HandshakeAuthMode = .registered
    /// Volatile RAM cache of Touch ID-unlocked 256-bit keys; wiped automatically on >= 10 min background absence.
    private var unlockedKeyCache: [UUID: Data] = [:]
    private var clientDeviceID: String = ""
    private var userRequestedDisconnect: Bool = false
    private var authAborted: Bool = false
    private var reconnectAttempt: Int = 0
    private var connectAuthTask: Task<Void, Never>?

    private var mouseMoveSeq: UInt32 = 0
    private var inputIDCounter: UInt32 = 0
    private var lastClipboardHash: String = ""
    private var latestFPS: Double = 0
    private var latestBitrateMbps: Double = 0
    private var lastStatsDate = Date()

    private var pingTimer: Timer?
    private var abrTimer: Timer?
    private var hudRefreshTimer: Timer?
    private var isHUDVisible: Bool = false
    private var ackRetransmitTimer: DispatchSourceTimer?
    private let ackRetransmitQueue = DispatchQueue(label: "com.beamdesk.ipad.ackretransmit", qos: .userInteractive)
    private var udpVerifyTask: Task<Void, Never>?
    private var autoReconnectEnabled: Bool = true
    private var autoClipboardSyncEnabled: Bool = true
    private var notificationObservers: [NSObjectProtocol] = []

    public init(
        transport: any ClientTransportLayer = DirectClientTransport(),
        keyStore: any ClientDeviceKeyStorage = iOSClientKeychainAdapter()
    ) {
        self.transport = transport
        self.secureSession = ClientSecureSessionController(transport: transport, keyStore: keyStore)
        do {
            self.metalRenderer = try MetalVideoRenderer(transformState: transformState)
            self.metalRendererError = nil
        } catch {
            self.metalRenderer = nil
            self.metalRendererError = error.localizedDescription
        }
        setupTransportCallbacks()
        setupMediaOutputs()
        setupClipboardObservers()
        setupNetworkPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func connect(host: SavedHost, settings: ClientSettingsStore, oneTimePairingKey: Data? = nil) {
        disconnect(userInitiated: false)
        self.userRequestedDisconnect = false
        self.authAborted = false
        self.activeHost = host
        self.activeSettings = settings
        self.hostName = host.name
        self.clientDeviceID = settings.clientDeviceID
        self.autoReconnectEnabled = settings.autoReconnect
        self.autoClipboardSyncEnabled = settings.autoClipboardSync
        self.reconnectAttempt = 0
        self.metrics.reset()
        self.hudState.snapshot = MeasurementHUDSnapshot()

        // 1. Fresh single-use QR scan: authenticate immediately with the ephemeral 256-bit QR key
        if let qrKey = oneTimePairingKey, qrKey.count == PairingKeyCodec.keyByteLength {
            self.activeAuthKeyData = qrKey
            self.activeAuthMode = .pairing
            UIApplication.shared.isIdleTimerDisabled = true
            startConnectionAttempt(host: host)
            return
        }

        // 2. Registered host: protect Keychain key with Touch ID / iPad passcode on fresh launch or >= 10 min absence!
        //    Short disconnects while already unlocked reuse the volatile RAM copy WITHOUT re-prompting.
        if !unlockPolicy.requiresAuthentication(), let cachedKey = unlockedKeyCache[host.id] {
            self.activeAuthKeyData = cachedKey
            self.activeAuthMode = .registered
            UIApplication.shared.isIdleTimerDisabled = true
            startConnectionAttempt(host: host)
            return
        }

        guard KeychainStore.hasStoredDeviceKey(for: host.id) else {
            self.state = .failed("등록된 256비트 접속 키가 없습니다. 맥북에서 [페어링] QR을 스캔해 주세요.")
            return
        }

        self.state = .authenticating
        connectAuthTask?.cancel()
        connectAuthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let authCtx = LAContext()
            authCtx.localizedFallbackTitle = "iPad 암호 사용"
            var evalErr: NSError?
            let canEval = authCtx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &evalErr)
            if canEval {
                do {
                    let ok = try await authCtx.evaluatePolicy(
                        .deviceOwnerAuthentication,
                        localizedReason: "BeamDesk 원격 접속 키를 꺼내려면 Touch ID 또는 iPad 암호가 필요합니다."
                    )
                    guard ok, !Task.isCancelled else {
                        self.state = .failed("Touch ID 또는 iPad 암호 인증이 취소되었습니다.")
                        return
                    }
                } catch {
                    self.state = .failed("기기 잠금 해제 인증에 실패했습니다.")
                    return
                }
            }

            guard !Task.isCancelled else { return }
            guard let keyData = KeychainStore.loadDeviceKeyData(for: host.id, authContext: authCtx) else {
                self.state = .failed("Keychain에서 256비트 접속 키를 불러오지 못했습니다. 다시 QR 페어링해 주세요.")
                return
            }

            self.unlockPolicy.markUnlocked()
            self.unlockedKeyCache[host.id] = keyData
            self.activeAuthKeyData = keyData
            self.activeAuthMode = .registered
            UIApplication.shared.isIdleTimerDisabled = true
            self.startConnectionAttempt(host: host)
        }
    }

    public func disconnect(userInitiated: Bool = true) {
        connectAuthTask?.cancel()
        connectAuthTask = nil
        if userInitiated {
            userRequestedDisconnect = true
            sendControlMessage(.disconnect(reason: "iPad 사용자가 연결을 종료했습니다."))
        }

        pingTimer?.invalidate(); pingTimer = nil
        abrTimer?.invalidate(); abrTimer = nil
        hudRefreshTimer?.invalidate(); hudRefreshTimer = nil
        ackRetransmitTimer?.cancel(); ackRetransmitTimer = nil
        udpVerifyTask?.cancel(); udpVerifyTask = nil

        transport.disconnect()
        secureSession.reset()
        hot.lock.withLock { hot.e2eeSession = nil }
        resetMediaPipelineForNewSession()
        inputRoutePolicy.reset()
        audioPlayer.stop()

        if userInitiated {
            UIApplication.shared.isIdleTimerDisabled = false
            state = .idle
        }
    }

    /// Single reset path clearing every frame-numbered client component whenever a new E2EE session starts or disconnects.
    private func resetMediaPipelineForNewSession() {
        ackRetransmitTimer?.cancel()
        ackRetransmitTimer = nil
        hot.lock.withLock {
            hot.reassembler.reset()
            hot.ackAccumulator.reset()
            hot.keyframeScheduler.reset()
            hot.udpPathVerified = false
            hot.expectedUDPProbeNonce = 0
            hot.hostReportedInFlightFrames = 0
            hot.framesPresentedWindow = 0
            hot.bytesReceivedWindow = 0
        }
        videoDecoder.reset()
        metalRenderer?.reset()
        metrics.resetFrameTracking()
    }

    public func resetMeasurements() {
        metrics.reset()
        refreshHUDSnapshot()
    }

    /// Starts or stops the 10Hz HUD refresh timer based on whether either the HUD overlay or stats sheet is visible.
    public func setHUDVisible(_ visible: Bool) {
        isHUDVisible = visible
        updateHUDRefreshTimer()
        if visible && state == .connected {
            refreshHUDSnapshot()
        }
    }

    private func updateHUDRefreshTimer() {
        guard isHUDVisible && state == .connected else {
            hudRefreshTimer?.invalidate()
            hudRefreshTimer = nil
            return
        }
        guard hudRefreshTimer == nil else { return }
        hudRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.metrics.checkPendingStall()
                self?.refreshHUDSnapshot()
            }
        }
    }

    // MARK: - Controls & Input Sending

    public func sendInput(_ event: InputEvent, occurredAt: TimeInterval? = nil) {
        // CRITICAL ([B]#6, #7): Never transmit input before mutual auth + UDP verification complete!
        guard state == .connected, secureSession.isAuthenticated else { return }
        switch event {
        case .mouseDown, .keyDown, .systemShortcut:
            onBeforeNonTextInput?()
        default:
            break
        }
        let route = inputRoutePolicy.route(for: event)

        let inputID: UInt32
        if event.isMeasurableClickOrKey {
            inputIDCounter &+= 1
            if inputIDCounter == 0 { inputIDCounter = 1 }
            inputID = inputIDCounter
            let resolvedAt = TouchTimestampResolver.resolve(touchTimestamp: occurredAt)
            metrics.recordInputSent(inputID: inputID, at: resolvedAt)
        } else {
            inputID = 0
        }

        let inner = TrackedInputPacket(inputID: inputID, event: event).encodeInner()
        switch route {
        case .fastUDP:
            _ = secureSession.sendInputPacket(inner, overUDP: true)
        case .orderedTCP:
            _ = secureSession.sendInputPacket(inner, overUDP: false)
        }
    }

    /// Instructs Mac to release every held mouse button and keyboard key immediately (e.g. when app goes to background).
    public func releaseAllRemoteInputs() {
        inputRoutePolicy.reset()
        guard state == .connected else { return }
        sendControlMessage(.releaseAllInputs)
    }

    public func nextMouseSequence() -> UInt32 {
        mouseMoveSeq &+= 1
        return mouseMoveSeq
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        var sanitized = config
        sanitized.fps = StreamLimits.clampFPS(config.fps)
        let patch = StreamConfigPatch.diff(from: activeConfig, to: sanitized)
        guard !patch.isEmpty else { return }
        activeConfig = sanitized
        sendControlMessage(.updateConfigPatch(patch))
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        let patch = preset.patch()
        activeConfig = patch.applied(to: activeConfig)
        sendControlMessage(.updateConfigPatch(patch))
    }

    public func selectDisplay(_ displayID: UInt32) {
        guard activeConfig.displayID != displayID else { return }
        activeConfig.displayID = displayID
        sendControlMessage(.updateConfigPatch(StreamConfigPatch(displayID: displayID)))
    }

    public func requestKeyframeNow() {
        sendControlMessage(.requestKeyframe)
    }

    public func pushLocalClipboardNow() {
        // CRITICAL ([B]#6, #7): Never transmit clipboard before mutual auth + connection complete!
        guard state == .connected, secureSession.isAuthenticated else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        guard secureSession.sendClipboardUpdate(text: text, originID: clientDeviceID) else { return }
        lastClipboardHash = ClipboardSyncHelper.contentHash(text)
        showClipboardNotice("iPad 클립보드 → 맥북 전송됨")
    }

    // MARK: - Direct Routing (Home Wi-Fi / Tailscale)

    private func startConnectionAttempt(host: SavedHost) {
        if activeAuthMode == .registered && (activeAuthKeyData == nil || unlockPolicy.requiresAuthentication()) {
            if let settings = activeSettings {
                connect(host: host, settings: settings, oneTimePairingKey: nil)
            } else {
                state = .failed("Touch ID 또는 iPad 암호 인증이 필요합니다.")
            }
            return
        }
        switch host.connectionMode {
        case .homeWiFi:
            guard !host.directHost.isEmpty else {
                state = .failed("집 Wi-Fi 주소가 설정되지 않았습니다.")
                return
            }
            connectToAddress(host.directHost, port: host.port, pathKind: .homeWiFi)

        case .tailscale:
            guard !host.tailscaleHost.isEmpty else {
                state = .failed("Tailscale 주소가 설정되지 않았습니다.")
                return
            }
            connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)

        case .auto:
            if !host.directHost.isEmpty {
                connectToAddress(host.directHost, port: host.port, pathKind: .homeWiFi)
            } else if !host.tailscaleHost.isEmpty {
                connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
            } else {
                state = .failed("연결할 집 Wi-Fi 또는 Tailscale 주소가 없습니다.")
            }
        }
    }

    private func connectToAddress(_ address: String, port: UInt16, pathKind: TransportPathKind) {
        activeTargetAddress = address
        activePathKind = NetworkDiscovery.isTailscaleCGNAT(address) ? .tailscale : pathKind
        state = .connecting("\(activePathKind.rawValue) 연결 중 (\(address))...")
        hot.lock.withLock {
            hot.udpPathVerified = false
            hot.expectedUDPProbeNonce = 0
        }
        transport.connect(address: address, port: port, timeoutSeconds: 3)
    }

    // MARK: - Transport Callbacks

    private func setupTransportCallbacks() {
        let hotState = self.hot
        let metricsTracker = self.metrics

        transport.onBytesTransferred = { rx, tx in
            metricsTracker.recordBytes(rx: rx, tx: tx)
            if rx > 0 {
                hotState.lock.withLock { hotState.bytesReceivedWindow += rx }
            }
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
                if case .connecting = self.state,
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

        transport.onUDPDatagram = { [weak self] pkt in
            if pkt.type == .encryptedMedia {
                self?.handleEncryptedMedia(pkt.payload)
            }
        }

        transport.onUDPFailed = { [weak self] errMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.hot.lock.withLock({ self.hot.udpPathVerified }) {
                    self.state = .failed("UDP 경로 확인 실패: \(errMsg)")
                    self.disconnect(userInitiated: false)
                }
            }
        }
    }

    // MARK: - E2EE Handshake & UDP Path Verification

    private func beginE2EEHandshake() {
        guard let keyData = activeAuthKeyData else {
            authAborted = true
            state = .failed("등록된 256비트 접속 키가 없습니다.")
            disconnect(userInitiated: false)
            return
        }
        state = .authenticating
        hot.lock.withLock { hot.e2eeSession = nil }
        resetMediaPipelineForNewSession()
        _ = secureSession.beginHandshake(
            clientDeviceID: clientDeviceID,
            authMode: activeAuthMode,
            authKeyData: keyData
        )
    }

    private func handleServerHello(_ payload: Data) {
        switch secureSession.handleServerHello(payload, clientDeviceName: UIDevice.current.name) {
        case let .abortedKeepStoredKey(reason):
            // CRITICAL ([B]#6, Spec 8.9):
            // - NEVER delete stored Keychain key on authentication failure!
            // - NEVER downgrade to PIN or any weaker authentication mode!
            // - `secureSession` has already cleared session & disconnected transport; zero input/clipboard can be sent.
            hot.lock.withLock { hot.e2eeSession = nil }
            if let host = activeHost,
               host.connectionMode == .auto,
               activePathKind == .homeWiFi,
               !host.tailscaleHost.isEmpty {
                // Move to next path (Tailscale) keeping the exact same untouched 256-bit key & auth mode
                connectToAddress(host.tailscaleHost, port: host.port, pathKind: .tailscale)
                return
            }
            authAborted = true
            state = .failed("\(reason) (저장된 키는 안전하게 유지됩니다)")
            disconnect(userInitiated: false)

        case let .sentAuthConfirm(session):
            resetMediaPipelineForNewSession()
            hot.lock.withLock { hot.e2eeSession = session }
        }
    }

    private func startUDPVerificationLoop() {
        udpVerifyTask?.cancel()
        let nonce = E2EESession.randomNonZeroUInt64()
        hot.lock.withLock {
            hot.expectedUDPProbeNonce = nonce
            hot.udpPathVerified = false
        }

        udpVerifyTask = Task { [weak self] in
            guard let self else { return }
            let probeInner = UDPProbeCodec.encodeProbe(nonce: nonce)
            for _ in 0..<12 {
                if Task.isCancelled { return }
                if self.hot.lock.withLock({ self.hot.udpPathVerified }) { return }
                self.sendEncryptedUDP(probeInner)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            guard !Task.isCancelled else { return }
            let verified = self.hot.lock.withLock { self.hot.udpPathVerified }
            if !verified {
                let addr = self.activeTargetAddress
                let port = self.activeHost?.port ?? BeamWire.defaultDirectPort
                self.state = .failed("UDP 경로 확인 실패 (\(addr):\(port) 응답 없음). 영상은 UDP 전용이므로 방화벽·Wi-Fi/Tailscale UDP 도달 여부를 확인하세요.")
                self.disconnect(userInitiated: false)
            }
        }
    }

    // MARK: - Packet Dispatch

    nonisolated private func dispatchIncomingTCPPacket(_ pkt: OuterPacket) {
        switch pkt.type {
        case .serverHello:
            Task { @MainActor in self.handleServerHello(pkt.payload) }
        case .authError:
            let errText = String(data: pkt.payload, encoding: .utf8) ?? "인증 오류"
            Task { @MainActor in
                self.authAborted = true
                self.secureSession.handleHostRejectionOrDisconnect(reason: errText)
                self.state = .failed(errText)
                self.disconnect(userInitiated: false)
            }
        case .encryptedControl:
            handleEncryptedControl(pkt.payload)
        default:
            break
        }
    }

    nonisolated private func handleEncryptedControl(_ ciphertext: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptControl(ciphertext),
              let first = plaintext.first,
              InnerPayloadType(rawValue: first) == .controlJSON else {
            return
        }
        let json = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
        guard let msg = try? ControlMessage.decodeJSON(json) else { return }

        Task { @MainActor in
            self.handleControlMessage(msg)
        }
    }

    private func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .hostInfo(name, displayList, cfg, audioSR, audioCh, udpPort, pathKind, grantedKey):
            self.hostName = name
            self.displays = displayList
            self.activeConfig = cfg
            self.activePathKind = pathKind
            self.reconnectAttempt = 0

            if let host = activeHost,
               let decodedKey = secureSession.confirmHostInfoAuthenticated(hostID: host.id, grantedDeviceKey: grantedKey) {
                self.unlockPolicy.markUnlocked()
                self.unlockedKeyCache[host.id] = decodedKey
                self.activeAuthKeyData = decodedKey
                self.activeAuthMode = .registered
                self.securityAlertBanner = secureSession.lastKeySaveError
                if let err = secureSession.lastKeySaveError {
                    NSLog("[BeamClient] Keychain key save failed: %@", err)
                } else {
                    self.activeSettings?.markDeviceKeyRegistered(for: host.id)
                }
            } else if let host = activeHost {
                _ = secureSession.confirmHostInfoAuthenticated(hostID: host.id, grantedDeviceKey: nil)
                self.securityAlertBanner = nil
            }

            let nativeBounds = UIScreen.main.nativeBounds
            let pxW = Int(max(nativeBounds.width, nativeBounds.height).rounded())
            let pxH = Int(min(nativeBounds.width, nativeBounds.height).rounded())
            sendControlMessage(.clientDisplayMetrics(widthPx: pxW, heightPx: pxH))

            if cfg.audioEnabled {
                audioPlayer.start(sampleRate: Double(audioSR), channels: UInt32(audioCh))
            } else {
                audioPlayer.stop()
            }

            self.state = .verifyingUDP("\(pathKind.rawValue) UDP 경로 확인 중...")
            transport.startUDP(address: activeTargetAddress, port: udpPort)

        case let .configSync(cfg, audioSR, audioCh):
            self.activeConfig = cfg
            if cfg.audioEnabled {
                audioPlayer.start(sampleRate: Double(audioSR), channels: UInt32(audioCh))
            } else {
                audioPlayer.stop()
            }

        case let .inputCaptureResult(inputID, captured, frameID):
            metrics.onInputCaptureResult(inputID: inputID, captured: captured, frameID: frameID)

        case let .pong(clientTs, serverTs, hostInFlightFrames):
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= clientTs {
                let rtt = Double(nowNs - clientTs) / 1_000_000.0
                metrics.updatePingPong(rttMs: rtt, hostTimestampNs: serverTs)
                let limit = InFlightFrameController.computeInFlightLimit(medianRTTMs: rtt, targetFPS: activeConfig.fps)
                hot.lock.withLock {
                    hot.reassembler.updateMaxBufferedFrames(forInFlightLimit: limit)
                    hot.hostReportedInFlightFrames = max(0, hostInFlightFrames)
                }
            } else {
                hot.lock.withLock {
                    hot.hostReportedInFlightFrames = max(0, hostInFlightFrames)
                }
            }

        case let .clipboardUpdate(text, originID):
            guard autoClipboardSyncEnabled, originID != clientDeviceID else { return }
            let hash = ClipboardSyncHelper.contentHash(text)
            guard hash != lastClipboardHash else { return }
            lastClipboardHash = hash
            UIPasteboard.general.string = text
            showClipboardNotice("맥북 클립보드 동기화됨")

        case let .disconnect(reason):
            authAborted = true
            secureSession.handleHostRejectionOrDisconnect(reason: reason)
            state = .failed(reason)
            disconnect(userInitiated: false)

        default:
            break
        }
    }

    nonisolated private func handleEncryptedMedia(_ ciphertext: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session,
              let plaintext = try? session.decryptMedia(ciphertext),
              let first = plaintext.first,
              let innerType = InnerPayloadType(rawValue: first) else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        metrics.recordPacketArrival(at: now)

        switch innerType {
        case .udpPathAck:
            let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
            guard let ackNonce = UDPProbeCodec.decodeNonce(from: body) else { return }
            let matched = hot.lock.withLock { () -> Bool in
                guard !hot.udpPathVerified, ackNonce == hot.expectedUDPProbeNonce else { return false }
                hot.udpPathVerified = true
                return true
            }
            if matched {
                Task { @MainActor in
                    self.udpVerifyTask?.cancel()
                    self.udpVerifyTask = nil
                    self.state = .connected
                    self.startTelemetryTimers()
                }
            }

        case .videoShard:
            guard let shard = VideoShardPacket.decodeInner(plaintext) else { return }
            hot.ackAccumulator.noteFrameObserved(shard.frameID)
            let result = hot.lock.withLock { () -> ReassemblyResult in
                return hot.reassembler.ingest(shard, now: now)
            }

            if let maxAbandoned = result.allAbandonedFrameIDs.max() {
                sendCumulativeUDPFrameAck(
                    frameID: maxAbandoned,
                    hostTimestampUs: 0,
                    flags: [.abandoned],
                    decodeQueueDepth: videoDecoder.pendingQueueDepth
                )
            }

            if let completedFrame = result.completedFrame {
                videoDecoder.decode(completedFrame, reassemblyMs: result.reassemblyMs, completedAt: now)
            }
            if result.shouldRequestKeyframe {
                requestKeyframeThrottled(now: now)
            }

        case .latestFrameNotice:
            let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
            guard let notice = LatestFrameNoticePacket.decodeBody(body) else { return }
            let res = hot.lock.withLock {
                hot.reassembler.reconcileLatestHostFrame(hostLatestFrameID: notice.latestFrameID, now: now)
            }
            if let maxDropped = res.allAbandonedFrameIDs.max() {
                sendCumulativeUDPFrameAck(
                    frameID: maxDropped,
                    hostTimestampUs: 0,
                    flags: [.abandoned],
                    decodeQueueDepth: videoDecoder.pendingQueueDepth
                )
            }
            if res.shouldRequestKeyframe {
                requestKeyframeThrottled(now: now)
            }

        case .audioFrame:
            if let audioPkt = AudioFramePacket.decodeInner(plaintext) {
                audioPlayer.enqueue(audioPkt)
            }

        default:
            break
        }
    }

    // MARK: - Media Outputs, Timers & Clipboard

    private func setupMediaOutputs() {
        let renderer = self.metalRenderer
        let metricsTracker = self.metrics
        let hotState = self.hot
        let decoder = self.videoDecoder

        videoDecoder.setOutputHandler { [weak self] pixelBuffer, meta in
            if let renderer {
                renderer.render(pixelBuffer: pixelBuffer, metadata: meta)
            } else {
                // Metal failed to initialize; still advance cumulative UDP ACK so host does not stall
                self?.sendCumulativeUDPFrameAck(
                    frameID: meta.frameID,
                    hostTimestampUs: meta.hostTimestampUs,
                    flags: [.abandoned],
                    decodeQueueDepth: decoder.pendingQueueDepth
                )
            }
        }

        videoDecoder.setAbortHandler { [weak self] abandonedIDs, hostTs, flags, shouldReqKey in
            guard let self else { return }
            if shouldReqKey {
                self.hot.lock.withLock {
                    self.hot.reassembler.markAwaitingKeyframe()
                }
            }
            if let maxID = abandonedIDs.max() {
                self.sendCumulativeUDPFrameAck(
                    frameID: maxID,
                    hostTimestampUs: hostTs,
                    flags: flags,
                    decodeQueueDepth: decoder.pendingQueueDepth
                )
            }
            if shouldReqKey {
                self.requestKeyframeThrottled(now: ProcessInfo.processInfo.systemUptime)
            }
        }

        renderer?.onFrameSuperseded = { [weak self] frameID, hostTs in
            self?.sendCumulativeUDPFrameAck(
                frameID: frameID,
                hostTimestampUs: hostTs,
                flags: [.superseded],
                decodeQueueDepth: decoder.pendingQueueDepth
            )
        }

        renderer?.onFramePresented = { [weak self] meta, presentedAt in
            let presentWaitMs = max(0, (presentedAt - meta.decodedAt) * 1_000.0)
            metricsTracker.onFramePresented(
                frameID: meta.frameID,
                ackedInputID: meta.ackedInputID,
                encodeMs: meta.encodeMs,
                reassemblyMs: meta.reassemblyMs,
                decodeMs: meta.decodeMs,
                presentWaitMs: presentWaitMs,
                hostTimestampUs: meta.hostTimestampUs,
                frameCompletedAt: meta.frameCompletedAt,
                presentedAt: presentedAt
            )
            hotState.lock.withLock {
                hotState.framesPresentedWindow += 1
                hotState.latestWidth = meta.width
                hotState.latestHeight = meta.height
            }
            self?.sendCumulativeUDPFrameAck(
                frameID: meta.frameID,
                hostTimestampUs: meta.hostTimestampUs,
                flags: [],
                decodeQueueDepth: decoder.pendingQueueDepth
            )
        }
    }

    nonisolated private func sendCumulativeUDPFrameAck(
        frameID: UInt32,
        hostTimestampUs: UInt64,
        flags: FrameAckFlags,
        decodeQueueDepth: Int
    ) {
        let depth = UInt8(min(255, max(0, decodeQueueDepth)))
        guard let ack = hot.ackAccumulator.markProcessed(
            frameID: frameID,
            hostTimestampUs: hostTimestampUs,
            flags: flags,
            decodeQueueDepth: depth
        ) else {
            return
        }
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session, let encrypted = try? session.encryptMedia(ack.encodeInner()) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    nonisolated private func requestKeyframeThrottled(now: TimeInterval) {
        if hot.keyframeScheduler.requestNow(now: now) {
            Task { @MainActor [weak self] in
                self?.requestKeyframeNow()
            }
        }
    }

    private func startTelemetryTimers() {
        pingTimer?.invalidate()
        sendControlMessage(.ping(clientTimestampNs: DispatchTime.now().uptimeNanoseconds))
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendControlMessage(.ping(clientTimestampNs: DispatchTime.now().uptimeNanoseconds))
            }
        }

        abrTimer?.invalidate()
        lastStatsDate = Date()
        abrTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.publishTelemetryAndABR()
            }
        }

        updateHUDRefreshTimer()

        // Periodically re-send the latest cumulative UDP ACK every 0.1s, poll stalled partial frames,
        // and retry lost/throttled keyframe requests every 0.25s while awaiting a keyframe.
        ackRetransmitTimer?.cancel()
        let retransmit = DispatchSource.makeTimerSource(queue: ackRetransmitQueue)
        retransmit.schedule(deadline: .now() + 0.1, repeating: 0.1)
        retransmit.setEventHandler { [weak self] in
            self?.retransmitLatestUDPFrameAckIfNeeded()
            self?.pollStalledReassemblyFrames()
            self?.pollKeyframeRequestRetry()
        }
        retransmit.resume()
        ackRetransmitTimer = retransmit
    }

    nonisolated private func pollStalledReassemblyFrames() {
        let verified = hot.lock.withLock { hot.udpPathVerified }
        guard verified else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let res = hot.lock.withLock { hot.reassembler.pollStalledFrames(now: now) }
        if let maxDropped = res.allAbandonedFrameIDs.max() {
            sendCumulativeUDPFrameAck(
                frameID: maxDropped,
                hostTimestampUs: 0,
                flags: [.abandoned],
                decodeQueueDepth: videoDecoder.pendingQueueDepth
            )
        }
        if res.shouldRequestKeyframe {
            requestKeyframeThrottled(now: now)
        }
    }

    nonisolated private func pollKeyframeRequestRetry() {
        let verified = hot.lock.withLock { hot.udpPathVerified }
        guard verified else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let (awaitingReasm, receivingKey) = hot.lock.withLock {
            (hot.reassembler.isAwaitingKeyframe, hot.reassembler.isReceivingKeyframe(now: now))
        }
        let awaitingAny = awaitingReasm || videoDecoder.isAwaitingKeyframe
        if hot.keyframeScheduler.pollRetry(isAwaitingKeyframe: awaitingAny, isReceivingKeyframe: receivingKey, now: now) {
            Task { @MainActor [weak self] in
                self?.requestKeyframeNow()
            }
        }
    }

    nonisolated private func retransmitLatestUDPFrameAckIfNeeded() {
        let (session, verified) = hot.lock.withLock { (hot.e2eeSession, hot.udpPathVerified) }
        guard verified, let session else { return }
        let depth = UInt8(min(255, max(0, videoDecoder.pendingQueueDepth)))
        guard let ack = hot.ackAccumulator.latestAckForRetransmit(decodeQueueDepth: depth) else { return }
        guard let encrypted = try? session.encryptMedia(ack.encodeInner()) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }

    private func publishTelemetryAndABR() {
        let now = Date()
        let elapsed = max(0.1, now.timeIntervalSince(lastStatsDate))
        lastStatsDate = now

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let (frames, bytes, lossStats, fecCount) = hot.lock.withLock { () -> (Int, Int, (lossRate: Double, sampleCount: Int), Int) in
            let f = hot.framesPresentedWindow
            let b = hot.bytesReceivedWindow
            hot.framesPresentedWindow = 0
            hot.bytesReceivedWindow = 0
            return (f, b, hot.reassembler.recentLossStats(now: nowUptime), hot.reassembler.totalFECRecoveries)
        }
        let presentedID = hot.ackAccumulator.latestProcessedFrameID

        latestFPS = Double(frames) / elapsed
        latestBitrateMbps = (Double(bytes) * 8.0) / (elapsed * 1_000_000.0)
        metrics.checkPendingStall()
        refreshHUDSnapshot()

        sendControlMessage(.abrFeedback(
            rttMs: hudState.snapshot.rttMs,
            lossRate: lossStats.lossRate,
            receivedFPS: latestFPS,
            decodeMs: hudState.snapshot.decodeMs,
            fecRecovered: fecCount,
            lastPresentedFrameID: presentedID,
            lossSampleCount1s: lossStats.sampleCount
        ))
    }

    private func refreshHUDSnapshot() {
        let (hostInFlight, w, h) = hot.lock.withLock {
            (hot.hostReportedInFlightFrames, hot.latestWidth, hot.latestHeight)
        }
        let inFlight = max(hostInFlight, hot.ackAccumulator.localPendingCount)
        hudState.snapshot = metrics.snapshot(
            pathKind: activePathKind,
            inFlightFrames: inFlight,
            fps: latestFPS,
            bitrateMbps: latestBitrateMbps,
            codec: activeConfig.codec,
            width: w,
            height: h
        )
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
            state = .reconnecting(attempt: attempt)
            let delaySec = min(8.0, pow(1.8, Double(attempt - 1)))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                guard let self, !self.userRequestedDisconnect else { return }
                self.startConnectionAttempt(host: host)
            }
        } else {
            state = .failed(reason)
            disconnect(userInitiated: false)
        }
    }

    private func setupNetworkPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .reconnecting = self.state, let host = self.activeHost, !self.userRequestedDisconnect {
                    self.startConnectionAttempt(host: host)
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func setupClipboardObservers() {
        // Step 5 (Spec 8.7): iPad -> Mac clipboard is ONLY pushed on explicit button press (`pushLocalClipboardNow()`).
        // Zero automatic UIPasteboard.changedNotification / didBecomeActive clipboard push!
        let o1 = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.releaseAllRemoteInputs() }
        }
        let o2 = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.releaseAllRemoteInputs()
                self?.unlockPolicy.didEnterBackground()
            }
        }
        let o3 = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Returning after >= 10 minutes away (including sleep): wipe RAM key cache, disconnect any live session, and re-authenticate!
                if self.secureSession.handleForegroundReturn(unlockPolicy: self.unlockPolicy) {
                    self.unlockedKeyCache.removeAll()
                    self.activeAuthKeyData = nil
                    let hadLiveConnection: Bool
                    switch self.state {
                    case .connected, .connecting, .authenticating, .verifyingUDP, .reconnecting:
                        hadLiveConnection = true
                    case .idle, .failed:
                        hadLiveConnection = false
                    }
                    if hadLiveConnection {
                        self.authAborted = true
                        self.disconnect(userInitiated: false)
                        if let host = self.activeHost, let settings = self.activeSettings {
                            self.connect(host: host, settings: settings)
                        } else {
                            self.state = .idle
                        }
                    }
                }
            }
        }
        notificationObservers = [o1, o2, o3]
    }

    private func showClipboardNotice(_ text: String) {
        clipboardNotice = text
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self.clipboardNotice == text { self.clipboardNotice = nil }
        }
    }

    private func sendControlMessage(_ msg: ControlMessage) {
        guard let inner = try? msg.encodeInner() else { return }
        sendEncryptedControl(inner)
    }

    private func sendEncryptedControl(_ inner: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session, let encrypted = try? session.encryptControl(inner) else { return }
        transport.sendTCP(OuterPacket(type: .encryptedControl, payload: encrypted))
    }

    private func sendEncryptedUDP(_ inner: Data) {
        let session = hot.lock.withLock { hot.e2eeSession }
        guard let session, let encrypted = try? session.encryptMedia(inner) else { return }
        transport.sendUDP(OuterPacket(type: .encryptedMedia, payload: encrypted))
    }
}
