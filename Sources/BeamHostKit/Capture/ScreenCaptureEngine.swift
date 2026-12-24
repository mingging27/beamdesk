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
public final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public typealias EncodedVideoOutputHandler = @Sendable (_ frame: EncodedVideoFrame, _ encodeMs: Double) -> Void
    public typealias FrameCapturedHook = @Sendable (_ frameID: UInt32, _ ackedInputID: UInt32, _ capturedIDs: [UInt32], _ expiredNoChangeIDs: [UInt32]) -> Void

    private let videoQueue = DispatchQueue(label: "com.beamdesk.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.beamdesk.capture.audio", qos: .userInteractive)

    private let videoEncoder = VideoEncoder()
    private let audioEncoder = AudioEncoder()

    private struct PendingCaptureSlot {
        let pixelBuffer: CVPixelBuffer
        let pts: CMTime
        var epoch: UInt64
        var capturedInputIDs: [UInt32]
        var ackedInputID: UInt32
    }

    // Owned EXCLUSIVELY by `videoQueue` (never read or mutated from other queues)
    private var stream: SCStream?
    private var activeConfig: StreamConfig = StreamConfig()
    private var activeOutputDimensions: (width: Int, height: Int) = (StreamLimits.codingMinLongEdge, 1080)
    private var inputCaptureTracker: InputCaptureTracker?
    private var flowController: InFlightFrameController?
    private var sharpener: StaticScreenSharpener?
    private var isSendingKeyframeProvider: (@Sendable () -> Bool)?
    private var keyframeBudgetProvider: (@Sendable () -> Int)?
    private var onVideoFrame: EncodedVideoOutputHandler?
    private var onAudioPacket: AudioEncoder.EncodedAudioHandler?
    private var onFrameCaptured: FrameCapturedHook?
    private var onStreamError: (@Sendable (Error) -> Void)?
    private var activePipelineGeneration: UInt64 = 0
    private var isPipelineActive: Bool = false
    private var pendingSlot: PendingCaptureSlot?
    private var lastCapturedBuffer: (pixelBuffer: CVPixelBuffer, pts: CMTime, epoch: UInt64)?
    private var lastKeyframeReencodeAt: TimeInterval = 0
    private var lastLiveCaptureAt: TimeInterval = 0
    private let droppedRetry = DroppedFrameRetryController(retryIntervalSeconds: 0.033)
    private var droppedRetryTimer: DispatchSourceTimer?

    private enum BufferedFrameSource {
        case pendingSlotOnly
        case pendingSlotOrLastCaptured
        case lastCapturedOnlyForSharpening
    }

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

    public func start(
        config: StreamConfig,
        clientPixelSize: (width: Int, height: Int),
        overrideMaxLongEdge: Int? = nil,
        inputCaptureTracker: InputCaptureTracker,
        flowController: InFlightFrameController,
        sharpener: StaticScreenSharpener? = nil,
        isSendingKeyframeProvider: (@Sendable () -> Bool)? = nil,
        keyframeBudgetProvider: (@Sendable () -> Int)? = nil,
        onVideoFrame: @escaping EncodedVideoOutputHandler,
        onAudioPacket: @escaping AudioEncoder.EncodedAudioHandler,
        onFrameCaptured: @escaping FrameCapturedHook,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws -> (displayID: UInt32, width: Int, height: Int) {
        // Fully stop previous SCStream and invalidate previous VideoEncoder first so old callbacks cannot mutate new pipeline counts.
        await stop()

        var clampedConfig = config
        clampedConfig.fps = StreamLimits.clampFPS(config.fps)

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
            clientPixelSize: clientPixelSize,
            overrideMaxLongEdge: overrideMaxLongEdge
        )

        try configureSharedPipeline(
            config: clampedConfig,
            width: outW,
            height: outH,
            inputCaptureTracker: inputCaptureTracker,
            flowController: flowController,
            sharpener: sharpener,
            isSendingKeyframeProvider: isSendingKeyframeProvider,
            keyframeBudgetProvider: keyframeBudgetProvider,
            onVideoFrame: onVideoFrame,
            onAudioPacket: onAudioPacket,
            onFrameCaptured: onFrameCaptured,
            onError: onError
        )

        if clampedConfig.audioEnabled {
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
    public func startSynthetic(
        config: StreamConfig,
        width: Int,
        height: Int,
        inputCaptureTracker: InputCaptureTracker? = nil,
        flowController: InFlightFrameController,
        sharpener: StaticScreenSharpener? = nil,
        isSendingKeyframeProvider: (@Sendable () -> Bool)? = nil,
        keyframeBudgetProvider: (@Sendable () -> Int)? = nil,
        onVideoFrame: @escaping EncodedVideoOutputHandler
    ) async throws {
        await stop()

        var clampedConfig = config
        clampedConfig.fps = StreamLimits.clampFPS(config.fps)

        try configureSharedPipeline(
            config: clampedConfig,
            width: width,
            height: height,
            inputCaptureTracker: inputCaptureTracker,
            flowController: flowController,
            sharpener: sharpener,
            isSendingKeyframeProvider: isSendingKeyframeProvider,
            keyframeBudgetProvider: keyframeBudgetProvider,
            onVideoFrame: onVideoFrame,
            onAudioPacket: nil,
            onFrameCaptured: nil,
            onError: nil
        )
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

    private func configureSharedPipeline(
        config: StreamConfig,
        width: Int,
        height: Int,
        inputCaptureTracker: InputCaptureTracker?,
        flowController: InFlightFrameController,
        sharpener: StaticScreenSharpener?,
        isSendingKeyframeProvider: (@Sendable () -> Bool)?,
        keyframeBudgetProvider: (@Sendable () -> Int)?,
        onVideoFrame: @escaping EncodedVideoOutputHandler,
        onAudioPacket: AudioEncoder.EncodedAudioHandler?,
        onFrameCaptured: FrameCapturedHook?,
        onError: (@Sendable (Error) -> Void)?
    ) throws {
        let newGen = flowController.onPipelineReconfigured(targetFPS: config.fps)
        sharpener?.cancelAllPending()

        try videoEncoder.configure(
            width: width,
            height: height,
            fps: config.fps,
            codec: config.codec,
            bitrateKbps: config.targetBitrateKbps,
            pipelineGeneration: newGen,
            keyframeBudgetProvider: keyframeBudgetProvider,
            onEncodedFrame: { [weak self] frame, encodeMs, capturedIDs, isRecoveryKey, cbGen in
                guard self != nil else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let accepted = flowController.didSubmitFrame(
                    frameID: frame.frameID,
                    wireBytes: frame.payload.count,
                    fromPendingSlot: false,
                    fromPendingEncode: true,
                    isRecoveryKeyframe: isRecoveryKey,
                    generation: cbGen,
                    now: now
                )
                guard accepted else { return }

                // Every forced/budgeted keyframe arms progressive sharpening so remaining crisp text detail fills in.
                if frame.isKeyframe {
                    sharpener?.armAfterBudgetedKeyframe(now: now)
                }
                if !capturedIDs.isEmpty {
                    onFrameCaptured?(frame.frameID, frame.ackedInputID, capturedIDs, [])
                }
                onVideoFrame(frame, encodeMs)
            }
        )

        videoQueue.sync {
            self.activeConfig = config
            self.activeOutputDimensions = (width, height)
            self.inputCaptureTracker = inputCaptureTracker
            self.flowController = flowController
            self.sharpener = sharpener
            self.isSendingKeyframeProvider = isSendingKeyframeProvider
            self.keyframeBudgetProvider = keyframeBudgetProvider
            self.onVideoFrame = onVideoFrame
            self.onAudioPacket = onAudioPacket
            self.onFrameCaptured = onFrameCaptured
            self.onStreamError = onError
            self.activePipelineGeneration = newGen
            self.isPipelineActive = true
            self.pendingSlot = nil
            self.lastCapturedBuffer = nil
            self.droppedRetry.reset()
            self.cancelDroppedRetryTimerOnVideoQueue()
        }
    }

    public func stop() async {
        // 1. Atomically mark inactive and take ownership of `stream` and `sharpener` on `videoQueue`.
        let (activeStream, activeSharpener): (SCStream?, StaticScreenSharpener?) = videoQueue.sync {
            self.isPipelineActive = false
            self.pendingSlot = nil
            self.lastCapturedBuffer = nil
            self.droppedRetry.reset()
            self.cancelDroppedRetryTimerOnVideoQueue()
            let s = self.stream
            self.stream = nil
            return (s, self.sharpener)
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
            self.flowController?.updateTargetFPS(clamped)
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
    /// Applies `keyframeBudgetProvider` (<= 0.5s bandwidth) to both moving and static forced keyframes.
    public func requestKeyframe() {
        videoQueue.async { [weak self] in
            guard let self else { return }
            if self.isSendingKeyframeProvider?() == true { return }
            self.videoEncoder.requestKeyframe()
            guard self.isPipelineActive else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard (now - self.lastKeyframeReencodeAt) >= 0.15 else { return }
            guard (now - self.lastLiveCaptureAt) >= 0.04 else { return }

            let keyBudget = (self.keyframeBudgetProvider?()).map { VideoEncoder.EncodeRateBudget.keyframeBudget(maxFrameBytes: $0) }
            if self.encodeBufferedFrameOnVideoQueue(
                source: .pendingSlotOrLastCaptured,
                isRecoveryKeyframe: false,
                forceKeyframeOverride: true,
                rateBudget: keyBudget
            ) {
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
            guard self.isPipelineActive,
                  self.pendingSlot == nil,
                  !(self.isSendingKeyframeProvider?() ?? false),
                  let flow = self.flowController,
                  flow.inFlightCount == 0,
                  (now - self.lastLiveCaptureAt) >= 0.18 else {
                self.sharpener?.cancelPendingPass(pass)
                return
            }

            let sharpenerRef = self.sharpener
            let submitted = self.encodeBufferedFrameOnVideoQueue(
                source: .lastCapturedOnlyForSharpening,
                isRecoveryKeyframe: false,
                forceKeyframeOverride: false,
                rateBudget: .sharpening(bitrateKbps: pass.targetBitrateKbps, maxFrameBytes: pass.maxFrameBytes),
                onEncoded: {
                    sharpenerRef?.markPassEncoded(pass, now: ProcessInfo.processInfo.systemUptime)
                },
                onNotEncoded: {
                    sharpenerRef?.cancelPendingPass(pass)
                }
            )
            if !submitted {
                sharpenerRef?.cancelPendingPass(pass)
            }
        }
    }

    /// Triggered immediately when a UDP `FrameAckPacket` frees an in-flight slot or a keyframe finishes transmitting.
    public func drainPendingSlotIfReady() {
        videoQueue.async { [weak self] in
            guard let self, self.isPipelineActive, let flow = self.flowController, self.pendingSlot != nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let sendingKey = self.isSendingKeyframeProvider?() ?? false
            guard flow.canEncodeNow(now: now, isSendingKeyframe: sendingKey) else { return }
            _ = self.encodeBufferedFrameOnVideoQueue(
                source: .pendingSlotOnly,
                isRecoveryKeyframe: false,
                forceKeyframeOverride: false
            )
        }
    }

    /// Emits a low-frequency recovery keyframe (<= 0.5s bandwidth budget) when UDP ACKs have stalled.
    public func sendRecoveryKeyframe() {
        videoQueue.async { [weak self] in
            guard let self, self.isPipelineActive else { return }
            if self.isSendingKeyframeProvider?() == true { return }
            let keyBudget = (self.keyframeBudgetProvider?()).map { VideoEncoder.EncodeRateBudget.keyframeBudget(maxFrameBytes: $0) }
            _ = self.encodeBufferedFrameOnVideoQueue(
                source: .pendingSlotOrLastCaptured,
                isRecoveryKeyframe: true,
                forceKeyframeOverride: false,
                rateBudget: keyBudget
            )
        }
    }

    /// Unified helper encoding from `pendingSlot` and/or `lastCapturedBuffer` exclusively on `videoQueue`.
    @discardableResult
    private func encodeBufferedFrameOnVideoQueue(
        source: BufferedFrameSource,
        isRecoveryKeyframe: Bool,
        forceKeyframeOverride: Bool,
        rateBudget: VideoEncoder.EncodeRateBudget? = nil,
        onEncoded: (@Sendable () -> Void)? = nil,
        onNotEncoded: (@Sendable () -> Void)? = nil
    ) -> Bool {
        switch source {
        case .pendingSlotOnly:
            guard let slot = pendingSlot else { return false }
            pendingSlot = nil
            encodeSlotOnVideoQueue(
                pixelBuffer: slot.pixelBuffer,
                pts: slot.pts,
                captureEpoch: slot.epoch,
                ackedInputID: slot.ackedInputID,
                capturedInputIDs: slot.capturedInputIDs,
                fromPendingSlot: true,
                isRecoveryKeyframe: isRecoveryKeyframe,
                forceKeyframeOverride: forceKeyframeOverride,
                rateBudget: rateBudget,
                onEncoded: onEncoded,
                onNotEncoded: onNotEncoded
            )
            return true

        case .pendingSlotOrLastCaptured:
            if let slot = pendingSlot {
                pendingSlot = nil
                encodeSlotOnVideoQueue(
                    pixelBuffer: slot.pixelBuffer,
                    pts: slot.pts,
                    captureEpoch: slot.epoch,
                    ackedInputID: slot.ackedInputID,
                    capturedInputIDs: slot.capturedInputIDs,
                    fromPendingSlot: true,
                    isRecoveryKeyframe: isRecoveryKeyframe,
                    forceKeyframeOverride: forceKeyframeOverride,
                    rateBudget: rateBudget,
                    onEncoded: onEncoded,
                    onNotEncoded: onNotEncoded
                )
                return true
            }
            guard let last = lastCapturedBuffer else { return false }
            encodeSlotOnVideoQueue(
                pixelBuffer: last.pixelBuffer,
                pts: last.pts,
                captureEpoch: last.epoch,
                ackedInputID: 0,
                capturedInputIDs: [],
                fromPendingSlot: false,
                isRecoveryKeyframe: isRecoveryKeyframe,
                forceKeyframeOverride: forceKeyframeOverride,
                rateBudget: rateBudget,
                onEncoded: onEncoded,
                onNotEncoded: onNotEncoded
            )
            return true

        case .lastCapturedOnlyForSharpening:
            guard let last = lastCapturedBuffer else { return false }
            encodeSlotOnVideoQueue(
                pixelBuffer: last.pixelBuffer,
                pts: last.pts,
                captureEpoch: 0,
                ackedInputID: 0,
                capturedInputIDs: [],
                fromPendingSlot: false,
                isRecoveryKeyframe: isRecoveryKeyframe,
                forceKeyframeOverride: forceKeyframeOverride,
                rateBudget: rateBudget,
                onEncoded: onEncoded,
                onNotEncoded: onNotEncoded
            )
            return true
        }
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
            let capEdge = overrideMaxLongEdge.map { max(CodingQualityController.codingMinLongEdge, min(CodingResolutionCalculator.iPadAir4MaxLongEdge, $0)) }
                ?? CodingResolutionCalculator.iPadAir4MaxLongEdge
            return CodingResolutionCalculator.compute(
                macPixelWidth: nativeW,
                macPixelHeight: nativeH,
                clientPixelWidth: clientPixelSize.width,
                clientPixelHeight: clientPixelSize.height,
                maxLongEdge: capEdge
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
        lastLiveCaptureAt = now
        sharpener?.onScreenChanged(now: now, dirtyAreaRatio: dirtyAreaRatio)

        let captured = inputCaptureTracker?.onFrameCaptured(at: now)
        let rawCapturedIDs = captured?.resolution.capturedInputIDs ?? []
        let rawAckedID = max(rawCapturedIDs.max() ?? 0, captured?.resolution.ackedInputID ?? 0)
        let expiredIDs = captured?.expiredNoChangeIDs ?? []
        if !expiredIDs.isEmpty {
            onFrameCaptured?(0, 0, [], expiredIDs)
        }

        cancelDroppedRetryTimerOnVideoQueue()
        let captureState = droppedRetry.onNewCapture(capturedInputIDs: rawCapturedIDs, ackedInputID: rawAckedID)
        let captureEpoch = captureState.epoch
        var newCapturedIDs = captureState.capturedInputIDs
        var newAckedID = captureState.ackedInputID
        lastCapturedBuffer = (pixelBuffer: pixelBuffer, pts: pts, epoch: captureEpoch)

        let sendingKey = isSendingKeyframeProvider?() ?? false
        if let flow = flowController {
            switch flow.onCaptureArrival(now: now, isSendingKeyframe: sendingKey) {
            case .encodeImmediately:
                if let prev = pendingSlot {
                    newCapturedIDs = prev.capturedInputIDs + newCapturedIDs
                    newAckedID = max(prev.ackedInputID, newAckedID)
                    pendingSlot = nil
                }
                encodeSlotOnVideoQueue(
                    pixelBuffer: pixelBuffer,
                    pts: pts,
                    captureEpoch: captureEpoch,
                    ackedInputID: newAckedID,
                    capturedInputIDs: newCapturedIDs,
                    fromPendingSlot: false,
                    isRecoveryKeyframe: false
                )

            case .deferToWaitingSlot:
                let mergedIDs = (pendingSlot?.capturedInputIDs ?? []) + newCapturedIDs
                let mergedAck = max(pendingSlot?.ackedInputID ?? 0, newAckedID)
                pendingSlot = PendingCaptureSlot(
                    pixelBuffer: pixelBuffer,
                    pts: pts,
                    epoch: captureEpoch,
                    capturedInputIDs: mergedIDs,
                    ackedInputID: mergedAck
                )
            }
        } else {
            encodeSlotOnVideoQueue(
                pixelBuffer: pixelBuffer,
                pts: pts,
                captureEpoch: captureEpoch,
                ackedInputID: newAckedID,
                capturedInputIDs: newCapturedIDs,
                fromPendingSlot: false,
                isRecoveryKeyframe: false
            )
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
                  let last = self.lastCapturedBuffer,
                  last.epoch == action.epoch else {
                return
            }

            let sendingKey = self.isSendingKeyframeProvider?() ?? false
            if let flow = self.flowController {
                if self.pendingSlot == nil && flow.canEncodeNow(now: now, isSendingKeyframe: sendingKey) {
                    self.encodeSlotOnVideoQueue(
                        pixelBuffer: last.pixelBuffer,
                        pts: last.pts,
                        captureEpoch: action.epoch,
                        ackedInputID: action.ackedInputID,
                        capturedInputIDs: action.capturedInputIDs,
                        fromPendingSlot: false,
                        isRecoveryKeyframe: false
                    )
                } else {
                    // Respect the single waiting slot & in-flight limit: store into pendingSlot so ACK drain sends it.
                    _ = flow.onCaptureArrival(now: now, isSendingKeyframe: sendingKey)
                    let mergedIDs = (self.pendingSlot?.capturedInputIDs ?? []) + action.capturedInputIDs
                    let mergedAck = max(self.pendingSlot?.ackedInputID ?? 0, action.ackedInputID)
                    self.pendingSlot = PendingCaptureSlot(
                        pixelBuffer: last.pixelBuffer,
                        pts: last.pts,
                        epoch: action.epoch,
                        capturedInputIDs: mergedIDs,
                        ackedInputID: mergedAck
                    )
                }
            } else {
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: last.pixelBuffer,
                    pts: last.pts,
                    captureEpoch: action.epoch,
                    ackedInputID: action.ackedInputID,
                    capturedInputIDs: action.capturedInputIDs,
                    fromPendingSlot: false,
                    isRecoveryKeyframe: false
                )
            }
        }
        timer.resume()
        droppedRetryTimer = timer
    }

    private func encodeSlotOnVideoQueue(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        captureEpoch: UInt64,
        ackedInputID: UInt32,
        capturedInputIDs: [UInt32],
        fromPendingSlot: Bool,
        isRecoveryKeyframe: Bool,
        forceKeyframeOverride: Bool = false,
        rateBudget: VideoEncoder.EncodeRateBudget? = nil,
        onEncoded: (@Sendable () -> Void)? = nil,
        onNotEncoded: (@Sendable () -> Void)? = nil
    ) {
        let gen = activePipelineGeneration
        let flow = self.flowController
        if let flow, !flow.didBeginEncoding(fromPendingSlot: fromPendingSlot, generation: gen) {
            onNotEncoded?()
            return
        }

        let retryRef = self.droppedRetry
        videoEncoder.encode(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            ackedInputID: ackedInputID,
            capturedInputIDs: capturedInputIDs,
            forceKeyframe: isRecoveryKeyframe || forceKeyframeOverride,
            isRecoveryKeyframe: isRecoveryKeyframe,
            rateBudget: rateBudget,
            pipelineGeneration: gen,
            onEncoded: { [weak self] in
                if captureEpoch > 0 {
                    retryRef.onFrameEncoded(epoch: captureEpoch)
                    self?.videoQueue.async { [weak self] in
                        if self?.droppedRetry.nextRetryDueAt() == nil {
                            self?.cancelDroppedRetryTimerOnVideoQueue()
                        }
                    }
                }
                onEncoded?()
            },
            onDropped: { [weak self] droppedIDs, dropGen in
                onNotEncoded?()
                flow?.didDropBeforeOutput(generation: dropGen)
                if captureEpoch > 0 {
                    let now = ProcessInfo.processInfo.systemUptime
                    if retryRef.onFrameDropped(
                        epoch: captureEpoch,
                        capturedInputIDs: droppedIDs,
                        ackedInputID: ackedInputID,
                        now: now
                    ) {
                        self?.videoQueue.async { [weak self] in
                            self?.scheduleDroppedRetryTimerOnVideoQueue(expectedGen: dropGen)
                        }
                    }
                }
            }
        )
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        videoQueue.async { [weak self] in
            self?.onStreamError?(error)
        }
    }
}

private final class CapturePixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}
