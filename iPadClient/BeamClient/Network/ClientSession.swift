import Foundation
import UIKit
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

/// Lock-protected telemetry counters shared between background media threads and `@MainActor` UI.
private final class ClientTelemetryCounters: @unchecked Sendable {
    let lock = NSLock()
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

/// iPadOS observable session facade coordinating UI state, Touch ID key unlock, `ClientConnection`,
/// `ClientStreamReceiver`, `ClientClipboardSync`, and HUD measurement telemetry.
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
    /// so `RemoteInputSurfaceView` commits and resets any active Korean soft-keyboard IME buffer first.
    public var onBeforeNonTextInput: (() -> Void)?
    /// Hook invoked when the app resigns active so `RemoteInputSurfaceView` clears local drag/key timers alongside a single remote release.
    public var onResetLocalInputState: (() -> Void)?

    private let connection: ClientConnection
    private let clipboardSync = ClientClipboardSync()
    private nonisolated let unlockPolicy = BiometricUnlockPolicy()
    private nonisolated let streamReceiver = ClientStreamReceiver(maxBufferedFrames: 20)
    private nonisolated let audioPlayer = AudioDecoderPlayer()
    private nonisolated let metrics = LatencyMetricsTracker()
    private nonisolated let counters = ClientTelemetryCounters()
    private nonisolated let inputRoutePolicy = InputRoutePolicy()

    private weak var activeSettings: ClientSettingsStore?
    /// Volatile RAM cache of Touch ID-unlocked 256-bit keys; wiped automatically on >= 10 min background absence.
    private var unlockedKeyCache: [UUID: Data] = [:]
    private var clientDeviceID: String = ""
    private var autoClipboardSyncEnabled: Bool = true
    private var connectAuthTask: Task<Void, Never>?

    private var mouseMoveSeq: UInt32 = 0
    private var inputIDCounter: UInt32 = 0
    private var latestFPS: Double = 0
    private var latestBitrateMbps: Double = 0
    private var lastStatsDate = Date()

    private var pingTimer: Timer?
    private var abrTimer: Timer?
    private var hudRefreshTimer: Timer?
    private var isHUDVisible: Bool = false
    private var ackRetransmitTimer: DispatchSourceTimer?
    private let ackRetransmitQueue = DispatchQueue(label: "com.beamdesk.ipad.ackretransmit", qos: .userInteractive)
    private var notificationObservers: [NSObjectProtocol] = []

    public init(
        transport: any ClientTransportLayer = DirectClientTransport(),
        keyStore: any ClientDeviceKeyStorage = iOSClientKeychainAdapter()
    ) {
        self.connection = ClientConnection(transport: transport, keyStore: keyStore)
        do {
            self.metalRenderer = try MetalVideoRenderer(transformState: transformState)
            self.metalRendererError = nil
        } catch {
            self.metalRenderer = nil
            self.metalRendererError = error.localizedDescription
        }
        setupConnectionCallbacks()
        setupMediaOutputs()
        setupLifecycleObservers()
    }

    deinit {
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func connect(host: SavedHost, settings: ClientSettingsStore, oneTimePairingKey: Data? = nil) {
        disconnect(userInitiated: false)
        self.activeSettings = settings
        self.hostName = host.name
        self.clientDeviceID = settings.clientDeviceID
        self.autoClipboardSyncEnabled = settings.autoClipboardSync
        self.metrics.reset()
        self.hudState.snapshot = MeasurementHUDSnapshot()

        // 1. Fresh single-use QR scan: authenticate immediately with the ephemeral 256-bit QR key
        if let qrKey = oneTimePairingKey, qrKey.count == PairingKeyCodec.keyByteLength {
            UIApplication.shared.isIdleTimerDisabled = true
            connection.beginConnect(
                host: host,
                clientDeviceID: settings.clientDeviceID,
                autoReconnect: settings.autoReconnect,
                authMode: .pairing,
                authKeyData: qrKey
            )
            return
        }

        // 2. Registered host: protect Keychain key with Touch ID / iPad passcode on fresh launch or >= 10 min absence.
        //    Short disconnects while already unlocked reuse the volatile RAM copy without re-prompting.
        if !unlockPolicy.requiresAuthentication(), let cachedKey = unlockedKeyCache[host.id] {
            UIApplication.shared.isIdleTimerDisabled = true
            connection.beginConnect(
                host: host,
                clientDeviceID: settings.clientDeviceID,
                autoReconnect: settings.autoReconnect,
                authMode: .registered,
                authKeyData: cachedKey
            )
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
            UIApplication.shared.isIdleTimerDisabled = true
            self.connection.beginConnect(
                host: host,
                clientDeviceID: settings.clientDeviceID,
                autoReconnect: settings.autoReconnect,
                authMode: .registered,
                authKeyData: keyData
            )
        }
    }

    public func disconnect(userInitiated: Bool = true) {
        connectAuthTask?.cancel()
        connectAuthTask = nil

        pingTimer?.invalidate(); pingTimer = nil
        abrTimer?.invalidate(); abrTimer = nil
        hudRefreshTimer?.invalidate(); hudRefreshTimer = nil
        ackRetransmitTimer?.cancel(); ackRetransmitTimer = nil

        connection.disconnect(userInitiated: userInitiated)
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
        counters.lock.withLock {
            counters.hostReportedInFlightFrames = 0
            counters.framesPresentedWindow = 0
            counters.bytesReceivedWindow = 0
        }
        streamReceiver.reset()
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
        // Never transmit input before mutual auth + UDP verification complete.
        guard state == .connected, connection.secureSession.isAuthenticated else { return }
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
            _ = connection.secureSession.sendInputPacket(inner, overUDP: true)
        case .orderedTCP:
            _ = connection.secureSession.sendInputPacket(inner, overUDP: false)
        }
    }

    /// Instructs Mac to release every held mouse button and keyboard key immediately (e.g. when app goes to background).
    public func releaseAllRemoteInputs() {
        inputRoutePolicy.reset()
        guard state == .connected else { return }
        connection.sendControlMessage(.releaseAllInputs)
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
        connection.sendControlMessage(.updateConfigPatch(patch))
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        let patch = preset.patch()
        activeConfig = patch.applied(to: activeConfig)
        connection.sendControlMessage(.updateConfigPatch(patch))
    }

    public func selectDisplay(_ displayID: UInt32) {
        guard activeConfig.displayID != displayID else { return }
        activeConfig.displayID = displayID
        connection.sendControlMessage(.updateConfigPatch(StreamConfigPatch(displayID: displayID)))
    }

    public func requestKeyframeNow() {
        connection.sendControlMessage(.requestKeyframe)
    }

    public func pushLocalClipboardNow() {
        if let notice = clipboardSync.pushLocalClipboard(
            isConnected: state == .connected,
            clientDeviceID: clientDeviceID,
            secureSession: connection.secureSession
        ) {
            showClipboardNotice(notice)
        }
    }

    // MARK: - Connection Wiring & Control Dispatch

    private func setupConnectionCallbacks() {
        let countersRef = self.counters
        let metricsTracker = self.metrics
        let receiver = self.streamReceiver

        connection.onStateChanged = { [weak self] newState in
            self?.state = newState
            self?.updateHUDRefreshTimer()
        }
        connection.onResetMediaPipeline = { [weak self] in
            self?.resetMediaPipelineForNewSession()
        }
        connection.onControlMessage = { [weak self] msg in
            self?.handleControlMessage(msg)
        }
        connection.onUDPVerifiedConnected = { [weak self] in
            self?.startTelemetryTimers()
        }
        connection.setHotPathHandlers(
            onEncryptedMedia: { ciphertext in
                receiver.ingestEncryptedMedia(ciphertext)
            },
            onBytesTransferred: { rx, tx in
                metricsTracker.recordBytes(rx: rx, tx: tx)
                if rx > 0 {
                    countersRef.lock.withLock { countersRef.bytesReceivedWindow += rx }
                }
            }
        )
        connection.requiresReauthentication = { [weak self] in
            self?.unlockPolicy.requiresAuthentication() ?? true
        }
        connection.onRequestReauthentication = { [weak self] host in
            guard let self else { return }
            if let settings = self.activeSettings {
                self.connect(host: host, settings: settings, oneTimePairingKey: nil)
            } else {
                self.state = .failed("Touch ID 또는 iPad 암호 인증이 필요합니다.")
            }
        }
    }

    private func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .hostInfo(name, displayList, cfg, audioSR, audioCh, udpPort, pathKind, grantedKey):
            self.hostName = name
            self.displays = displayList
            self.activeConfig = cfg
            self.connection.setActivePathKind(pathKind)
            self.connection.resetReconnectAttempts()

            if let host = connection.activeHost,
               let decodedKey = connection.secureSession.confirmHostInfoAuthenticated(hostID: host.id, grantedDeviceKey: grantedKey) {
                self.unlockPolicy.markUnlocked()
                self.unlockedKeyCache[host.id] = decodedKey
                self.securityAlertBanner = connection.secureSession.lastKeySaveError
                if let err = connection.secureSession.lastKeySaveError {
                    NSLog("[BeamClient] Keychain key save failed: %@", err)
                } else {
                    self.activeSettings?.markDeviceKeyRegistered(for: host.id)
                }
            } else if let host = connection.activeHost {
                _ = connection.secureSession.confirmHostInfoAuthenticated(hostID: host.id, grantedDeviceKey: nil)
                self.securityAlertBanner = nil
            }

            let nativeBounds = UIScreen.main.nativeBounds
            let pxW = Int(max(nativeBounds.width, nativeBounds.height).rounded())
            let pxH = Int(min(nativeBounds.width, nativeBounds.height).rounded())
            connection.sendControlMessage(.clientDisplayMetrics(widthPx: pxW, heightPx: pxH))

            if cfg.audioEnabled {
                audioPlayer.start(sampleRate: Double(audioSR), channels: UInt32(audioCh))
            } else {
                audioPlayer.stop()
            }

            connection.startUDP(port: udpPort, pathKind: pathKind)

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
                let limit = InFlightFrameController.computeInFlightLimit(baseRTTMs: rtt, targetFPS: activeConfig.fps)
                streamReceiver.updateMaxBufferedFrames(forInFlightLimit: limit)
            }
            counters.lock.withLock {
                counters.hostReportedInFlightFrames = max(0, hostInFlightFrames)
            }

        case let .clipboardUpdate(text, originID):
            if let notice = clipboardSync.applyRemoteClipboard(
                text: text,
                originID: originID,
                localDeviceID: clientDeviceID,
                autoSyncEnabled: autoClipboardSyncEnabled
            ) {
                showClipboardNotice(notice)
            }

        case let .disconnect(reason):
            connection.handleHostDisconnectMessage(reason: reason)
            inputRoutePolicy.reset()
            audioPlayer.stop()

        default:
            break
        }
    }

    // MARK: - Media Outputs, Timers & Lifecycle

    private func setupMediaOutputs() {
        let renderer = self.metalRenderer
        let metricsTracker = self.metrics
        let countersRef = self.counters
        let receiver = self.streamReceiver
        let conn = self.connection
        let audio = self.audioPlayer

        receiver.sessionProvider = {
            conn.currentE2EESession
        }
        receiver.sendEncryptedUDP = { packet in
            conn.transport.sendUDP(packet)
        }
        receiver.onPacketArrival = { now in
            metricsTracker.recordPacketArrival(at: now)
        }
        receiver.onAudioFrame = { audioPkt in
            audio.enqueue(audioPkt)
        }
        receiver.onUDPPathAck = { ackNonce in
            conn.handleUDPPathAckNonce(ackNonce)
        }
        receiver.onRequestKeyframe = { [weak self] in
            Task { @MainActor [weak self] in
                self?.requestKeyframeNow()
            }
        }
        receiver.onDecodedFrame = { pixelBuffer, meta in
            if let renderer {
                renderer.render(pixelBuffer: pixelBuffer, metadata: meta)
            } else {
                receiver.markFramePresented(frameID: meta.frameID, hostTimestampUs: meta.hostTimestampUs, flags: [.abandoned])
            }
        }

        renderer?.onFrameSuperseded = { frameID, hostTs in
            receiver.markFrameSuperseded(frameID: frameID, hostTimestampUs: hostTs)
        }

        renderer?.onFramePresented = { meta, presentedAt in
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
            countersRef.lock.withLock {
                countersRef.framesPresentedWindow += 1
                countersRef.latestWidth = meta.width
                countersRef.latestHeight = meta.height
            }
            receiver.markFramePresented(frameID: meta.frameID, hostTimestampUs: meta.hostTimestampUs)
        }
    }

    private func startTelemetryTimers() {
        pingTimer?.invalidate()
        connection.sendControlMessage(.ping(clientTimestampNs: DispatchTime.now().uptimeNanoseconds))
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.connection.sendControlMessage(.ping(clientTimestampNs: DispatchTime.now().uptimeNanoseconds))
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

        ackRetransmitTimer?.cancel()
        let retransmit = DispatchSource.makeTimerSource(queue: ackRetransmitQueue)
        retransmit.schedule(deadline: .now() + 0.1, repeating: 0.1)
        let conn = self.connection
        let receiver = self.streamReceiver
        retransmit.setEventHandler {
            receiver.pollPeriodicMaintenance(isPathVerified: conn.isUDPPathVerified)
        }
        retransmit.resume()
        ackRetransmitTimer = retransmit
    }

    private func publishTelemetryAndABR() {
        let now = Date()
        let elapsed = max(0.1, now.timeIntervalSince(lastStatsDate))
        lastStatsDate = now

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let (frames, bytes) = counters.lock.withLock { () -> (Int, Int) in
            let f = counters.framesPresentedWindow
            let b = counters.bytesReceivedWindow
            counters.framesPresentedWindow = 0
            counters.bytesReceivedWindow = 0
            return (f, b)
        }
        let lossStats = streamReceiver.recentLossStats(now: nowUptime)
        let fecCount = streamReceiver.totalFECRecoveries
        let presentedID = streamReceiver.latestProcessedFrameID

        latestFPS = Double(frames) / elapsed
        latestBitrateMbps = (Double(bytes) * 8.0) / (elapsed * 1_000_000.0)
        metrics.checkPendingStall()
        refreshHUDSnapshot()

        connection.sendControlMessage(.abrFeedback(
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
        let (hostInFlight, w, h) = counters.lock.withLock {
            (counters.hostReportedInFlightFrames, counters.latestWidth, counters.latestHeight)
        }
        let inFlight = max(hostInFlight, streamReceiver.localPendingCount)
        hudState.snapshot = metrics.snapshot(
            pathKind: connection.activePathKind,
            inFlightFrames: inFlight,
            fps: latestFPS,
            bitrateMbps: latestBitrateMbps,
            codec: activeConfig.codec,
            width: w,
            height: h
        )
    }

    private func setupLifecycleObservers() {
        let o1 = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onResetLocalInputState?()
                self?.releaseAllRemoteInputs()
            }
        }
        let o2 = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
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
                // Returning after >= 10 minutes away (including sleep): wipe RAM key cache, disconnect live session, and re-authenticate.
                if self.connection.secureSession.handleForegroundReturn(unlockPolicy: self.unlockPolicy) {
                    self.unlockedKeyCache.removeAll()
                    self.connection.clearCachedAuthKey()
                    let hadLiveConnection: Bool
                    switch self.state {
                    case .connected, .connecting, .authenticating, .verifyingUDP, .reconnecting:
                        hadLiveConnection = true
                    case .idle, .failed:
                        hadLiveConnection = false
                    }
                    if hadLiveConnection {
                        self.connection.markAuthAborted()
                        self.disconnect(userInitiated: false)
                        if let host = self.connection.activeHost, let settings = self.activeSettings {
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
}
