import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import AppKit
import BeamCore
import BeamMedia

/// Zero-copy GPU screen & optional system audio capture engine powered by ScreenCaptureKit (max 60fps).
/// Also exposes `startSynthetic(...)` + `ingestSyntheticFrame(...)` so Mac-local self-checks run the EXACT same
/// capture -> flow-control -> VideoEncoder -> callback pipeline without requiring Screen Recording permission.
public final class ScreenCaptureEngine: NSObject, ScreenCapturing, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let videoQueue = DispatchQueue(label: "com.beamdesk.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.beamdesk.capture.audio", qos: .userInteractive)

    private let videoEncoder = VideoEncoder()
    private let audioEncoder = AudioEncoder()

    /// A captured picture and the inputs whose effect it is the first to show.
    private struct Picture {
        let pixelBuffer: CVPixelBuffer
        let pts: CMTime
        /// Names the capture, so that a dropped picture is encoded again. nil when that is not worth it.
        var epoch: UInt64?
        var capturedInputIDs: [UInt32] = []
        var ackedInputID: UInt32 = 0

        /// Takes over the inputs of an older picture that will never be sent.
        mutating func replace(_ older: Picture) {
            capturedInputIDs = older.capturedInputIDs + capturedInputIDs
            ackedInputID = max(older.ackedInputID, ackedInputID)
        }
    }

    // Owned EXCLUSIVELY by `videoQueue` (never read or mutated from other queues)
    private var stream: SCStream?
    private var activeConfig: StreamConfig = StreamConfig()
    private var activeOutputDimensions: (width: Int, height: Int) = (StreamLimits.codingMinLongEdge, 1080)
    private var hooks: CaptureHooks?
    private var activePipelineGeneration: UInt64 = 0
    private var isPipelineActive: Bool = false
    /// Waits until the network can take another frame. A newer picture replaces it.
    private var pendingSlot: Picture?
    /// The newest picture, without its inputs, in case it has to be sent again.
    private var lastCaptured: Picture?
    private var lastKeyframeReencodeAt: TimeInterval = 0
    private var lastLiveCaptureAt: TimeInterval = 0
    private let droppedRetry = DroppedFrameRetryController(retryIntervalSeconds: 0.033)
    private var droppedRetryTimer: DispatchSourceTimer?

    public override init() {
        super.init()
    }

    public static func availableDisplays() async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()

        let screenNames: [CGDirectDisplayID: (String, Double)] = await MainActor.run {
            var dict: [CGDirectDisplayID: (String, Double)] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    let id = CGDirectDisplayID(num.uint32Value)
                    dict[id] = (screen.localizedName, Double(screen.backingScaleFactor))
                }
            }
            return dict
        }

        return content.displays.enumerated().map { idx, disp in
            let meta = screenNames[disp.displayID]
            let scale = meta?.1 ?? 2.0
            let name = meta?.0 ?? (disp.displayID == mainID ? "내장 디스플레이" : "외장 디스플레이 \(idx + 1)")
            return DisplayInfo(
                id: disp.displayID,
                name: name,
                width: Int(Double(disp.width) * scale),
                height: Int(Double(disp.height) * scale),
                scaleFactor: scale,
                isMain: disp.displayID == mainID
            )
        }
    }

    public func availableDisplays() async throws -> [DisplayInfo] {
        try await Self.availableDisplays()
    }

    public func start(_ request: CaptureRequest, hooks: CaptureHooks) async throws -> (displayID: UInt32, width: Int, height: Int) {
        // Fully stop previous SCStream and invalidate previous VideoEncoder first so old callbacks cannot mutate new pipeline counts.
        await stop()
        PowerAssertionManager.wakeDisplay()

        var clampedConfig = request.config
        clampedConfig.fps = StreamLimits.clampFPS(clampedConfig.fps)

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw NSError(domain: "BeamHost.Capture", code: -1, userInfo: [NSLocalizedDescriptionKey: "캡처할 수 있는 디스플레이가 없습니다."])
        }

        let targetDisplay = content.displays.first(where: { $0.displayID == clampedConfig.displayID })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays[0]

        let (outW, outH) = computeOutputDimensions(
            for: targetDisplay,
            preset: clampedConfig.resolutionPreset,
            clientPixelSize: (request.clientPixelWidth, request.clientPixelHeight),
            overrideMaxLongEdge: request.maxLongEdge
        )

        try configureSharedPipeline(config: clampedConfig, width: outW, height: outH, hooks: hooks)

        if clampedConfig.audioEnabled, let onAudioPacket = hooks.onAudioPacket {
            try audioEncoder.start(bitrateBps: 128_000, onEncodedAudio: onAudioPacket)
        }

        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
        let scConfig = makeSCConfiguration(width: outW, height: outH, config: clampedConfig)

        let scStream = SCStream(filter: filter, configuration: scConfig, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if clampedConfig.audioEnabled {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }

        try await scStream.startCapture()
        videoQueue.sync {
            self.stream = scStream
        }
        return (targetDisplay.displayID, outW, outH)
    }

    /// Starts the EXACT same capture->flow-control->VideoEncoder pipeline using synthetic frames (no Screen Recording permission).
    /// Used by `LocalUDPSelfCheck` so self-checks exercise identical production pipeline code!
    public func startSynthetic(config: StreamConfig, width: Int, height: Int, hooks: CaptureHooks) async throws {
        await stop()

        var clampedConfig = config
        clampedConfig.fps = StreamLimits.clampFPS(config.fps)
        try configureSharedPipeline(config: clampedConfig, width: width, height: height, hooks: hooks)
    }

    /// Feeds a synthetic pixelBuffer into the exact same `videoQueue` flow-control & encode path as `SCStreamOutput`.
    public func ingestSyntheticFrame(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        dirtyAreaRatio: Double? = 1.0,
        capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let box = CapturePixelBufferBox(pixelBuffer)
        videoQueue.async { [weak self] in
            guard let self, self.isPipelineActive else { return }
            self.handleCapturedFrameOnVideoQueue(
                pixelBuffer: box.buffer,
                pts: pts,
                dirtyAreaRatio: dirtyAreaRatio,
                now: capturedAt
            )
        }
    }

    private func configureSharedPipeline(config: StreamConfig, width: Int, height: Int, hooks: CaptureHooks) throws {
        let newGen = hooks.flowController.onPipelineReconfigured(targetFPS: config.fps)
        hooks.sharpener?.cancelAllPending()

        try videoEncoder.configure(
            width: width,
            height: height,
            fps: config.fps,
            codec: config.codec,
            bitrateKbps: config.targetBitrateKbps,
            pipelineGeneration: newGen,
            keyframeBudgetProvider: hooks.keyframeBudgetBytes,
            onEncodedFrame: { output in
                let frame = output.frame
                let now = ProcessInfo.processInfo.systemUptime
                let accepted = hooks.flowController.didSubmitFrame(
                    frameID: frame.frameID,
                    wireBytes: frame.payload.count,
                    fromPendingEncode: true,
                    isRecoveryKeyframe: output.isRecoveryKeyframe,
                    generation: newGen,
                    now: now
                )
                guard accepted else { return }

                // Every forced/budgeted keyframe arms progressive sharpening so remaining crisp text detail fills in.
                if frame.isKeyframe {
                    hooks.sharpener?.armAfterBudgetedKeyframe(now: now)
                }
                if !output.capturedInputIDs.isEmpty {
                    hooks.onFrameCaptured?(frame.frameID, output.capturedInputIDs, [])
                }
                hooks.onVideoFrame(frame, output.encodeMs)
            }
        )

        videoQueue.sync {
            self.activeConfig = config
            self.activeOutputDimensions = (width, height)
            self.hooks = hooks
            self.activePipelineGeneration = newGen
            self.isPipelineActive = true
            self.forgetPicturesOnVideoQueue()
        }
    }

    private func forgetPicturesOnVideoQueue() {
        pendingSlot = nil
        lastCaptured = nil
        droppedRetry.reset()
        cancelDroppedRetryTimerOnVideoQueue()
    }

    public func stop() async {
        // 1. Atomically mark inactive and take ownership of `stream` on `videoQueue`.
        let (activeStream, activeSharpener): (SCStream?, StaticScreenSharpener?) = videoQueue.sync {
            self.isPipelineActive = false
            self.forgetPicturesOnVideoQueue()
            let s = self.stream
            self.stream = nil
            return (s, self.hooks?.sharpener)
        }
        // 2. Stop live SCStream (if active)
        if let active = activeStream {
            try? await active.stopCapture()
        }
        // 3. Synchronously invalidate VideoEncoder (drains serial `encodeQueue` with zero locks held)
        videoEncoder.invalidate()
        activeSharpener?.cancelAllPending()
        audioEncoder.stop()
    }

    public func updateBitrate(kbps: Int) {
        let clamped = StreamLimits.clampBitrateKbps(kbps)
        videoQueue.async { [weak self] in
            self?.activeConfig.targetBitrateKbps = clamped
        }
        videoEncoder.updateBitrate(kbps: clamped)
    }

    public func updateFPS(_ newFPS: Int) {
        let clamped = StreamLimits.clampFPS(newFPS)
        videoEncoder.updateFPS(clamped)
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.hooks?.flowController.updateTargetFPS(clamped)
            self.activeConfig.fps = clamped
            if let activeStream = self.stream {
                let updatedSC = self.makeSCConfiguration(
                    width: self.activeOutputDimensions.width,
                    height: self.activeOutputDimensions.height,
                    config: self.activeConfig
                )
                Task {
                    try? await activeStream.updateConfiguration(updatedSC)
                }
            }
        }
    }

    /// Requests a keyframe (skipping if a keyframe is already being transmitted over the ordered queue).
    /// Applies the keyframe byte budget (<= 0.5s bandwidth) to both moving and static forced keyframes.
    public func requestKeyframe() {
        videoQueue.async { [weak self] in
            guard let self else { return }
            if self.isSendingKeyframe() { return }
            self.videoEncoder.requestKeyframe()
            guard self.isPipelineActive else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard (now - self.lastKeyframeReencodeAt) >= 0.15 else { return }
            guard (now - self.lastLiveCaptureAt) >= 0.04 else { return }
            if self.encodeNewestPictureAsKeyframeOnVideoQueue() {
                self.lastKeyframeReencodeAt = now
            }
        }
    }

    /// Encodes one small progressive high-quality P-frame pass (<= 0.1s bandwidth budget) for static-screen sharpening.
    /// Counts the pass toward `StaticScreenSharpener` ONLY when VideoToolbox actually emits an encoded frame.
    public func emitSharpeningPass(_ pass: StaticScreenSharpener.SharpenPass) {
        videoQueue.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let sharpener = self.hooks?.sharpener
            guard self.isPipelineActive,
                  self.pendingSlot == nil,
                  !self.isSendingKeyframe(),
                  let flow = self.hooks?.flowController,
                  flow.inFlightCount == 0,
                  (now - self.lastLiveCaptureAt) >= 0.18,
                  var picture = self.lastCaptured else {
                sharpener?.cancelPendingPass(pass)
                return
            }
            picture.epoch = nil // it was already sent once, only less sharp
            self.encodeOnVideoQueue(
                picture,
                rateBudget: .sharpening(maxFrameBytes: pass.maxFrameBytes),
                onEncoded: { sharpener?.markPassEncoded(pass, encodedBytes: $0) },
                onNotEncoded: { sharpener?.cancelPendingPass(pass) }
            )
        }
    }

    /// Triggered immediately when a UDP `FrameAckPacket` frees an in-flight slot or a keyframe finishes transmitting.
    public func drainPendingSlotIfReady() {
        videoQueue.async { [weak self] in
            guard let self, self.isPipelineActive,
                  let waiting = self.pendingSlot,
                  self.hooks?.flowController.canEncodeNow(isSendingKeyframe: self.isSendingKeyframe()) == true else { return }
            self.pendingSlot = nil
            self.encodeOnVideoQueue(waiting, emptiesSlot: true)
        }
    }

    /// Emits a low-frequency recovery keyframe (<= 0.5s bandwidth budget) when UDP ACKs have stalled.
    public func sendRecoveryKeyframe() {
        videoQueue.async { [weak self] in
            guard let self, self.isPipelineActive, !self.isSendingKeyframe() else { return }
            self.encodeNewestPictureAsKeyframeOnVideoQueue(isRecovery: true)
        }
    }

    /// Returns false when nothing was captured yet.
    @discardableResult
    private func encodeNewestPictureAsKeyframeOnVideoQueue(isRecovery: Bool = false) -> Bool {
        let waiting = pendingSlot
        guard let picture = waiting ?? lastCaptured else { return false }
        pendingSlot = nil
        encodeOnVideoQueue(picture, emptiesSlot: waiting != nil, forceKeyframe: true, isRecoveryKeyframe: isRecovery)
        return true
    }

    private func computeOutputDimensions(
        for display: SCDisplay,
        preset: ResolutionPreset,
        clientPixelSize: (width: Int, height: Int),
        overrideMaxLongEdge: Int? = nil
    ) -> (Int, Int) {
        let scale: Double = {
            if let mode = CGDisplayCopyDisplayMode(display.displayID) {
                let pixelW = Double(mode.pixelWidth)
                let pointW = max(1.0, Double(display.width))
                return max(1.0, min(2.0, pixelW / pointW))
            }
            return 2.0
        }()

        let nativeW = Int((Double(display.width) * scale).rounded())
        let nativeH = Int((Double(display.height) * scale).rounded())

        if preset == .codingFit {
            let longEdge = overrideMaxLongEdge ?? StreamLimits.codingMaxLongEdge
            return CodingResolutionCalculator.compute(
                macPixelWidth: nativeW,
                macPixelHeight: nativeH,
                clientPixelWidth: clientPixelSize.width,
                clientPixelHeight: clientPixelSize.height,
                maxLongEdge: max(StreamLimits.codingMinLongEdge, min(StreamLimits.codingMaxLongEdge, longEdge))
            )
        }

        let maxEdge = Double(overrideMaxLongEdge ?? preset.maxLongEdge ?? 3840)
        let longest = Double(max(nativeW, nativeH))
        let ratio = longest > maxEdge ? (maxEdge / longest) : 1.0
        let finalW = max(640, (Int((Double(nativeW) * ratio).rounded()) / 2) * 2)
        let finalH = max(360, (Int((Double(nativeH) * ratio).rounded()) / 2) * 2)
        return (finalW, finalH)
    }

    private func makeSCConfiguration(width: Int, height: Int, config: StreamConfig) -> SCStreamConfiguration {
        let sc = SCStreamConfiguration()
        sc.width = width
        sc.height = height
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        sc.colorSpaceName = CGColorSpace.itur_709
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(StreamLimits.clampFPS(config.fps)))
        sc.queueDepth = 6
        sc.showsCursor = config.showCursor
        sc.capturesAudio = config.audioEnabled
        sc.sampleRate = 48_000
        sc.channelCount = 2
        sc.excludesCurrentProcessAudio = true
        return sc
    }

    private func extractDirtyAreaRatio(from sampleBuffer: CMSampleBuffer, pixelBuffer: CVPixelBuffer) -> Double? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawRects = attachments.first?[.dirtyRects] as? [Any],
              !rawRects.isEmpty else {
            return nil
        }
        let totalArea = Double(max(1, CVPixelBufferGetWidth(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer)))
        var dirtyArea = 0.0
        for item in rawRects {
            if let dict = item as? NSDictionary, let rect = CGRect(dictionaryRepresentation: dict as CFDictionary) {
                dirtyArea += max(0, Double(rect.width * rect.height))
            }
        }
        return min(1.0, dirtyArea / totalArea)
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        switch type {
        case .screen:
            guard isPipelineActive else { return }
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachments.first?[.status] as? Int,
               let frameStatus = SCFrameStatus(rawValue: statusRaw),
               frameStatus != .complete && frameStatus != .started {
                return
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let now = ProcessInfo.processInfo.systemUptime
            let dirtyRatio = extractDirtyAreaRatio(from: sampleBuffer, pixelBuffer: pixelBuffer)
            handleCapturedFrameOnVideoQueue(pixelBuffer: pixelBuffer, pts: pts, dirtyAreaRatio: dirtyRatio, now: now)

        case .audio:
            audioEncoder.encode(sampleBuffer: sampleBuffer)

        default:
            break
        }
    }

    private func handleCapturedFrameOnVideoQueue(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        dirtyAreaRatio: Double?,
        now: TimeInterval
    ) {
        guard let hooks else { return }
        lastLiveCaptureAt = now
        hooks.sharpener?.onScreenChanged(now: now, dirtyAreaRatio: dirtyAreaRatio)

        let captured = hooks.inputCaptureTracker?.onFrameCaptured(at: now)
        let capturedIDs = captured?.resolution.capturedInputIDs ?? []
        let expiredIDs = captured?.expiredNoChangeIDs ?? []
        if !expiredIDs.isEmpty {
            hooks.onFrameCaptured?(0, [], expiredIDs)
        }

        cancelDroppedRetryTimerOnVideoQueue()
        let capture = droppedRetry.onNewCapture(
            capturedInputIDs: capturedIDs,
            ackedInputID: max(capturedIDs.max() ?? 0, captured?.resolution.ackedInputID ?? 0)
        )
        lastCaptured = Picture(pixelBuffer: pixelBuffer, pts: pts, epoch: capture.epoch)

        var picture = Picture(
            pixelBuffer: pixelBuffer,
            pts: pts,
            epoch: capture.epoch,
            capturedInputIDs: capture.capturedInputIDs,
            ackedInputID: capture.ackedInputID
        )
        let older = pendingSlot
        if let older { picture.replace(older) }
        switch hooks.flowController.onCaptureArrival(now: now, isSendingKeyframe: isSendingKeyframe()) {
        case .encodeImmediately:
            pendingSlot = nil
            encodeOnVideoQueue(picture, emptiesSlot: older != nil)
        case .deferToWaitingSlot:
            pendingSlot = picture
        }
    }

    private func cancelDroppedRetryTimerOnVideoQueue() {
        droppedRetryTimer?.cancel()
        droppedRetryTimer = nil
    }

    private func scheduleDroppedRetryTimerOnVideoQueue(expectedGen: UInt64) {
        guard isPipelineActive, activePipelineGeneration == expectedGen else { return }
        guard let dueAt = droppedRetry.nextRetryDueAt() else { return }
        cancelDroppedRetryTimerOnVideoQueue()

        let delaySec = max(0.001, dueAt - ProcessInfo.processInfo.systemUptime)
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + delaySec)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.cancelDroppedRetryTimerOnVideoQueue()
            guard self.isPipelineActive, self.activePipelineGeneration == expectedGen else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard let action = self.droppedRetry.popRetryIfDue(now: now),
                  var picture = self.lastCaptured, picture.epoch == action.epoch,
                  let flow = self.hooks?.flowController else { return }
            picture.capturedInputIDs = action.capturedInputIDs
            picture.ackedInputID = action.ackedInputID
            let sendingKey = self.isSendingKeyframe()
            if self.pendingSlot == nil && flow.canEncodeNow(now: now, isSendingKeyframe: sendingKey) {
                self.encodeOnVideoQueue(picture)
            } else {
                // Respect the single waiting slot & in-flight limit: store into pendingSlot so ACK drain sends it.
                _ = flow.onCaptureArrival(now: now, isSendingKeyframe: sendingKey)
                if let older = self.pendingSlot { picture.replace(older) }
                self.pendingSlot = picture
            }
        }
        timer.resume()
        droppedRetryTimer = timer
    }

    /// - Parameter emptiesSlot: a picture was waiting in `pendingSlot`, and now none is.
    private func encodeOnVideoQueue(
        _ picture: Picture,
        emptiesSlot: Bool = false,
        forceKeyframe: Bool = false,
        isRecoveryKeyframe: Bool = false,
        rateBudget: VideoEncoder.EncodeRateBudget? = nil,
        onEncoded: (@Sendable (_ bytes: Int) -> Void)? = nil,
        onNotEncoded: (@Sendable () -> Void)? = nil
    ) {
        let generation = activePipelineGeneration
        guard let flow = hooks?.flowController,
              flow.didBeginEncoding(fromPendingSlot: emptiesSlot, generation: generation) else {
            onNotEncoded?()
            return
        }

        let retry = droppedRetry
        let (epoch, capturedInputIDs, ackedInputID) = (picture.epoch, picture.capturedInputIDs, picture.ackedInputID)
        videoEncoder.encode(VideoEncoder.Request(
            pixelBuffer: picture.pixelBuffer,
            presentationTime: picture.pts,
            ackedInputID: ackedInputID,
            capturedInputIDs: capturedInputIDs,
            forceKeyframe: forceKeyframe,
            isRecoveryKeyframe: isRecoveryKeyframe,
            rateBudget: rateBudget,
            pipelineGeneration: generation,
            onEncoded: { [weak self] bytes in
                if let epoch {
                    retry.onFrameEncoded(epoch: epoch)
                    self?.videoQueue.async { [weak self] in
                        if retry.nextRetryDueAt() == nil {
                            self?.cancelDroppedRetryTimerOnVideoQueue()
                        }
                    }
                }
                onEncoded?(bytes)
            },
            onDropped: { [weak self] in
                onNotEncoded?()
                flow.didDropBeforeOutput(generation: generation)
                if let epoch, retry.onFrameDropped(epoch: epoch, capturedInputIDs: capturedInputIDs, ackedInputID: ackedInputID) {
                    self?.videoQueue.async { [weak self] in
                        self?.scheduleDroppedRetryTimerOnVideoQueue(expectedGen: generation)
                    }
                }
            }
        ))
    }

    public func stream(_ stream: SCStream, didStopWithError reportedError: Error) {
        let error = CaptureStopError.checked(reportedError)
        let userStopped = (error as? SCStreamError)?.code == .userStopped
        videoQueue.async { [weak self] in
            // A stream that was already replaced or stopped on purpose has nothing left to report.
            guard let self, self.stream === stream else { return }
            self.hooks?.onCaptureStopped?(error, userStopped)
        }
    }

    /// Call only on `videoQueue`.
    private func isSendingKeyframe() -> Bool {
        hooks?.isSendingKeyframe?() ?? false
    }
}

private final class CapturePixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}
