import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import AppKit
import BeamCore

/// Zero-copy GPU screen & optional system audio capture engine powered by ScreenCaptureKit (max 60fps).
public final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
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
    private var inputCaptureTracker: InputCaptureTracker?
    private var flowController: InFlightFrameController?
    private var onVideoFrame: VideoEncoder.EncodedFrameHandler?
    private var onAudioPacket: AudioEncoder.EncodedAudioHandler?
    private var onFrameCaptured: FrameCapturedHook?
    private var onStreamError: (@Sendable (Error) -> Void)?

    // Accessed exclusively on `videoQueue`
    private var pendingSlot: PendingCaptureSlot?
    private var lastCapturedBuffer: (pixelBuffer: CVPixelBuffer, pts: CMTime)?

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
        inputCaptureTracker: InputCaptureTracker,
        flowController: InFlightFrameController,
        onVideoFrame: @escaping VideoEncoder.EncodedFrameHandler,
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
            clientPixelSize: clientPixelSize
        )

        try videoEncoder.configure(
            width: outW,
            height: outH,
            fps: clampedConfig.fps,
            codec: clampedConfig.codec,
            bitrateKbps: clampedConfig.targetBitrateKbps,
            onEncodedFrame: onVideoFrame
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
        }
        videoEncoder.invalidate()
        audioEncoder.stop()
    }

    public func updateBitrate(kbps: Int) {
        videoEncoder.updateBitrate(kbps: kbps)
    }

    public func requestKeyframe() {
        videoEncoder.requestKeyframe()
    }

    /// Triggered immediately when a UDP `FrameAckPacket` frees an in-flight slot so the waiting latest frame
    /// (including the final static scene after screen motion stops) is encoded and sent without waiting for a new capture.
    public func drainPendingSlotIfReady() {
        videoQueue.async { [weak self] in
            guard let self, let flow = self.flowController, let slot = self.pendingSlot else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard flow.onCaptureArrival(now: now) == .encodeImmediately else { return }
            self.pendingSlot = nil
            self.encodeSlotOnVideoQueue(
                pixelBuffer: slot.pixelBuffer,
                pts: slot.pts,
                ackedInputID: slot.ackedInputID,
                capturedInputIDs: slot.capturedInputIDs,
                fromPendingSlot: true,
                isRecoveryKeyframe: false,
                now: now
            )
        }
    }

    /// Emits a low-frequency recovery keyframe when UDP ACKs have stalled to probe path recovery.
    public func sendRecoveryKeyframe() {
        videoQueue.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let slot = self.pendingSlot {
                self.pendingSlot = nil
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: slot.pixelBuffer,
                    pts: slot.pts,
                    ackedInputID: slot.ackedInputID,
                    capturedInputIDs: slot.capturedInputIDs,
                    fromPendingSlot: true,
                    isRecoveryKeyframe: true,
                    now: now
                )
            } else if let last = self.lastCapturedBuffer {
                self.encodeSlotOnVideoQueue(
                    pixelBuffer: last.pixelBuffer,
                    pts: last.pts,
                    ackedInputID: 0,
                    capturedInputIDs: [],
                    fromPendingSlot: false,
                    isRecoveryKeyframe: true,
                    now: now
                )
            }
        }
    }

    private func computeOutputDimensions(
        for display: SCDisplay,
        preset: ResolutionPreset,
        clientPixelSize: (width: Int, height: Int)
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
            return CodingResolutionCalculator.compute(
                macPixelWidth: nativeW,
                macPixelHeight: nativeH,
                clientPixelWidth: clientPixelSize.width,
                clientPixelHeight: clientPixelSize.height,
                maxLongEdge: CodingResolutionCalculator.iPadAir4MaxLongEdge
            )
        }

        let maxEdge = Double(preset.maxLongEdge ?? 3840)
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

            lastCapturedBuffer = (pixelBuffer: pixelBuffer, pts: pts)

            let captured = inputCaptureTracker?.onFrameCaptured(at: now)
            let newCapturedIDs = captured?.resolution.capturedInputIDs ?? []
            let newAckedID = captured?.resolution.ackedInputID ?? 0
            let expiredIDs = captured?.expiredNoChangeIDs ?? []
            if !expiredIDs.isEmpty {
                onFrameCaptured?(0, 0, [], expiredIDs)
            }

            if let flow = flowController {
                switch flow.onCaptureArrival(now: now) {
                case .encodeImmediately:
                    var mergedIDs = newCapturedIDs
                    var mergedAck = newAckedID
                    if let prev = pendingSlot {
                        mergedIDs = prev.capturedInputIDs + newCapturedIDs
                        mergedAck = max(prev.ackedInputID, newAckedID)
                        pendingSlot = nil
                    }
                    encodeSlotOnVideoQueue(
                        pixelBuffer: pixelBuffer,
                        pts: pts,
                        ackedInputID: mergedAck,
                        capturedInputIDs: mergedIDs,
                        fromPendingSlot: false,
                        isRecoveryKeyframe: false,
                        now: now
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
                    isRecoveryKeyframe: false,
                    now: now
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
        now: TimeInterval
    ) {
        let flow = self.flowController
        let estimatedBytes = max(1_200, (activeConfig.targetBitrateKbps * 1_000 / 8) / max(1, activeConfig.fps))
        let frameID = videoEncoder.encode(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            ackedInputID: ackedInputID,
            forceKeyframe: isRecoveryKeyframe,
            beforeSubmit: { assignedID in
                flow?.didSubmitFrame(
                    frameID: assignedID,
                    wireBytes: estimatedBytes,
                    fromPendingSlot: fromPendingSlot,
                    isRecoveryKeyframe: isRecoveryKeyframe,
                    now: now
                )
            },
            onSubmitFailed: { failedID in
                flow?.cancelUnackedFrame(failedID)
            }
        )

        if frameID != 0, !capturedInputIDs.isEmpty {
            onFrameCaptured?(frameID, ackedInputID, capturedInputIDs, [])
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }
}
