import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import BeamCore

/// Ultra-low-latency hardware HEVC / H.264 encoder powered by Apple Silicon VideoToolbox (max 60fps).
/// - Zero B-frames (`AllowFrameReordering = false`), `RealTime = true`, `MaxFrameDelayCount = 1`.
/// - Disables spontaneous periodic keyframes (`MaxKeyFrameInterval = 1_000_000`, `MaxKeyFrameIntervalDuration = 86_400s`).
/// - Assigns wire `frameID`s strictly in encoded OUTPUT order via `EncoderOutputSequencer` (dropped frames never create false loss holes,
///   and dropped forced keyframes automatically re-arm for the next frame).
public final class VideoEncoder: @unchecked Sendable {
    public enum EncodeRateBudget: Sendable, Equatable {
        /// Progressive static-screen sharpening P-frame capped at `<= 0.1s` of link bandwidth.
        case sharpening(bitrateKbps: Int, maxFrameBytes: Int)
        /// Recovery/requested keyframe capped at `<= 0.5s` of current bandwidth (sharpness filled in by progressive sharpener).
        case keyframeBudget(maxFrameBytes: Int)
    }

    public typealias EncodedFrameHandler = @Sendable (
        _ frame: EncodedVideoFrame,
        _ encodeMs: Double,
        _ capturedInputIDs: [UInt32],
        _ isRecoveryKeyframe: Bool
    ) -> Void

    public typealias EncodeDroppedHandler = @Sendable (_ capturedInputIDs: [UInt32]) -> Void

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var codec: VideoCodec = .hevc
    private var width: Int32 = 1920
    private var height: Int32 = 1080
    private var fps: Int = 60
    private var bitrateKbps: Int = 12_000
    /// Strictly monotonic across the entire app lifetime (never reset on configure/reconfigure).
    private let sequencer = EncoderOutputSequencer()
    private let ptsAdjuster = MonotonicPTSAdjuster()
    private var onEncodedFrame: EncodedFrameHandler?
    private var submitTimesNs: [UInt64: UInt64] = [:]
    private var hasCustomRateBudgetApplied: Bool = false

    public init() {}

    deinit {
        invalidate()
    }

    public var lastAllocatedFrameID: UInt32 {
        sequencer.currentFrameID
    }

    public func configure(
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        bitrateKbps: Int,
        onEncodedFrame: @escaping EncodedFrameHandler
    ) throws {
        let evenW = Int32(max(2, (width / 2) * 2))
        let evenH = Int32(max(2, (height / 2) * 2))

        try lock.withLock {
            invalidateLocked()
            self.width = evenW
            self.height = evenH
            self.fps = max(15, min(60, fps))
            self.codec = codec
            self.bitrateKbps = max(800, bitrateKbps)
            self.onEncodedFrame = onEncodedFrame
            // NOTE: Never reset sequencer's monotonic frameID here; mid-session settings changes must keep frameIDs increasing!
            self.ptsAdjuster.reset()
            self.sequencer.requestKeyframe()
            self.submitTimesNs.removeAll()
            self.hasCustomRateBudgetApplied = false

            let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

            let imageBufferAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]

            // Prefer true Hardware Accelerated HEVC/H264 WITHOUT EnableLowLatencyRateControl:
            // Empirical measurements on Apple Silicon at 2360x1534 proved EnableLowLatencyRateControl=true
            // falls back to software encoding (HW=false) and drops ~69% of frames, whereas Hardware + RealTime +
            // AllowFrameReordering=false + MaxFrameDelayCount=1 runs in hardware (0% drops, p50=8.84ms, p95=9.12ms)
            // and emits single frames immediately without waiting for a subsequent frame.
            let candidateSpecs: [[CFString: Any]?] = [
                [
                    kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
                ],
                nil
            ]

            var newSession: VTCompressionSession?
            var status: OSStatus = kVTCouldNotFindVideoEncoderErr

            for spec in candidateSpecs {
                var attempt: VTCompressionSession?
                status = VTCompressionSessionCreate(
                    allocator: kCFAllocatorDefault,
                    width: evenW,
                    height: evenH,
                    codecType: cmCodec,
                    encoderSpecification: spec as CFDictionary?,
                    imageBufferAttributes: imageBufferAttrs as CFDictionary,
                    compressedDataAllocator: nil,
                    outputCallback: nil,
                    refcon: nil,
                    compressionSessionOut: &attempt
                )
                if status == noErr, let attempt {
                    newSession = attempt
                    break
                }
            }

            guard status == noErr, let created = newSession else {
                throw NSError(
                    domain: "BeamHost.VideoEncoder",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "VideoToolbox 인코더 생성 실패 (OSStatus: \(status))"]
                )
            }

            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: self.fps as CFNumber)
            // Suppress spontaneous periodic keyframes (emit ONLY on first frame, reconfigure, client request, or ACK-stall recovery).
            // Verified on Apple Silicon VideoToolbox: 0 still emits every 120 frames, while 1_000_000 / 86_400s emits 0 spontaneous keyframes.
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1_000_000 as CFNumber)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 86_400.0 as CFNumber)

            let profile: CFString = (codec == .hevc)
                ? kVTProfileLevel_HEVC_Main_AutoLevel
                : kVTProfileLevel_H264_High_AutoLevel
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)

            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

            applyBitrateLocked(session: created, kbps: self.bitrateKbps)
            VTCompressionSessionPrepareToEncodeFrames(created)
            self.session = created
        }
    }

    public func updateBitrate(kbps: Int) {
        lock.withLock {
            let clamped = max(800, min(40_000, kbps))
            self.bitrateKbps = clamped
            self.hasCustomRateBudgetApplied = false
            if let session {
                applyBitrateLocked(session: session, kbps: clamped)
            }
        }
    }

    public func updateFPS(_ newFPS: Int) {
        lock.withLock {
            let clamped = max(15, min(60, newFPS))
            self.fps = clamped
            if let session {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: clamped as CFNumber)
                // Do NOT reset MaxKeyFrameInterval here — spontaneous periodic keyframes stay disabled!
            }
        }
    }

    /// Temporarily caps a progressive static-screen sharpening P-frame to `<= 0.1s` of link bandwidth (`maxFrameBytes`).
    public func applySharpeningBudget(bitrateKbps: Int, maxFrameBytes: Int) {
        lock.withLock {
            guard let session else { return }
            applySharpeningBudgetLocked(session: session, bitrateKbps: bitrateKbps, maxFrameBytes: maxFrameBytes)
        }
    }

    /// Restores normal stream bitrate and 1s DataRateLimits after a budgeted frame completes.
    public func restoreNormalBitrate() {
        lock.withLock {
            self.hasCustomRateBudgetApplied = false
            if let session {
                applyBitrateLocked(session: session, kbps: self.bitrateKbps)
            }
        }
    }

    public func requestKeyframe() {
        sequencer.requestKeyframe()
    }

    /// Submits a pixelBuffer to VideoToolbox.
    /// Wire `frameID` is NOT allocated until VideoToolbox emits a non-dropped `CMSampleBuffer` in output order.
    /// Returns `true` if submitted to VideoToolbox, `false` if session inactive or synchronous submit failed.
    @discardableResult
    public func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        ackedInputID: UInt32 = 0,
        capturedInputIDs: [UInt32] = [],
        forceKeyframe: Bool = false,
        isRecoveryKeyframe: Bool = false,
        rateBudget: EncodeRateBudget? = nil,
        onDropped: EncodeDroppedHandler? = nil
    ) -> Bool {
        let (activeSession, token, shouldForceKey, activeCodec, w, h, currentFPS) = lock.withLock {
            () -> (VTCompressionSession?, UInt64, Bool, VideoCodec, UInt16, UInt16, Int) in
            guard let s = self.session else { return (nil, 0, false, self.codec, 0, 0, self.fps) }
            let (tok, force) = self.sequencer.beginSubmit(forceKeyframe: forceKeyframe)
            self.submitTimesNs[tok] = DispatchTime.now().uptimeNanoseconds
            if self.submitTimesNs.count > 120 {
                let oldestAllowed = tok > 60 ? tok - 60 : 0
                self.submitTimesNs = self.submitTimesNs.filter { $0.key >= oldestAllowed }
            }

            if let budget = rateBudget {
                switch budget {
                case let .sharpening(kbps, maxBytes):
                    self.applySharpeningBudgetLocked(session: s, bitrateKbps: kbps, maxFrameBytes: maxBytes)
                case let .keyframeBudget(maxBytes):
                    self.applyKeyframeBudgetLocked(session: s, maxFrameBytes: maxBytes)
                }
                self.hasCustomRateBudgetApplied = true
            } else if self.hasCustomRateBudgetApplied {
                self.hasCustomRateBudgetApplied = false
                self.applyBitrateLocked(session: s, kbps: self.bitrateKbps)
            }

            return (s, tok, force, self.codec, UInt16(self.width), UInt16(self.height), self.fps)
        }

        guard let activeSession else {
            onDropped?(capturedInputIDs)
            return false
        }

        var frameProps: CFDictionary?
        if shouldForceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }

        // Guarantee strictly monotonic PTS even when re-encoding a buffered/stored pixelBuffer
        let candidatePTSUs: Int64
        if presentationTimeStamp.isNumeric && presentationTimeStamp.timescale > 0 {
            candidatePTSUs = Int64((CMTimeGetSeconds(presentationTimeStamp) * 1_000_000.0).rounded())
        } else {
            candidatePTSUs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000)
        }
        let safePTSUs = ptsAdjuster.nextPTSUs(candidatePTSUs: candidatePTSUs)
        let monotonicPTS = CMTime(value: safePTSUs, timescale: 1_000_000)

        // Monotonic host uptime in microseconds for NTP clock-offset transport measurement
        let timestampUs = DispatchTime.now().uptimeNanoseconds / 1_000

        let encodeStatus = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: monotonicPTS,
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, currentFPS))),
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, infoFlags, sampleBuffer in
            guard let self else { return }
            // NOTE: Never call VTSessionSetProperty inside VTCompressionSessionEncodeFrame's callback —
            // VideoToolbox holds its internal session lock here and re-entrant property updates deadlock!
            // Normal bitrate is cleanly restored before the next non-budgeted encode() on the caller thread.
            if status != noErr || infoFlags.contains(.frameDropped) || sampleBuffer == nil {
                self.handleDroppedFrame(token: token, wasForcedKeyframe: shouldForceKey, capturedInputIDs: capturedInputIDs, onDropped: onDropped)
                return
            }
            guard let sampleBuffer else {
                self.handleDroppedFrame(token: token, wasForcedKeyframe: shouldForceKey, capturedInputIDs: capturedInputIDs, onDropped: onDropped)
                return
            }
            self.handleEncodedSample(
                sampleBuffer: sampleBuffer,
                token: token,
                wasForcedKeyframe: shouldForceKey,
                timestampUs: timestampUs,
                codec: activeCodec,
                width: w,
                height: h,
                ackedInputID: ackedInputID,
                capturedInputIDs: capturedInputIDs,
                isRecoveryKeyframe: isRecoveryKeyframe,
                onDropped: onDropped
            )
        }
        if encodeStatus != noErr {
            handleDroppedFrame(token: token, wasForcedKeyframe: shouldForceKey, capturedInputIDs: capturedInputIDs, onDropped: onDropped)
            return false
        }
        return true
    }

    /// Flushes any pending asynchronous frame out of VideoToolbox (useful in deterministic verification harnesses).
    public func flush() {
        let active = lock.withLock { self.session }
        if let active {
            VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
        }
    }

    public func invalidate() {
        lock.withLock {
            invalidateLocked()
        }
    }

    private func invalidateLocked() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        submitTimesNs.removeAll()
        hasCustomRateBudgetApplied = false
    }

    private func applyBitrateLocked(session: VTCompressionSession, kbps: Int) {
        let bitsPerSec = kbps * 1_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSec as CFNumber)
        let maxBytesPerSec = Int(Double(bitsPerSec) / 8.0 * 1.35)
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func applySharpeningBudgetLocked(session: VTCompressionSession, bitrateKbps: Int, maxFrameBytes: Int) {
        let clampedKbps = max(1_200, min(40_000, bitrateKbps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (clampedKbps * 1_000) as CFNumber)
        let limits: [NSNumber] = [NSNumber(value: max(4_000, maxFrameBytes)), NSNumber(value: 0.10)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func applyKeyframeBudgetLocked(session: VTCompressionSession, maxFrameBytes: Int) {
        let safeBytes = max(16_000, maxFrameBytes)
        // Target keyframe <= 0.5s of current bandwidth (sharpness filled in by progressive sharpener)
        let targetBps = min(self.bitrateKbps * 1_000, safeBytes * 16)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: max(800_000, targetBps) as CFNumber)
        let limits: [NSNumber] = [NSNumber(value: safeBytes), NSNumber(value: 0.50)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func handleDroppedFrame(
        token: UInt64,
        wasForcedKeyframe: Bool,
        capturedInputIDs: [UInt32],
        onDropped: EncodeDroppedHandler?
    ) {
        lock.withLock {
            _ = self.submitTimesNs.removeValue(forKey: token)
        }
        sequencer.markDroppedOrFailed(wasForcedKeyframe: wasForcedKeyframe)
        onDropped?(capturedInputIDs)
    }

    private func handleEncodedSample(
        sampleBuffer: CMSampleBuffer,
        token: UInt64,
        wasForcedKeyframe: Bool,
        timestampUs: UInt64,
        codec: VideoCodec,
        width: UInt16,
        height: UInt16,
        ackedInputID: UInt32,
        capturedInputIDs: [UInt32],
        isRecoveryKeyframe: Bool,
        onDropped: EncodeDroppedHandler?
    ) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            handleDroppedFrame(token: token, wasForcedKeyframe: wasForcedKeyframe, capturedInputIDs: capturedInputIDs, onDropped: onDropped)
            return
        }

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard blockStatus == kCMBlockBufferNoErr, totalLength > 0, let dataPointer else {
            handleDroppedFrame(token: token, wasForcedKeyframe: wasForcedKeyframe, capturedInputIDs: capturedInputIDs, onDropped: onDropped)
            return
        }

        var paramSets: [Data] = []
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            paramSets = extractParameterSets(from: formatDesc, codec: codec)
        }

        let paramHeaderBytes = paramSets.reduce(1) { $0 + 2 + $1.count }
        var payload = Data(capacity: paramHeaderBytes + totalLength)
        payload.append(UInt8(min(paramSets.count, 255)))
        for pSet in paramSets.prefix(255) {
            payload.appendBigEndian(UInt16(pSet.count))
            payload.append(pSet)
        }
        payload.append(UnsafeBufferPointer(start: UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self), count: totalLength))

        // Allocate wire frameID ONLY now in actual encoded output order (zero false loss gaps on drops!)
        let frameID = sequencer.allocateOutputFrameID()
        if wasForcedKeyframe && !isKeyframe {
            // Encoder ignored force-keyframe hint; re-arm for next frame
            sequencer.requestKeyframe()
        }

        let (handler, encodeMs, encodeUs) = lock.withLock { () -> (EncodedFrameHandler?, Double, UInt32) in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let us: UInt32
            let ms: Double
            if let startNs = self.submitTimesNs.removeValue(forKey: token), nowNs >= startNs {
                let diffNs = nowNs - startNs
                us = UInt32(min(UInt64(UInt32.max), diffNs / 1_000))
                ms = Double(diffNs) / 1_000_000.0
            } else {
                us = 0
                ms = 0
            }
            return (self.onEncodedFrame, ms, us)
        }

        let frame = EncodedVideoFrame(
            frameID: frameID,
            timestampUs: timestampUs,
            codec: codec,
            isKeyframe: isKeyframe,
            width: width,
            height: height,
            ackedInputID: ackedInputID,
            encodeTimeUs: encodeUs,
            payload: payload
        )
        handler?(frame, encodeMs, capturedInputIDs, isRecoveryKeyframe)
    }

    private func extractParameterSets(from formatDesc: CMFormatDescription, codec: VideoCodec) -> [Data] {
        var sets: [Data] = []
        var count: Int = 0
        if codec == .hevc {
            let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, count > 0 else { return [] }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: i,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        } else {
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, count > 0 else { return [] }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: i,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        }
        return sets
    }
}
