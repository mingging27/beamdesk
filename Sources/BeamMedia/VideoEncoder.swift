#if os(macOS)
import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import BeamCore

/// Ultra-low-latency hardware HEVC / H.264 encoder powered by Apple Silicon VideoToolbox (max 60fps).
/// - Lock-free VideoToolbox concurrency: ALL `VTCompressionSession*` and `VTSessionSetProperty` calls execute on a
///   single dedicated serial `encodeQueue` with ZERO locks held; VT completion callbacks NEVER wait on `encodeQueue`.
/// - Disables spontaneous periodic keyframes (`MaxKeyFrameInterval = 1_000_000`, `MaxKeyFrameIntervalDuration = 86_400s`).
/// - Applies `keyframeBudgetProvider` (<= 0.5s bandwidth) to ALL forced keyframes (first frame, moving/static request, recovery).
/// - Assigns wire `frameID`s strictly in encoded OUTPUT order via `EncoderOutputSequencer`.
public final class VideoEncoder: @unchecked Sendable {
    public enum EncodeRateBudget: Sendable, Equatable {
        /// Progressive static-screen sharpening P-frame. Keep the limit the same for all passes of a still screen.
        case sharpening(maxFrameBytes: Int)
        /// Forced keyframe capped at `<= 0.5s` of current bandwidth (remaining sharpness filled in by progressive sharpener).
        case keyframeBudget(maxFrameBytes: Int)
    }

    /// One picture to encode. Afterwards either `onEncoded` or `onDropped` is called, unless the encoder was
    /// reconfigured or stopped in the meantime.
    public struct Request: @unchecked Sendable {
        /// Nobody writes to it any more, so it may move to the encoder's queue.
        public let pixelBuffer: CVPixelBuffer
        public let presentationTime: CMTime
        public let ackedInputID: UInt32
        public let capturedInputIDs: [UInt32]
        public let forceKeyframe: Bool
        public let isRecoveryKeyframe: Bool
        public let rateBudget: EncodeRateBudget?
        /// Drops the picture when it belongs to another pipeline than the one now configured. nil skips that check.
        public let pipelineGeneration: UInt64?
        public let onEncoded: (@Sendable (_ bytes: Int) -> Void)?
        public let onDropped: (@Sendable () -> Void)?

        public init(
            pixelBuffer: CVPixelBuffer,
            presentationTime: CMTime,
            ackedInputID: UInt32 = 0,
            capturedInputIDs: [UInt32] = [],
            forceKeyframe: Bool = false,
            isRecoveryKeyframe: Bool = false,
            rateBudget: EncodeRateBudget? = nil,
            pipelineGeneration: UInt64? = nil,
            onEncoded: (@Sendable (_ bytes: Int) -> Void)? = nil,
            onDropped: (@Sendable () -> Void)? = nil
        ) {
            self.pixelBuffer = pixelBuffer
            self.presentationTime = presentationTime
            self.ackedInputID = ackedInputID
            self.capturedInputIDs = capturedInputIDs
            self.forceKeyframe = forceKeyframe
            self.isRecoveryKeyframe = isRecoveryKeyframe
            self.rateBudget = rateBudget
            self.pipelineGeneration = pipelineGeneration
            self.onEncoded = onEncoded
            self.onDropped = onDropped
        }
    }

    public struct Output: Sendable {
        public let frame: EncodedVideoFrame
        public let encodeMs: Double
        public let capturedInputIDs: [UInt32]
        public let isRecoveryKeyframe: Bool
    }

    public typealias EncodedFrameHandler = @Sendable (Output) -> Void

    /// What has to be known about a submitted picture when VideoToolbox answers.
    private struct Submission: Sendable {
        let request: Request
        let callbackGeneration: UInt64
        let isForcedKeyframe: Bool
        let submittedAtNs: UInt64
        let codec: VideoCodec
        let width: UInt16
        let height: UInt16
    }

    /// Dedicated serial queue owning ALL VideoToolbox API calls (session create, property updates, encode, flush, invalidate).
    /// NEVER acquire `callbackLock` around any VideoToolbox call, and NEVER touch `encodeQueue` from inside a VT callback!
    private let encodeQueue = DispatchQueue(label: "com.beamdesk.host.video.encode", qos: .userInteractive)
    /// Lightweight lock protecting ONLY pure-Swift callback state.
    private let callbackLock = NSLock()

    // Owned EXCLUSIVELY by `encodeQueue` (never touched under `callbackLock` or from VT callbacks)
    private var session: VTCompressionSession?
    private var codec: VideoCodec = .hevc
    private var width: Int32 = Int32(StreamLimits.codingMinLongEdge)
    private var height: Int32 = 1080
    private var fps: Int = StreamLimits.maxFPS
    private var bitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps
    private var hasCustomRateBudgetApplied: Bool = false
    private var hasEncodedAnyFrameInSession: Bool = false
    private var keyframeBudgetProvider: (@Sendable () -> Int)?
    private var currentPipelineGeneration: UInt64 = 0

    // Protected by `callbackLock` (pure Swift memory — zero VideoToolbox calls!)
    private var activeCallbackGeneration: UInt64 = 0
    private var onEncodedFrame: EncodedFrameHandler?

    /// Strictly monotonic across the entire app lifetime (never reset on configure/reconfigure).
    private let sequencer = EncoderOutputSequencer()
    private let ptsAdjuster = MonotonicPTSAdjuster()

    public init() {}

    deinit {
        invalidate()
    }

    // MARK: - Session

    public func configure(
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        bitrateKbps: Int,
        pipelineGeneration: UInt64 = 0,
        keyframeBudgetProvider: (@Sendable () -> Int)? = nil,
        onEncodedFrame: @escaping EncodedFrameHandler
    ) throws {
        // Silence any in-flight callbacks from prior session BEFORE tearing down on `encodeQueue`
        startCallbackGeneration(handler: nil)

        try encodeQueue.sync {
            invalidateOnEncodeQueue()

            self.width = Int32(max(2, (width / 2) * 2))
            self.height = Int32(max(2, (height / 2) * 2))
            self.fps = StreamLimits.clampFPS(fps)
            self.codec = codec
            self.bitrateKbps = StreamLimits.clampBitrateKbps(bitrateKbps)
            self.keyframeBudgetProvider = keyframeBudgetProvider
            self.currentPipelineGeneration = pipelineGeneration
            // NOTE: Never reset sequencer's monotonic frameID; mid-session settings changes keep frameIDs increasing!
            self.ptsAdjuster.reset()
            self.sequencer.requestKeyframe()

            let keyframeBudget = keyframeBudgetProvider?()
            self.session = try makeSessionOnEncodeQueue(keyframeBudgetBytes: keyframeBudget)
            self.hasCustomRateBudgetApplied = keyframeBudget != nil

            // Once more: a picture that was still queued went to the old session after the callbacks were silenced.
            startCallbackGeneration(handler: onEncodedFrame)
        }
    }

    /// From now on, answers about pictures submitted before are ignored.
    private func startCallbackGeneration(handler: EncodedFrameHandler?) {
        callbackLock.withLock {
            activeCallbackGeneration &+= 1
            onEncodedFrame = handler
        }
    }

    private func makeSessionOnEncodeQueue(keyframeBudgetBytes: Int?) throws -> VTCompressionSession {
        let imageBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let candidateSpecs: [[CFString: Any]?] = [
            [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true],
            nil
        ]

        var session: VTCompressionSession?
        var status: OSStatus = kVTCouldNotFindVideoEncoderErr
        for spec in candidateSpecs where session == nil {
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary?,
                imageBufferAttributes: imageBufferAttrs as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
        }
        guard status == noErr, let created = session else {
            throw NSError(
                domain: "BeamHost.VideoEncoder",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "VideoToolbox 인코더 생성 실패 (OSStatus: \(status))"]
            )
        }

        // The fastest settings measured on the MacBook Air at 2360x1534 and 60 fps: 10.6 ms per frame (median), against
        // 32.5 ms without PrioritizeEncodingSpeedOverQuality, MaximizePowerEfficiency = false and MaxFrameDelayCount = 1.
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        // Suppress spontaneous periodic keyframes (emit ONLY on first frame, reconfigure, client request, or ACK-stall recovery).
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1_000_000 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 86_400.0 as CFNumber)

        let profile: CFString = (codec == .hevc)
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_High_AutoLevel
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)

        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        if let keyframeBudgetBytes {
            applyKeyframeBudgetOnEncodeQueue(session: created, maxFrameBytes: keyframeBudgetBytes)
        } else {
            applyBitrateOnEncodeQueue(session: created, kbps: bitrateKbps)
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
        return created
    }

    /// Invalidates the active VideoToolbox session synchronously on `encodeQueue` with ZERO locks held.
    /// Guarantees no further callbacks from the invalidated session will be delivered to handlers after returning.
    public func invalidate() {
        startCallbackGeneration(handler: nil)
        encodeQueue.sync {
            invalidateOnEncodeQueue()
        }
    }

    private func invalidateOnEncodeQueue() {
        if let s = session {
            session = nil
            VTCompressionSessionInvalidate(s)
        }
        hasCustomRateBudgetApplied = false
        hasEncodedAnyFrameInSession = false
    }

    /// Flushes any pending asynchronous frame out of VideoToolbox on `encodeQueue` (zero locks held).
    public func flush() {
        encodeQueue.sync {
            if let active = self.session {
                VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
            }
        }
    }

    // MARK: - Rate

    public func updateBitrate(kbps: Int) {
        let clamped = StreamLimits.clampBitrateKbps(kbps)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.bitrateKbps = clamped
            self.hasCustomRateBudgetApplied = false
            if let session = self.session {
                self.applyBitrateOnEncodeQueue(session: session, kbps: clamped)
            }
        }
    }

    public func updateFPS(_ newFPS: Int) {
        let clamped = StreamLimits.clampFPS(newFPS)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.fps = clamped
            if let session = self.session {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: clamped as CFNumber)
                // Never overwrite MaxKeyFrameInterval here — spontaneous periodic keyframes stay disabled.
            }
        }
    }

    /// Limits how large the next frame may get. Returns the session to use, or nil when a new one could not be made.
    private func limitNextFrameOnEncodeQueue(to requested: EncodeRateBudget?, isForcedKeyframe: Bool) -> VTCompressionSession? {
        guard let session else { return nil }
        // No forced keyframe goes without a limit, so that none of them stalls the link.
        let budget = requested ?? (isForcedKeyframe ? keyframeBudgetProvider.map { EncodeRateBudget.keyframeBudget(maxFrameBytes: $0()) } : nil)
        switch budget {
        case let .sharpening(maxFrameBytes):
            applySharpeningBudgetOnEncodeQueue(session: session, maxFrameBytes: maxFrameBytes)
        case let .keyframeBudget(maxFrameBytes) where isForcedKeyframe && hasEncodedAnyFrameInSession:
            // Apple Silicon hardware HEVC accumulates VBV bit surplus across low-bitrate coding P-frames
            // and ignores mid-stream DataRateLimits drops (emitting 220~350KB IDR spikes).
            // Draining & recreating a fresh session on rare mid-stream forced keyframes resets VBV cleanly
            // so the IDR frame honors `keyframeBudget` (~30~65KB instead of 240KB -> ~200ms faster recovery!).
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            self.session = try? makeSessionOnEncodeQueue(keyframeBudgetBytes: maxFrameBytes)
        case let .keyframeBudget(maxFrameBytes):
            applyKeyframeBudgetOnEncodeQueue(session: session, maxFrameBytes: maxFrameBytes)
        case nil:
            if hasCustomRateBudgetApplied { applyBitrateOnEncodeQueue(session: session, kbps: bitrateKbps) }
        }
        hasCustomRateBudgetApplied = budget != nil
        return self.session
    }

    private func applyBitrateOnEncodeQueue(session: VTCompressionSession, kbps: Int) {
        let bitsPerSec = kbps * 1_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSec as CFNumber)
        let maxBytesPerSec = Int(Double(bitsPerSec) / 8.0 * 1.35)
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func applySharpeningBudgetOnEncodeQueue(session: VTCompressionSession, maxFrameBytes: Int) {
        // Only the limit below decides how large the frame gets; 12 and 40 Mbps gave identical frames.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (StreamLimits.defaultCodingBitrateKbps * 1_000) as CFNumber)
        let limits: [NSNumber] = [NSNumber(value: max(4_000, maxFrameBytes)), NSNumber(value: 0.10)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func applyKeyframeBudgetOnEncodeQueue(session: VTCompressionSession, maxFrameBytes: Int) {
        let safeBytes = max(16_000, maxFrameBytes)
        // Target keyframe <= 0.5s of current bandwidth (sharpness filled in by progressive sharpener)
        let targetBps = min(self.bitrateKbps * 1_000, safeBytes * 16)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: max(StreamLimits.minBitrateKbps * 1_000, targetBps) as CFNumber)
        let limits: [NSNumber] = [NSNumber(value: safeBytes), NSNumber(value: 0.50)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    // MARK: - Encoding

    /// The next picture becomes a keyframe.
    public func requestKeyframe() {
        sequencer.requestKeyframe()
    }

    /// Submits a picture to VideoToolbox on `encodeQueue` (zero locks held during VT calls!).
    /// Its wire `frameID` is NOT allocated until VideoToolbox emits the compressed frame.
    public func encode(_ request: Request) {
        encodeQueue.async { [weak self] in self?.submitOnEncodeQueue(request) }
    }

    private func submitOnEncodeQueue(_ request: Request) {
        guard session != nil, request.pipelineGeneration ?? currentPipelineGeneration == currentPipelineGeneration else {
            request.onDropped?()
            return
        }
        let isForcedKeyframe = sequencer.beginSubmit(forceKeyframe: request.forceKeyframe)
        guard let session = limitNextFrameOnEncodeQueue(to: request.rateBudget, isForcedKeyframe: isForcedKeyframe) else {
            dropped(request, wasForcedKeyframe: isForcedKeyframe)
            return
        }
        hasEncodedAnyFrameInSession = true

        let submission = Submission(
            request: request,
            callbackGeneration: callbackLock.withLock { activeCallbackGeneration },
            isForcedKeyframe: isForcedKeyframe,
            submittedAtNs: DispatchTime.now().uptimeNanoseconds,
            codec: codec,
            width: UInt16(width),
            height: UInt16(height)
        )
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: request.pixelBuffer,
            presentationTimeStamp: nextPresentationTimeOnEncodeQueue(for: request.presentationTime),
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            frameProperties: isForcedKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { [weak self] status, infoFlags, sampleBuffer in
            // Callback NEVER touches `encodeQueue` and NEVER calls VideoToolbox APIs!
            guard let self,
                  self.callbackLock.withLock({ self.activeCallbackGeneration }) == submission.callbackGeneration else { return }
            guard status == noErr, !infoFlags.contains(.frameDropped), let sampleBuffer,
                  self.deliver(sampleBuffer, of: submission) else {
                self.dropped(request, wasForcedKeyframe: isForcedKeyframe)
                return
            }
        }
        if status != noErr {
            dropped(request, wasForcedKeyframe: isForcedKeyframe)
        }
    }

    /// VideoToolbox needs strictly increasing times, also when the same picture is encoded again.
    private func nextPresentationTimeOnEncodeQueue(for captureTime: CMTime) -> CMTime {
        let captureUs = captureTime.isNumeric && captureTime.timescale > 0
            ? Int64((CMTimeGetSeconds(captureTime) * 1_000_000.0).rounded())
            : Int64(DispatchTime.now().uptimeNanoseconds / 1_000)
        return CMTime(value: ptsAdjuster.nextPTSUs(candidatePTSUs: captureUs), timescale: 1_000_000)
    }

    private func dropped(_ request: Request, wasForcedKeyframe: Bool) {
        sequencer.markDroppedOrFailed(wasForcedKeyframe: wasForcedKeyframe)
        request.onDropped?()
    }

    /// Hands a compressed frame on. Returns false when there is nothing usable in it.
    private func deliver(_ sampleBuffer: CMSampleBuffer, of submission: Submission) -> Bool {
        let isKeyframe = Self.isKeyframe(sampleBuffer)
        guard let payload = Self.payload(of: sampleBuffer, isKeyframe: isKeyframe, codec: submission.codec) else { return false }
        let encodeNs = DispatchTime.now().uptimeNanoseconds - submission.submittedAtNs
        let handler = callbackLock.withLock {
            activeCallbackGeneration == submission.callbackGeneration ? onEncodedFrame : nil
        }
        guard let handler else { return false }

        // Allocate wire frameID ONLY now in actual encoded output order (zero false loss gaps on drops!)
        let frameID = sequencer.allocateOutputFrameID()
        if submission.isForcedKeyframe && !isKeyframe {
            sequencer.requestKeyframe()
        }
        let request = submission.request
        request.onEncoded?(payload.count)
        handler(Output(
            frame: EncodedVideoFrame(
                frameID: frameID,
                timestampUs: submission.submittedAtNs / 1_000,
                codec: submission.codec,
                isKeyframe: isKeyframe,
                width: submission.width,
                height: submission.height,
                ackedInputID: request.ackedInputID,
                encodeTimeUs: UInt32(clamping: encodeNs / 1_000),
                payload: payload
            ),
            encodeMs: Double(encodeNs) / 1_000_000,
            capturedInputIDs: request.capturedInputIDs,
            isRecoveryKeyframe: request.isRecoveryKeyframe
        ))
        return true
    }

    private static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return false }
        return first[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }

    /// `[parameter set count:1]`, then `[length:2][parameter set]` for each of them, then the compressed picture.
    private static func payload(of sampleBuffer: CMSampleBuffer, isKeyframe: Bool, codec: VideoCodec) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let pictureBytes = CMBlockBufferGetDataLength(block)
        guard pictureBytes > 0 else { return nil }

        let format = isKeyframe ? CMSampleBufferGetFormatDescription(sampleBuffer) : nil
        let parameterSets = format.map { Self.parameterSets(in: $0, codec: codec).prefix(255) } ?? []
        var payload = Data([UInt8(parameterSets.count)])
        for parameterSet in parameterSets {
            payload.appendBigEndian(UInt16(parameterSet.count))
            payload.append(parameterSet)
        }

        let headerBytes = payload.count
        payload.append(Data(count: pictureBytes))
        let status = payload.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: pictureBytes, destination: bytes.baseAddress! + headerBytes)
        }
        return status == kCMBlockBufferNoErr ? payload : nil
    }

    private static func parameterSets(in format: CMFormatDescription, codec: VideoCodec) -> [Data] {
        let read = codec == .hevc
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var count = 0
        guard read(format, 0, nil, nil, &count, nil) == noErr else { return [] }
        return (0..<count).compactMap { index in
            var bytes: UnsafePointer<UInt8>?
            var size = 0
            guard read(format, index, &bytes, &size, nil, nil) == noErr, let bytes, size > 0 else { return nil }
            return Data(bytes: bytes, count: size)
        }
    }
}
#endif
