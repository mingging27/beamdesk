import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import BeamCore

/// Ultra-low-latency hardware HEVC / H.264 encoder powered by Apple Silicon VideoToolbox.
/// Zero B-frames, real-time low-latency rate control, live dynamic bitrate updates, and self-describing keyframes.
public final class VideoEncoder: @unchecked Sendable {
    public typealias EncodedFrameHandler = @Sendable (EncodedVideoFrame, Double) -> Void

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var codec: VideoCodec = .hevc
    private var width: Int32 = 1920
    private var height: Int32 = 1080
    private var fps: Int = 60
    private var bitrateKbps: Int = 10_000
    private var frameCounter: UInt32 = 0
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
            self.fps = max(15, min(120, fps))
            self.codec = codec
            self.bitrateKbps = max(800, bitrateKbps)
            self.onEncodedFrame = onEncodedFrame
            self.forceNextKeyframe = true
            self.submitTimesNs.removeAll()

            let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

            let imageBufferAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]

            // 3-tier hardware encoder fallback:
            // 1) Apple Silicon Ultra-Low-Latency Rate Control
            // 2) Standard Hardware Accelerated Encoder
            // 3) System Default Encoder
            let candidateSpecs: [[CFString: Any]?] = [
                [
                    kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
                    kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
                ],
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

            // Ultra-low-latency tuning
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

            // Explicit BT.709 color tagging for accurate Metal YCbCr->RGB rendering on iPad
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
            let clamped = max(800, min(60_000, kbps))
            self.bitrateKbps = clamped
            if let session {
                applyBitrateLocked(session: session, kbps: clamped)
            }
        }
    }

    public func requestKeyframe() {
        lock.withLock {
            forceNextKeyframe = true
        }
    }

    public func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime) {
        let (activeSession, frameID, shouldForceKey, activeCodec, w, h) = lock.withLock {
            () -> (VTCompressionSession?, UInt32, Bool, VideoCodec, UInt16, UInt16) in
            guard let s = self.session else { return (nil, 0, false, self.codec, 0, 0) }
            self.frameCounter &+= 1
            let id = self.frameCounter
            let force = self.forceNextKeyframe
            self.forceNextKeyframe = false
            self.submitTimesNs[id] = DispatchTime.now().uptimeNanoseconds
            if self.submitTimesNs.count > 120 {
                let oldestAllowed = id > 60 ? id - 60 : 0
                self.submitTimesNs = self.submitTimesNs.filter { $0.key >= oldestAllowed }
            }
            return (s, id, force, self.codec, UInt16(self.width), UInt16(self.height))
        }

        guard let activeSession else { return }

        var frameProps: CFDictionary?
        if shouldForceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }

        let timestampUs: UInt64
        if presentationTimeStamp.isValid && presentationTimeStamp.seconds.isFinite && presentationTimeStamp.seconds >= 0 {
            timestampUs = UInt64(presentationTimeStamp.seconds * 1_000_000.0)
        } else {
            timestampUs = DispatchTime.now().uptimeNanoseconds / 1_000
        }

        VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps))),
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let self, let sampleBuffer else { return }
            self.handleEncodedSample(
                sampleBuffer: sampleBuffer,
                frameID: frameID,
                timestampUs: timestampUs,
                codec: activeCodec,
                width: w,
                height: h
            )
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
    }

    private func applyBitrateLocked(session: VTCompressionSession, kbps: Int) {
        let bitsPerSec = kbps * 1_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSec as CFNumber)
        // Cap short-window burst to 1.35x average bitrate so LTE/5G buffers never bloat on keyframes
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
        height: UInt16
    ) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        // Extract total length and copy AVCC/HVCC length-prefixed sample bytes once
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

        // Payload layout: [paramSetCount: UInt8] ([len: UInt16][paramBytes])* [avccSampleBytes...]
        let paramHeaderBytes = paramSets.reduce(1) { $0 + 2 + $1.count }
        var payload = Data(capacity: paramHeaderBytes + totalLength)
        payload.append(UInt8(min(paramSets.count, 255)))
        for pSet in paramSets.prefix(255) {
            payload.appendBigEndian(UInt16(pSet.count))
            payload.append(pSet)
        }
        payload.append(UnsafeBufferPointer(start: UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self), count: totalLength))

        let (handler, encodeMs) = lock.withLock { () -> (EncodedFrameHandler?, Double) in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let ms: Double
            if let startNs = self.submitTimesNs.removeValue(forKey: frameID), nowNs >= startNs {
                ms = Double(nowNs - startNs) / 1_000_000.0
            } else {
                ms = 0
            }
            return (self.onEncodedFrame, ms)
        }

        let frame = EncodedVideoFrame(
            frameID: frameID,
            timestampUs: timestampUs,
            codec: codec,
            isKeyframe: isKeyframe,
            width: width,
            height: height,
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
