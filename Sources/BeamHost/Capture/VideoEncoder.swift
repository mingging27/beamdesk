import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import BeamCore

/// Ultra-low-latency hardware HEVC / H.264 encoder powered by Apple Silicon VideoToolbox (max 60fps).
/// Zero B-frames, real-time low-latency rate control, live dynamic bitrate updates, and self-describing keyframes.
public final class VideoEncoder: @unchecked Sendable {
    public typealias EncodedFrameHandler = @Sendable (EncodedVideoFrame, Double) -> Void

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var codec: VideoCodec = .hevc
    private var width: Int32 = 1920
    private var height: Int32 = 1080
    private var fps: Int = 60
    private var bitrateKbps: Int = 12_000
    /// Strictly monotonic across the entire app lifetime (never reset on configure/reconfigure).
    private let frameSequence = MonotonicFrameSequence()
    private let ptsAdjuster = MonotonicPTSAdjuster()
    private var forceNextKeyframe: Bool = true
    private var onEncodedFrame: EncodedFrameHandler?
    private var submitTimesNs: [UInt32: UInt64] = [:]

    public init() {}

    deinit {
        invalidate()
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
            // NOTE: Never reset frameSequence here; mid-session settings changes must keep frameIDs increasing!
            self.ptsAdjuster.reset()
            self.forceNextKeyframe = true
            self.submitTimesNs.removeAll()

            let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

            let imageBufferAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]

            // Prefer Hardware Accelerated HEVC/H264 without EnableLowLatencyRateControl:
            // empirical testing on Apple Silicon showed EnableLowLatencyRateControl drops >50% of budgeted static-screen P-frames
            // under 0.1s DataRateLimits, whereas RealTime + AllowFrameReordering=false + MaxFrameDelayCount=1 keeps 1-frame latency with 0 drops.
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
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (self.fps * 2) as CFNumber)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2.0 as CFNumber)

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
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (clamped * 2) as CFNumber)
            }
        }
    }

    /// Temporarily caps a progressive static-screen sharpening P-frame to `<= 0.1s` of link bandwidth (`maxFrameBytes`).
    public func applySharpeningBudget(bitrateKbps: Int, maxFrameBytes: Int) {
        lock.withLock {
            guard let session else { return }
            let clampedKbps = max(1_200, min(40_000, bitrateKbps))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (clampedKbps * 1_000) as CFNumber)
            let limits: [NSNumber] = [NSNumber(value: max(4_000, maxFrameBytes)), NSNumber(value: 0.10)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        }
    }

    /// Restores normal stream bitrate and 1s DataRateLimits after a sharpening pass completes or is preempted.
    public func restoreNormalBitrate() {
        lock.withLock {
            if let session {
                applyBitrateLocked(session: session, kbps: self.bitrateKbps)
            }
        }
    }

    public func requestKeyframe() {
        lock.withLock {
            forceNextKeyframe = true
        }
    }

    /// Submits a pixelBuffer to VideoToolbox and returns the assigned monotonic `frameID` (`0` if session inactive or submit failed).
    /// `beforeSubmit` runs synchronously with the assigned `frameID` BEFORE `VTCompressionSessionEncodeFrame` is invoked so flow control registers the frame prior to any possible UDP transmission.
    @discardableResult
    public func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        ackedInputID: UInt32 = 0,
        forceKeyframe: Bool = false,
        beforeSubmit: ((UInt32) -> Void)? = nil,
        onSubmitFailed: ((UInt32) -> Void)? = nil
    ) -> UInt32 {
        let (activeSession, frameID, shouldForceKey, activeCodec, w, h) = lock.withLock {
            () -> (VTCompressionSession?, UInt32, Bool, VideoCodec, UInt16, UInt16) in
            guard let s = self.session else { return (nil, 0, false, self.codec, 0, 0) }
            let id = self.frameSequence.next()
            let force = self.forceNextKeyframe || forceKeyframe
            self.forceNextKeyframe = false
            self.submitTimesNs[id] = DispatchTime.now().uptimeNanoseconds
            if self.submitTimesNs.count > 120 {
                let oldestAllowed = id > 60 ? id - 60 : 0
                self.submitTimesNs = self.submitTimesNs.filter { $0.key >= oldestAllowed }
            }
            return (s, id, force, self.codec, UInt16(self.width), UInt16(self.height))
        }

        guard let activeSession else { return 0 }
        beforeSubmit?(frameID)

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

        // Use monotonic host uptime in microseconds for NTP clock-offset transport measurement
        let timestampUs = DispatchTime.now().uptimeNanoseconds / 1_000

        let encodeStatus = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: monotonicPTS,
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps))),
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let self, let sampleBuffer else {
                onSubmitFailed?(frameID)
                return
            }
            self.handleEncodedSample(
                sampleBuffer: sampleBuffer,
                frameID: frameID,
                timestampUs: timestampUs,
                codec: activeCodec,
                width: w,
                height: h,
                ackedInputID: ackedInputID
            )
        }
        if encodeStatus != noErr {
            onSubmitFailed?(frameID)
            return 0
        }
        return frameID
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
    }

    private func applyBitrateLocked(session: VTCompressionSession, kbps: Int) {
        let bitsPerSec = kbps * 1_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSec as CFNumber)
        let maxBytesPerSec = Int(Double(bitsPerSec) / 8.0 * 1.35)
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func handleEncodedSample(
        sampleBuffer: CMSampleBuffer,
        frameID: UInt32,
        timestampUs: UInt64,
        codec: VideoCodec,
        width: UInt16,
        height: UInt16,
        ackedInputID: UInt32
    ) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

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
        guard blockStatus == kCMBlockBufferNoErr, totalLength > 0, let dataPointer else { return }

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

        let (handler, encodeMs, encodeUs) = lock.withLock { () -> (EncodedFrameHandler?, Double, UInt32) in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let us: UInt32
            let ms: Double
            if let startNs = self.submitTimesNs.removeValue(forKey: frameID), nowNs >= startNs {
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
        handler?(frame, encodeMs)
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
