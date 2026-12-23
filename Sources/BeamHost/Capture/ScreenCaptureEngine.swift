import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import AppKit
import BeamCore

/// Zero-copy GPU screen & optional system audio capture engine powered by ScreenCaptureKit (max 60fps).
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
        var capturedInputIDs: [UInt32]
        var ackedInputID: UInt32
    }

    private var stream: SCStream?
    private var activeConfig: StreamConfig = StreamConfig()
    private var activeOutputDimensions: (width: Int, height: Int) = (1920, 1080)
    private var inputCaptureTracker: InputCaptureTracker?
    private var flowController: InFlightFrameController?
    private var sharpener: StaticScreenSharpener?
    private var isSendingKeyframeProvider: (@Sendable () -> Bool)?
    private var keyframeBudgetProvider: (@Sendable () -> Int)?
    private var onVideoFrame: EncodedVideoOutputHandler?
    private var onAudioPacket: AudioEncoder.EncodedAudioHandler?
    private var onFrameCaptured: FrameCapturedHook?
    private var onStreamError: (@Sendable (Error) -> Void)?

    // Accessed exclusively on `videoQueue`
    private var pendingSlot: PendingCaptureSlot?
    private var lastCapturedBuffer: (pixelBuffer: CVPixelBuffer, pts: CMTime)?
    private var lastKeyframeReencodeAt: TimeInterval = 0
    private var lastLiveCaptureAt: TimeInterval = 0
    private var carryOverDroppedInputIDs: [UInt32] = []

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
        await stop()

        var clampedConfig = config
        clampedConfig.fps = max(15, min(60, config.fps))

        self.activeConfig = clampedConfig
        self.inputCaptureTracker = inputCaptureTracker
        self.flowController = flowController
        self.sharpener = sharpener
        self.isSendingKeyframeProvider = isSendingKeyframeProvider
        self.keyframeBudgetProvider = keyframeBudgetProvider
        self.onVideoFrame = onVideoFrame
        self.onAudioPacket = onAudioPacket
        self.onFrameCaptured = onFrameCaptured
        self.onStreamError = onError

        flowController.updateTargetFPS(clampedConfig.fps)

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
        self.activeOutputDimensions = (outW, outH)

        try videoEncoder.configure(
            width: outW,
            height: outH,
            fps: clampedConfig.fps,
            codec: clampedConfig.codec,
            bitrateKbps: clampedConfig.targetBitrateKbps,
            onEncodedFrame: { [weak self] frame, encodeMs, capturedIDs, isRecoveryKey in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.flowController?.didSubmitFrame(
                    frameID: frame.frameID,
                    wireBytes: frame.payload.count,
                    fromPendingSlot: false,
                    fromPendingEncode: true,
                    isRecoveryKeyframe: isRecoveryKey,
                    now: now
                )
                if !capturedIDs.isEmpty {
                    self.onFrameCaptured?(frame.frameID, frame.ackedInputID, capturedIDs, [])
                }
                self.onVideoFrame?(frame, encodeMs)
            }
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
        self.stream = scStream
        return (targetDisplay.displayID, outW, outH)
    }

    public func stop() async {
        if let active = stream {
            stream = nil
            try? await active.stopCapture()
        }
        videoQueue.sync {
            self.pendingSlot = nil
            self.lastCapturedBuffer = nil
            self.carryOverDroppedInputIDs.removeAll()
        }
        videoEncoder.invalidate()
        audioEncoder.stop()
    }

    public func updateBitrate(kbps: Int) {
        activeConfig.targetBitrateKbps = max(800, min(40_000, kbps))
        videoEncoder.updateBitrate(kbps: activeConfig.targetBitrateKbps)
    }

    public func updateFPS(_ newFPS: Int) {
        let clamped = max(15, min(60, newFPS))
        activeConfig.fps = clamped
        videoEncoder.updateFPS(clamped)
        flowController?.updateTargetFPS(clamped)
        if let activeStream = stream {
            let updatedSC = makeSCConfiguration(
                width: activeOutputDimensions.width,
                height: activeOutputDimensions.height,
                config: activeConfig
            )
            Task {
                try? await activeStream.updateConfiguration(updatedSC)
            }
        }
    }

    /// Requests a keyframe (skipping if a keyframe is already being transmitted over the ordered queue).
    /// If the screen is currently static, immediately re-encodes the retained last pixelBuffer with a 0.5s bandwidth budget
    /// and arms progressive sharpening for remaining crisp text detail.
    public func requestKeyframe() {
        if isSendingKeyframeProvider?() == true {
            return
        }
        videoEncoder.requestKeyframe()
        videoQueue.async { [weak self] in
            guard let self else { return }
            if self.isSendingKeyframeProvider?() == true { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard (now - self.lastKeyframeReencodeAt) >= 0.15 else { return }
            guard (now - self.lastLiveCaptureAt) >= 0.04 else { return }

            let keyBudget = (self.keyframeBudgetProvider?()).map { VideoEncoder.EncodeRateBudget.keyframeBudget(maxFrameBytes: $0) }
            if let slot = self.pendingSlot {
                self.pendingSlot = nil
                self.lastKeyframeReencodeAt = now
                self.sharpener?.armAfterBudgetedKeyframe(now: now)
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: slot.pixelBuffer,
                    pts: slot.pts,
                    ackedInputID: slot.ackedInputID,
                    capturedInputIDs: slot.capturedInputIDs,
                    fromPendingSlot: true,
                    isRecoveryKeyframe: false,
                    forceKeyframeOverride: true,
                    rateBudget: keyBudget
                )
            } else if let last = self.lastCapturedBuffer {
                self.lastKeyframeReencodeAt = now
                self.sharpener?.armAfterBudgetedKeyframe(now: now)
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: last.pixelBuffer,
                    pts: last.pts,
                    ackedInputID: 0,
                    capturedInputIDs: [],
                    fromPendingSlot: false,
                    isRecoveryKeyframe: false,
                    forceKeyframeOverride: true,
                    rateBudget: keyBudget
                )
            }
        }
    }

    /// Encodes one small progressive high-quality P-frame pass (<= 0.1s bandwidth budget) for static-screen sharpening.
    /// Does not cancel any in-flight frame; skips cleanly if live motion arrived or a keyframe is being transmitted.
    public func emitSharpeningPass(_ pass: StaticScreenSharpener.SharpenPass) {
        videoQueue.async { [weak self] in
            guard let self,
                  self.pendingSlot == nil,
                  !(self.isSendingKeyframeProvider?() ?? false),
                  let flow = self.flowController,
                  flow.inFlightCount == 0,
                  let last = self.lastCapturedBuffer else {
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard (now - self.lastLiveCaptureAt) >= 0.18 else { return }

            self.encodeSlotOnVideoQueue(
                pixelBuffer: last.pixelBuffer,
                pts: last.pts,
                ackedInputID: 0,
                capturedInputIDs: [],
                fromPendingSlot: false,
                isRecoveryKeyframe: false,
                forceKeyframeOverride: false,
                rateBudget: .sharpening(bitrateKbps: pass.targetBitrateKbps, maxFrameBytes: pass.maxFrameBytes)
            )
        }
    }

    /// Triggered immediately when a UDP `FrameAckPacket` frees an in-flight slot OR a keyframe finishes transmitting,
    /// so the waiting latest frame (including the final static scene after motion stops) is encoded without waiting for a new capture.
    public func drainPendingSlotIfReady() {
        videoQueue.async { [weak self] in
            guard let self, let flow = self.flowController, let slot = self.pendingSlot else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let sendingKey = self.isSendingKeyframeProvider?() ?? false
            guard flow.canEncodeNow(now: now, isSendingKeyframe: sendingKey) else { return }
            self.pendingSlot = nil
            self.encodeSlotOnVideoQueue(
                pixelBuffer: slot.pixelBuffer,
                pts: slot.pts,
                ackedInputID: slot.ackedInputID,
                capturedInputIDs: slot.capturedInputIDs,
                fromPendingSlot: true,
                isRecoveryKeyframe: false
            )
        }
    }

    /// Emits a low-frequency recovery keyframe (<= 0.5s bandwidth budget) when UDP ACKs have stalled to probe path recovery.
    /// Skips cleanly if a keyframe is already being transmitted.
    public func sendRecoveryKeyframe() {
        videoQueue.async { [weak self] in
            guard let self else { return }
            if self.isSendingKeyframeProvider?() == true { return }
            let now = ProcessInfo.processInfo.systemUptime
            let keyBudget = (self.keyframeBudgetProvider?()).map { VideoEncoder.EncodeRateBudget.keyframeBudget(maxFrameBytes: $0) }
            if let slot = self.pendingSlot {
                self.pendingSlot = nil
                self.sharpener?.armAfterBudgetedKeyframe(now: now)
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: slot.pixelBuffer,
                    pts: slot.pts,
                    ackedInputID: slot.ackedInputID,
                    capturedInputIDs: slot.capturedInputIDs,
                    fromPendingSlot: true,
                    isRecoveryKeyframe: true,
                    rateBudget: keyBudget
                )
            } else if let last = self.lastCapturedBuffer {
                self.sharpener?.armAfterBudgetedKeyframe(now: now)
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: last.pixelBuffer,
                    pts: last.pts,
                    ackedInputID: 0,
                    capturedInputIDs: [],
                    fromPendingSlot: false,
                    isRecoveryKeyframe: true,
                    rateBudget: keyBudget
                )
            }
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
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, min(60, config.fps))))
        // Buffer budget: 1 SCKit capture + 1 VideoToolbox active encode (MaxFrameDelayCount=1)
        // + 1 pre-encode waiting slot + 1 ACK-stall recovery buffer + 2 headroom = 6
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

            lastLiveCaptureAt = now
            lastCapturedBuffer = (pixelBuffer: pixelBuffer, pts: pts)
            sharpener?.onScreenChanged(now: now, dirtyAreaRatio: dirtyRatio)

            let captured = inputCaptureTracker?.onFrameCaptured(at: now)
            var newCapturedIDs = carryOverDroppedInputIDs + (captured?.resolution.capturedInputIDs ?? [])
            carryOverDroppedInputIDs.removeAll()
            var newAckedID = max(newCapturedIDs.max() ?? 0, captured?.resolution.ackedInputID ?? 0)
            let expiredIDs = captured?.expiredNoChangeIDs ?? []
            if !expiredIDs.isEmpty {
                onFrameCaptured?(0, 0, [], expiredIDs)
            }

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
                        ackedInputID: newAckedID,
                        capturedInputIDs: newCapturedIDs,
                        fromPendingSlot: false,
                        isRecoveryKeyframe: false
                    )

                case .deferToWaitingSlot:
                    // Overwrite single waiting slot without encoding; accumulate captured input IDs so clicks are reflected when sent.
                    let mergedIDs = (pendingSlot?.capturedInputIDs ?? []) + newCapturedIDs
                    let mergedAck = max(pendingSlot?.ackedInputID ?? 0, newAckedID)
                    pendingSlot = PendingCaptureSlot(
                        pixelBuffer: pixelBuffer,
                        pts: pts,
                        capturedInputIDs: mergedIDs,
                        ackedInputID: mergedAck
                    )
                }
            } else {
                encodeSlotOnVideoQueue(
                    pixelBuffer: pixelBuffer,
                    pts: pts,
                    ackedInputID: newAckedID,
                    capturedInputIDs: newCapturedIDs,
                    fromPendingSlot: false,
                    isRecoveryKeyframe: false
                )
            }

        case .audio:
            audioEncoder.encode(sampleBuffer: sampleBuffer)

        default:
            break
        }
    }

    private func encodeSlotOnVideoQueue(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        ackedInputID: UInt32,
        capturedInputIDs: [UInt32],
        fromPendingSlot: Bool,
        isRecoveryKeyframe: Bool,
        forceKeyframeOverride: Bool = false,
        rateBudget: VideoEncoder.EncodeRateBudget? = nil
    ) {
        let flow = self.flowController
        flow?.didBeginEncoding(fromPendingSlot: fromPendingSlot)

        _ = videoEncoder.encode(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            ackedInputID: ackedInputID,
            capturedInputIDs: capturedInputIDs,
            forceKeyframe: isRecoveryKeyframe || forceKeyframeOverride,
            isRecoveryKeyframe: isRecoveryKeyframe,
            rateBudget: rateBudget,
            onDropped: { [weak self] droppedIDs in
                flow?.didDropBeforeOutput()
                if !droppedIDs.isEmpty {
                    self?.videoQueue.async {
                        self?.carryOverDroppedInputIDs.append(contentsOf: droppedIDs)
                    }
                }
            }
        )
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }
}
