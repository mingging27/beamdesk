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

    private var stream: SCStream?
    private var activeConfig: StreamConfig = StreamConfig()
    private var inputCaptureTracker: InputCaptureTracker?
    private var onVideoFrame: VideoEncoder.EncodedFrameHandler?
    private var onAudioPacket: AudioEncoder.EncodedAudioHandler?
    private var onFrameCaptured: FrameCapturedHook?
    private var onStreamError: (@Sendable (Error) -> Void)?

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
        self.onVideoFrame = onVideoFrame
        self.onAudioPacket = onAudioPacket
        self.onFrameCaptured = onFrameCaptured
        self.onStreamError = onError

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
        videoEncoder.invalidate()
        audioEncoder.stop()
    }

    public func updateBitrate(kbps: Int) {
        videoEncoder.updateBitrate(kbps: kbps)
    }

    public func requestKeyframe() {
        videoEncoder.requestKeyframe()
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
        sc.queueDepth = 3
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

            let captured = inputCaptureTracker?.onFrameCaptured()
            let ackedID = captured?.resolution.ackedInputID ?? 0
            let frameID = videoEncoder.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, ackedInputID: ackedID)

            if let captured, (!captured.resolution.capturedInputIDs.isEmpty || !captured.expiredNoChangeIDs.isEmpty) {
                onFrameCaptured?(frameID, ackedID, captured.resolution.capturedInputIDs, captured.expiredNoChangeIDs)
            }

        case .audio:
            audioEncoder.encode(sampleBuffer: sampleBuffer)

        default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }
}
