import Foundation
import UIKit
import LocalAuthentication
import BeamCore
import BeamMedia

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
    @Published public private(set) var state: ClientLinkMachine.Status = .idle
    @Published public var hostName: String = ""
    @Published public var displays: [DisplayInfo] = []
    @Published public var activeConfig: StreamConfig = StreamConfig.codingDefault()
    @Published public var isAudioMuted: Bool = false {
        didSet { audioPlayer.setMuted(isAudioMuted) }
    }
    @Published public var clipboardNotice: String? = nil
    @Published public var securityAlertBanner: String? = nil
    /// Why the Mac cannot send a picture right now.
    @Published public private(set) var hostNotice: String? = nil
    @Published public private(set) var metalRendererError: String? = nil
    /// While the prompt window is open, the keyboard writes there and not on the Mac.
    @Published public var isPromptOpen = false

    private(set) lazy var promptComposer = PromptComposer(
        send: { [weak self] message in
            guard let self, self.state.isConnected else { return }
            self.connection.send(message)
        },
        onPasted: { [weak self] in self?.isPromptOpen = false }
    )
    public let hudState = ClientHUDState()
    public nonisolated let transformState = ViewportTransformState()
    public let metalRenderer: MetalVideoRenderer?
    /// Synchronous hook invoked before non-text input (click, drag, arrow, shortcut, virtual bar)
    /// so `RemoteInputSurfaceView` commits and resets any active Korean soft-keyboard IME buffer first.
    public var onBeforeNonTextInput: (() -> Void)?
    /// Hook invoked when the app resigns active so `RemoteInputSurfaceView` clears local drag/key timers alongside a single remote release.
    public var onResetLocalInputState: (() -> Void)?

    private let connection: ClientConnection
    private var networkWatcher: NetworkWatcher?
    private let clipboardSync = ClientClipboardSync()
    private let unlockPolicy = BiometricUnlockPolicy()
    private nonisolated let streamReceiver = ClientStreamReceiver(maxBufferedFrames: 20)
    private nonisolated let audioPlayer = AudioDecoderPlayer()
    private nonisolated let metrics = LatencyMetricsTracker()
    private nonisolated let counters = ClientTelemetryCounters()
    private nonisolated let inputRoutePolicy = InputRoutePolicy()

    private var activeHost: SavedHost?
    private weak var activeSettings: ClientSettingsStore?
    /// The key of a scanned QR code, kept until the Mac has replaced it with a permanent one, so that a failed first
    /// attempt can be repeated without scanning again.
    private var unusedPairingKey: Data?
    /// Keys unlocked with Touch ID, only in memory; wiped after 10 minutes in the background.
    private var unlockedKeyCache: [UUID: Data] = [:]
    private var needsUnlockWhenActive = false
    private var clientDeviceID: String = ""
    private var autoClipboardSyncEnabled: Bool = true
    private var connectAuthTask: Task<Void, Never>?

    private var mouseMoveSeq: UInt32 = 0
    private var inputIDCounter: UInt32 = 0
    private var latestFPS: Double = 0
    private var latestBitrateMbps: Double = 0
    private var lastStatsDate = Date()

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
        self.connection = ClientConnection(
            transport: transport,
            keyStore: keyStore,
            unlockPolicy: unlockPolicy,
            deviceName: UIDevice.current.name
        )
        do {
            self.metalRenderer = try Self.makeRenderer(
                transformState: transformState,
                receiver: streamReceiver,
                metrics: metrics,
                counters: counters
            )
            self.metalRendererError = nil
        } catch {
            self.metalRenderer = nil
            self.metalRendererError = error.localizedDescription
        }
        setupConnectionCallbacks()
        setupMediaOutputs()
        setupLifecycleObservers()
        networkWatcher = NetworkWatcher { [weak self] snapshot in
            self?.connection.networkChanged(snapshot)
        }
    }

    deinit {
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func connect(host: SavedHost, settings: ClientSettingsStore, oneTimePairingKey: Data? = nil) {
        connectAuthTask?.cancel()
        connectAuthTask = nil
        activeHost = host
        activeSettings = settings
        unusedPairingKey = oneTimePairingKey
        hostName = host.name
        clientDeviceID = settings.clientDeviceID
        autoClipboardSyncEnabled = settings.autoClipboardSync
        metrics.reset()
        hudState.snapshot = MeasurementHUDSnapshot()
        metalRenderer?.reset()

        if let oneTimePairingKey {
            openConnection(to: host, key: oneTimePairingKey, isPairing: true)
        } else if !unlockPolicy.requiresAuthentication(), let key = unlockedKeyCache[host.id] {
            openConnection(to: host, key: key, isPairing: false)
        } else if KeychainStore.hasStoredDeviceKey(for: host.id) {
            state = .idle
            connectAuthTask = Task { [weak self] in
                await self?.unlockAndConnect(to: host)
            }
        } else {
            state = .failed("이 iPad에 등록된 접속 키가 없습니다. 맥의 BeamDesk에서 QR을 띄우고 스캔해 주세요.")
        }
    }

    /// Connects to the same Mac again after a failure.
    public func reconnect() {
        guard let activeHost, let activeSettings else { return }
        connect(host: activeHost, settings: activeSettings, oneTimePairingKey: unusedPairingKey)
    }

    public func disconnect() {
        connectAuthTask?.cancel()
        connectAuthTask = nil
        unusedPairingKey = nil
        needsUnlockWhenActive = false
        isPromptOpen = false
        connection.stop()
        state = .idle
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func unlockAndConnect(to host: SavedHost) async {
        let context = LAContext()
        context.localizedFallbackTitle = "iPad 암호 사용"
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
            do {
                _ = try await context.evaluatePolicy(
                    .deviceOwnerAuthentication,
                    localizedReason: "맥에 접속하는 키를 꺼내려면 Touch ID 또는 iPad 암호가 필요합니다."
                )
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed("잠금 해제가 취소되었습니다.")
                return
            }
        }
        guard !Task.isCancelled else { return }
        guard let key = KeychainStore.loadDeviceKeyData(for: host.id, authContext: context) else {
            state = .failed("저장된 접속 키를 꺼내지 못했습니다. 다시 시도해도 안 되면 QR로 다시 페어링해 주세요.")
            return
        }
        unlockPolicy.markUnlocked()
        unlockedKeyCache[host.id] = key
        openConnection(to: host, key: key, isPairing: false)
    }

    private func openConnection(to host: SavedHost, key: Data, isPairing: Bool) {
        connection.connect(
            to: ConnectTarget(
                directHost: host.directHost,
                tailscaleHost: host.tailscaleHost,
                port: host.port,
                mode: host.connectionMode,
                isPairing: isPairing
            ),
            hostID: host.id,
            clientDeviceID: clientDeviceID,
            authKey: key
        )
    }

    /// Clears everything that counts frames, because every login starts a new frame numbering. The last picture
    /// stays on screen until the new session has one.
    private func resetForNewLogin() {
        counters.lock.withLock {
            counters.hostReportedInFlightFrames = 0
            counters.framesPresentedWindow = 0
            counters.bytesReceivedWindow = 0
        }
        streamReceiver.reset()
        metalRenderer?.dropPendingFrame()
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
        if visible && state.isConnected {
            refreshHUDSnapshot()
        }
    }

    private func updateHUDRefreshTimer() {
        guard isHUDVisible && state.isConnected else {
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
        guard state.isConnected, connection.secureSession.isAuthenticated else { return }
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
        guard state.isConnected else { return }
        connection.send(.releaseAllInputs)
    }

    /// How many Mac points one point of the unzoomed picture covers.
    func macPointsPerViewPoint(in viewSize: CGSize) -> CGFloat {
        let shown = displays.first { $0.id == activeConfig.displayID } ?? displays.first(where: \.isMain)
        guard let shown, shown.scaleFactor > 0, viewSize.width > 0 else { return 1 }
        let pictureWidth = viewSize.width * CGFloat(transformState.metalUniforms(drawableSize: viewSize).scale.x)
        return pictureWidth > 0 ? CGFloat(Double(shown.width) / shown.scaleFactor) / pictureWidth : 1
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
        connection.send(.updateConfigPatch(patch))
    }

    public func applyQualityPreset(_ preset: QualityPreset) {
        let patch = preset.patch()
        activeConfig = patch.applied(to: activeConfig)
        connection.send(.updateConfigPatch(patch))
    }

    public func selectDisplay(_ displayID: UInt32) {
        guard activeConfig.displayID != displayID else { return }
        activeConfig.displayID = displayID
        connection.send(.updateConfigPatch(StreamConfigPatch(displayID: displayID)))
    }

    public func requestKeyframeNow() {
        connection.send(.requestKeyframe)
    }

    public func pushLocalClipboardNow() {
        if let notice = clipboardSync.pushLocalClipboard(
            isConnected: state.isConnected,
            clientDeviceID: clientDeviceID,
            secureSession: connection.secureSession
        ) {
            showClipboardNotice(notice)
        }
    }

    // MARK: - Connection Wiring & Control Dispatch

    private func setupConnectionCallbacks() {
        connection.onStatusChanged = { [weak self] status in
            self?.connectionStatusChanged(to: status)
        }
        connection.onSessionReset = { [weak self] in
            self?.resetForNewLogin()
        }
        connection.onControlMessage = { [weak self] msg in
            self?.handleControlMessage(msg)
        }
        connection.onDeviceKeyGranted = { [weak self] key in
            self?.deviceKeyGranted(key)
        }

        let counters = self.counters
        let metrics = self.metrics
        let receiver = self.streamReceiver
        connection.transport.onUDPDatagram = { packet in
            if packet.type == .encryptedMedia { receiver.ingestEncryptedMedia(packet.payload) }
        }
        connection.transport.onBytesTransferred = { rx, tx in
            metrics.recordBytes(rx: rx, tx: tx)
            if rx > 0 {
                counters.lock.withLock { counters.bytesReceivedWindow += rx }
            }
        }
    }

    private func connectionStatusChanged(to status: ClientLinkMachine.Status) {
        let wasConnected = state.isConnected
        state = status
        if status.isConnected, !wasConnected {
            startTelemetryTimers()
            // The system may have thrown the picture away while the app was in the background.
            metalRenderer?.requestRedraw()
            promptComposer.connected()
        } else if wasConnected, !status.isConnected {
            stopTelemetryTimers()
            inputRoutePolicy.reset()
            onResetLocalInputState?()
            audioPlayer.stop()
            hostNotice = nil
        }
        switch status {
        case .idle, .failed: UIApplication.shared.isIdleTimerDisabled = false
        default: UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    private func deviceKeyGranted(_ key: Data) {
        guard let activeHost else { return }
        unusedPairingKey = nil
        unlockPolicy.markUnlocked()
        unlockedKeyCache[activeHost.id] = key
        securityAlertBanner = connection.secureSession.lastKeySaveError
        if securityAlertBanner == nil {
            activeSettings?.markDeviceKeyRegistered(for: activeHost.id)
        }
    }

    private func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .hostInfo(name, displayList, cfg, audioSR, audioCh, _, _, _):
            hostName = name
            displays = displayList
            let nativeBounds = UIScreen.main.nativeBounds
            connection.send(.clientDisplayMetrics(
                widthPx: Int(max(nativeBounds.width, nativeBounds.height).rounded()),
                heightPx: Int(min(nativeBounds.width, nativeBounds.height).rounded())
            ))
            applyHostConfig(cfg, audioSampleRate: audioSR, audioChannels: audioCh)

        case let .configSync(cfg, audioSR, audioCh):
            applyHostConfig(cfg, audioSampleRate: audioSR, audioChannels: audioCh)

        case let .hostNotice(text):
            hostNotice = text

        case let .inputCaptureResult(inputID, captured, frameID):
            metrics.onInputCaptureResult(inputID: inputID, captured: captured, frameID: frameID)

        case let .clipboardUpdate(text, originID):
            if let notice = clipboardSync.applyRemoteClipboard(
                text: text,
                originID: originID,
                localDeviceID: clientDeviceID,
                autoSyncEnabled: autoClipboardSyncEnabled
            ) {
                showClipboardNotice(notice)
            }

        case let .pasteResult(id, failure):
            promptComposer.received(answerTo: id, failure: failure)

        default:
            break
        }
    }

    private func applyHostConfig(_ config: StreamConfig, audioSampleRate: Int, audioChannels: Int) {
        activeConfig = config
        if config.audioEnabled {
            audioPlayer.start(sampleRate: Double(audioSampleRate), channels: UInt32(audioChannels))
        } else {
            audioPlayer.stop()
        }
    }

    // MARK: - Media Outputs, Timers & Lifecycle

    private func setupMediaOutputs() {
        let renderer = self.metalRenderer
        let metrics = self.metrics
        let counters = self.counters
        let receiver = self.streamReceiver
        let conn = self.connection
        let audio = self.audioPlayer

        receiver.sessionProvider = {
            conn.secureSession.currentSession
        }
        receiver.sendEncryptedUDP = { packet in
            conn.transport.sendUDP(packet)
        }
        receiver.onPacketArrival = { now in
            conn.heardFromMac(at: now)
            metrics.recordPacketArrival(at: now)
        }
        receiver.onAudioFrame = { audioPkt in
            audio.enqueue(audioPkt)
        }
        receiver.onUDPPathAck = { ackNonce in
            conn.udpProbeAnswered(nonce: ackNonce)
        }
        receiver.onLinkPong = { pong, now in
            let rttMs = conn.linkPongReceived(pong, at: now)
            metrics.updatePingPong(rttMs: rttMs, hostTimestampNs: pong.hostTimeUs * 1_000, clientReceiveAt: now)
            receiver.updateMaxBufferedFrames(
                forInFlightLimit: InFlightFrameController.computeInFlightLimit(baseRTTMs: rttMs, targetFPS: StreamLimits.maxFPS)
            )
            counters.lock.withLock { counters.hostReportedInFlightFrames = Int(pong.inFlightFrames) }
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
    }

    private static func makeRenderer(
        transformState: ViewportTransformState,
        receiver: ClientStreamReceiver,
        metrics: LatencyMetricsTracker,
        counters: ClientTelemetryCounters
    ) throws -> MetalVideoRenderer {
        try MetalVideoRenderer(
            transformState: transformState,
            onFramePresented: { meta, presentedAt in
                metrics.onFramePresented(
                    frameID: meta.frameID,
                    ackedInputID: meta.ackedInputID,
                    encodeMs: meta.encodeMs,
                    reassemblyMs: meta.reassemblyMs,
                    decodeMs: meta.decodeMs,
                    presentWaitMs: max(0, (presentedAt - meta.decodedAt) * 1_000),
                    hostTimestampUs: meta.hostTimestampUs,
                    frameCompletedAt: meta.frameCompletedAt,
                    presentedAt: presentedAt
                )
                counters.lock.withLock {
                    counters.framesPresentedWindow += 1
                    counters.latestWidth = meta.width
                    counters.latestHeight = meta.height
                }
                receiver.markFramePresented(frameID: meta.frameID, hostTimestampUs: meta.hostTimestampUs)
            },
            onFrameSuperseded: { frameID, hostTimestampUs in
                receiver.markFrameSuperseded(frameID: frameID, hostTimestampUs: hostTimestampUs)
            }
        )
    }

    private func startTelemetryTimers() {
        stopTelemetryTimers()
        lastStatsDate = Date()
        abrTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.publishTelemetryAndABR()
            }
        }

        updateHUDRefreshTimer()

        let retransmit = DispatchSource.makeTimerSource(queue: ackRetransmitQueue)
        retransmit.schedule(deadline: .now() + 0.1, repeating: 0.1)
        let receiver = self.streamReceiver
        retransmit.setEventHandler {
            receiver.pollPeriodicMaintenance()
        }
        retransmit.resume()
        ackRetransmitTimer = retransmit
    }

    private func stopTelemetryTimers() {
        abrTimer?.invalidate(); abrTimer = nil
        ackRetransmitTimer?.cancel(); ackRetransmitTimer = nil
        updateHUDRefreshTimer()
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

        connection.send(.abrFeedback(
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
        guard case let .connected(pathKind) = state else { return }
        let inFlight = max(hostInFlight, streamReceiver.localPendingCount)
        hudState.snapshot = metrics.snapshot(
            pathKind: pathKind,
            inFlightFrames: inFlight,
            fps: latestFPS,
            bitrateMbps: latestBitrateMbps,
            codec: activeConfig.codec,
            width: w,
            height: h
        )
    }

    private func setupLifecycleObservers() {
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor @Sendable (ClientSession) -> Void) {
            notificationObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { handler(self) }
                }
            })
        }
        observe(UIApplication.willResignActiveNotification) { session in
            session.onResetLocalInputState?()
            session.releaseAllRemoteInputs()
        }
        observe(UIApplication.didEnterBackgroundNotification) { session in
            session.connection.enteredBackground()
        }
        observe(UIApplication.willEnterForegroundNotification) { session in
            session.returnToForeground()
        }
        observe(UIApplication.didBecomeActiveNotification) { session in
            // Touch ID can only be asked for once the app is active.
            guard session.needsUnlockWhenActive else { return }
            session.needsUnlockWhenActive = false
            session.reconnect()
        }
    }

    private func returnToForeground() {
        let wasInUse: Bool
        switch state {
        case .idle, .failed: wasInUse = false
        default: wasInUse = true
        }
        if connection.returnedToForeground() {
            unlockedKeyCache.removeAll()
            needsUnlockWhenActive = wasInUse
        }
    }

    private func showClipboardNotice(_ text: String) {
        clipboardNotice = text
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self.clipboardNotice == text { self.clipboardNotice = nil }
        }
    }
}
