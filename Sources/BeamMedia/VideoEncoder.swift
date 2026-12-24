#if os(macOS)
import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import BeamCore

/// Ultra-low-latency hardware HEVC / H.264 encoder powered by Apple Silicon VideoToolbox (max 60fps).
/// - Lock-free VideoToolbox concurrency: ALL `VTCompressionSession*` and `VTSessionSetProperty` calls execute on a
///   single dedicated serial `encodeQueue` with ZERO locks held; VT completion callbacks NEVER wait on `encodeQueue`.
/// - Fastest verified continuous 60fps settings on Apple Silicon (2360x1534):
///   `RealTime = true`, `AllowFrameReordering = false`, `MaxFrameDelayCount = 1`,
///   `PrioritizeEncodingSpeedOverQuality = true`, `MaximizePowerEfficiency = false` (p50 ~5.3ms, p95 ~10.8ms, 0 drops).
/// - Disables spontaneous periodic keyframes (`MaxKeyFrameInterval = 1_000_000`, `MaxKeyFrameIntervalDuration = 86_400s`).
/// - Applies `keyframeBudgetProvider` (<= 0.5s bandwidth) to ALL forced keyframes (first frame, moving/static request, recovery).
/// - Assigns wire `frameID`s strictly in encoded OUTPUT order via `EncoderOutputSequencer`.
public final class VideoEncoder: @unchecked Sendable {
    public enum EncodeRateBudget: Sendable, Equatable {
        /// Progressive static-screen sharpening P-frame capped at `<= 0.1s` of link bandwidth.
        case sharpening(bitrateKbps: Int, maxFrameBytes: Int)
        /// Forced keyframe capped at `<= 0.5s` of current bandwidth (remaining sharpness filled in by progressive sharpener).
        case keyframeBudget(maxFrameBytes: Int)
    }

    public typealias EncodedFrameHandler = @Sendable (
        _ frame: EncodedVideoFrame,
        _ encodeMs: Double,
        _ capturedInputIDs: [UInt32],
        _ isRecoveryKeyframe: Bool,
        _ pipelineGeneration: UInt64
    ) -> Void

    public typealias EncodeDroppedHandler = @Sendable (_ capturedInputIDs: [UInt32], _ pipelineGeneration: UInt64) -> Void

    /// Dedicated serial queue owning ALL VideoToolbox API calls (session create, property updates, encode, flush, invalidate).
    /// NEVER acquire `callbackLock` around any VideoToolbox call, and NEVER touch `encodeQueue` from inside a VT callback!
    private let encodeQueue = DispatchQueue(label: "com.beamdesk.host.video.encode", qos: .userInteractive)
    /// Lightweight lock protecting ONLY pure-Swift callback state (handler, generation, submit timestamps).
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
    private var submitTimesNs: [UInt64: UInt64] = [:]

    /// Strictly monotonic across the entire app lifetime (never reset on configure/reconfigure).
    private let sequencer = EncoderOutputSequencer()
    private let ptsAdjuster = MonotonicPTSAdjuster()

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
        pipelineGeneration: UInt64 = 0,
        keyframeBudgetProvider: (@Sendable () -> Int)? = nil,
        onEncodedFrame: @escaping EncodedFrameHandler
    ) throws {
        let evenW = Int32(max(2, (width / 2) * 2))
        let evenH = Int32(max(2, (height / 2) * 2))

        // Silence any in-flight callbacks from prior session BEFORE tearing down on `encodeQueue`
        callbackLock.withLock {
            self.activeCallbackGeneration &+= 1
            self.onEncodedFrame = nil
            self.submitTimesNs.removeAll()
        }

        try encodeQueue.sync {
            invalidateOnEncodeQueue()

            self.width = evenW
            self.height = evenH
            self.fps = StreamLimits.clampFPS(fps)
            self.codec = codec
            self.bitrateKbps = StreamLimits.clampBitrateKbps(bitrateKbps)
            self.hasCustomRateBudgetApplied = false
            self.hasEncodedAnyFrameInSession = false
            self.keyframeBudgetProvider = keyframeBudgetProvider
            self.currentPipelineGeneration = pipelineGeneration
            // NOTE: Never reset sequencer's monotonic frameID; mid-session settings changes keep frameIDs increasing!
            self.ptsAdjuster.reset()
            self.sequencer.requestKeyframe()

            let initialKeyBudget = keyframeBudgetProvider?()
            let created = try createVTCompressionSessionOnEncodeQueue(
                width: evenW,
                height: evenH,
                fps: self.fps,
                codec: codec,
                bitrateKbps: self.bitrateKbps,
                initialKeyframeBudgetBytes: initialKeyBudget
            )
            self.hasCustomRateBudgetApplied = (initialKeyBudget != nil)
            self.session = created

            callbackLock.withLock {
                self.activeCallbackGeneration &+= 1
                self.onEncodedFrame = onEncodedFrame
                self.submitTimesNs.removeAll()
            }
        }
    }

    private func createVTCompressionSessionOnEncodeQueue(
        width evenW: Int32,
        height evenH: Int32,
        fps: Int,
        codec: VideoCodec,
        bitrateKbps: Int,
        initialKeyframeBudgetBytes: Int?
    ) throws -> VTCompressionSession {
        let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

        let imageBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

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

        // Empirically verified fastest continuous 60fps Apple Silicon settings at 2360x1534:
        // PrioritizeEncodingSpeedOverQuality=true + MaximizePowerEfficiency=false + MaxFrameDelayCount=1
        // cuts continuous 60fps p50 from 32.5ms -> ~5.3ms (p95 ~10.8ms, last-frame drain ~10.6ms, 0 drops, HW=YES).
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

        if let kfBudget = initialKeyframeBudgetBytes {
            applyKeyframeBudgetOnEncodeQueue(session: created, maxFrameBytes: kfBudget)
        } else {
            applyBitrateOnEncodeQueue(session: created, kbps: bitrateKbps)
        }
        VTCompressionSessionPrepareToEncodeFrames(created)
        return created
    }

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
                // Never overwrite MaxKeyFrameInterval here — spontaneous periodic keyframes stay disabled!
            }
        }
    }

    /// Temporarily caps a progressive static-screen sharpening P-frame to `<= 0.1s` of link bandwidth (`maxFrameBytes`).
    public func applySharpeningBudget(bitrateKbps: Int, maxFrameBytes: Int) {
        encodeQueue.async { [weak self] in
            guard let self, let session = self.session else { return }
            self.applySharpeningBudgetOnEncodeQueue(session: session, bitrateKbps: bitrateKbps, maxFrameBytes: maxFrameBytes)
        }
    }

    /// Restores normal stream bitrate and 1s DataRateLimits on `encodeQueue` (strictly ordered after queued encodes).
    public func restoreNormalBitrate() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.hasCustomRateBudgetApplied = false
            if let session = self.session {
                self.applyBitrateOnEncodeQueue(session: session, kbps: self.bitrateKbps)
            }
        }
    }

    public func requestKeyframe() {
        sequencer.requestKeyframe()
    }

    /// Submits a pixelBuffer to VideoToolbox on `encodeQueue` (zero locks held during VT calls!).
    /// Wire `frameID` is NOT allocated until VideoToolbox emits a non-dropped `CMSampleBuffer` in output order.
    public func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        ackedInputID: UInt32 = 0,
        capturedInputIDs: [UInt32] = [],
        forceKeyframe: Bool = false,
        isRecoveryKeyframe: Bool = false,
        rateBudget: EncodeRateBudget? = nil,
        pipelineGeneration: UInt64? = nil,
        onEncoded: (@Sendable () -> Void)? = nil,
        onDropped: EncodeDroppedHandler? = nil
    ) {
        let box = PixelBufferBox(pixelBuffer)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let expectedGen = pipelineGeneration ?? self.currentPipelineGeneration
            guard var activeSession = self.session, expectedGen == self.currentPipelineGeneration else {
                onDropped?(capturedInputIDs, expectedGen)
                return
            }

            let cbGen = self.callbackLock.withLock { self.activeCallbackGeneration }
            let (token, shouldForceKey) = self.sequencer.beginSubmit(forceKeyframe: forceKeyframe)

            // [A]#6: Apply keyframeBudget to ALL forced keyframes (first frame, moving/static request, recovery)!
            let effectiveBudget: EncodeRateBudget?
            if let explicit = rateBudget {
                effectiveBudget = explicit
            } else if shouldForceKey, let budgetBytes = self.keyframeBudgetProvider?() {
                effectiveBudget = .keyframeBudget(maxFrameBytes: budgetBytes)
            } else {
                effectiveBudget = nil
            }

            if let budget = effectiveBudget {
                switch budget {
                case let .sharpening(kbps, maxBytes):
                    self.applySharpeningBudgetOnEncodeQueue(session: activeSession, bitrateKbps: kbps, maxFrameBytes: maxBytes)
                case let .keyframeBudget(maxBytes):
                    if shouldForceKey && self.hasEncodedAnyFrameInSession {
                        // Apple Silicon hardware HEVC accumulates VBV bit surplus across low-bitrate coding P-frames
                        // and ignores mid-stream DataRateLimits drops (emitting 220~350KB IDR spikes).
                        // Draining & recreating a fresh session on rare mid-stream forced keyframes resets VBV cleanly
                        // so the IDR frame honors `keyframeBudget` (~30~65KB instead of 240KB -> ~200ms faster recovery!).
                        VTCompressionSessionCompleteFrames(activeSession, untilPresentationTimeStamp: .invalid)
                        VTCompressionSessionInvalidate(activeSession)
                        if let fresh = try? self.createVTCompressionSessionOnEncodeQueue(
                            width: self.width,
                            height: self.height,
                            fps: self.fps,
                            codec: self.codec,
                            bitrateKbps: self.bitrateKbps,
                            initialKeyframeBudgetBytes: maxBytes
                        ) {
                            self.session = fresh
                            activeSession = fresh
                        } else {
                            self.session = nil
                            self.sequencer.markDroppedOrFailed(wasForcedKeyframe: shouldForceKey)
                            onDropped?(capturedInputIDs, expectedGen)
                            return
                        }
                    } else {
                        self.applyKeyframeBudgetOnEncodeQueue(session: activeSession, maxFrameBytes: maxBytes)
                    }
                }
                self.hasCustomRateBudgetApplied = true
            } else if self.hasCustomRateBudgetApplied {
                self.hasCustomRateBudgetApplied = false
                self.applyBitrateOnEncodeQueue(session: activeSession, kbps: self.bitrateKbps)
            }
            self.hasEncodedAnyFrameInSession = true

            var frameProps: CFDictionary?
            if shouldForceKey {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            }

            let candidatePTSUs: Int64
            if presentationTimeStamp.isNumeric && presentationTimeStamp.timescale > 0 {
                candidatePTSUs = Int64((CMTimeGetSeconds(presentationTimeStamp) * 1_000_000.0).rounded())
            } else {
                candidatePTSUs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000)
            }
            let safePTSUs = self.ptsAdjuster.nextPTSUs(candidatePTSUs: candidatePTSUs)
            let monotonicPTS = CMTime(value: safePTSUs, timescale: 1_000_000)

            let submitNowNs = DispatchTime.now().uptimeNanoseconds
            let timestampUs = submitNowNs / 1_000
            let activeCodec = self.codec
            let w = UInt16(self.width)
            let h = UInt16(self.height)
            let activeFPS = self.fps

            self.callbackLock.withLock {
                self.submitTimesNs[token] = submitNowNs
                if self.submitTimesNs.count > 120 {
                    let oldestAllowed = token > 60 ? token - 60 : 0
                    self.submitTimesNs = self.submitTimesNs.filter { $0.key >= oldestAllowed }
                }
            }

            let encodeStatus = VTCompressionSessionEncodeFrame(
                activeSession,
                imageBuffer: box.buffer,
                presentationTimeStamp: monotonicPTS,
                duration: CMTime(value: 1, timescale: CMTimeScale(max(1, activeFPS))),
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { [weak self] status, infoFlags, sampleBuffer in
                guard let self else { return }
                // Callback NEVER touches `encodeQueue` and NEVER calls VideoToolbox APIs!
                let isCurrent = self.callbackLock.withLock { self.activeCallbackGeneration == cbGen }
                guard isCurrent else { return }

                if status != noErr || infoFlags.contains(.frameDropped) || sampleBuffer == nil {
                    self.handleDroppedFrame(
                        token: token,
                        wasForcedKeyframe: shouldForceKey,
                        capturedInputIDs: capturedInputIDs,
                        pipelineGeneration: expectedGen,
                        onDropped: onDropped
                    )
                    return
                }
                guard let sampleBuffer else {
                    self.handleDroppedFrame(
                        token: token,
                        wasForcedKeyframe: shouldForceKey,
                        capturedInputIDs: capturedInputIDs,
                        pipelineGeneration: expectedGen,
                        onDropped: onDropped
                    )
                    return
                }
                self.handleEncodedSample(
                    sampleBuffer: sampleBuffer,
                    token: token,
                    callbackGen: cbGen,
                    pipelineGeneration: expectedGen,
                    wasForcedKeyframe: shouldForceKey,
                    timestampUs: timestampUs,
                    codec: activeCodec,
                    width: w,
                    height: h,
                    ackedInputID: ackedInputID,
                    capturedInputIDs: capturedInputIDs,
                    isRecoveryKeyframe: isRecoveryKeyframe,
                    onEncoded: onEncoded,
                    onDropped: onDropped
                )
            }

            if encodeStatus != noErr {
                self.handleDroppedFrame(
                    token: token,
                    wasForcedKeyframe: shouldForceKey,
                    capturedInputIDs: capturedInputIDs,
                    pipelineGeneration: expectedGen,
                    onDropped: onDropped
                )
            }
        }
    }

    /// Flushes any pending asynchronous frame out of VideoToolbox on `encodeQueue` (zero locks held).
    public func flush() {
        encodeQueue.sync {
            if let active = self.session {
                VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
            }
        }
    }

    /// Invalidates the active VideoToolbox session synchronously on `encodeQueue` with ZERO locks held.
    /// Guarantees no further callbacks from the invalidated session will be delivered to handlers after returning.
    public func invalidate() {
        callbackLock.withLock {
            self.activeCallbackGeneration &+= 1
            self.onEncodedFrame = nil
            self.submitTimesNs.removeAll()
        }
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

    private func applyBitrateOnEncodeQueue(session: VTCompressionSession, kbps: Int) {
        let bitsPerSec = kbps * 1_000
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSec as CFNumber)
        let maxBytesPerSec = Int(Double(bitsPerSec) / 8.0 * 1.35)
        let limits: [NSNumber] = [NSNumber(value: maxBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func applySharpeningBudgetOnEncodeQueue(session: VTCompressionSession, bitrateKbps: Int, maxFrameBytes: Int) {
        let clampedKbps = StreamLimits.clampBitrateKbps(bitrateKbps)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (clampedKbps * 1_000) as CFNumber)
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

    private func handleDroppedFrame(
        token: UInt64,
        wasForcedKeyframe: Bool,
        capturedInputIDs: [UInt32],
        pipelineGeneration: UInt64,
        onDropped: EncodeDroppedHandler?
    ) {
        callbackLock.withLock {
            _ = self.submitTimesNs.removeValue(forKey: token)
        }
        sequencer.markDroppedOrFailed(wasForcedKeyframe: wasForcedKeyframe)
        onDropped?(capturedInputIDs, pipelineGeneration)
    }

    private func handleEncodedSample(
        sampleBuffer: CMSampleBuffer,
        token: UInt64,
        callbackGen: UInt64,
        pipelineGeneration: UInt64,
        wasForcedKeyframe: Bool,
        timestampUs: UInt64,
        codec: VideoCodec,
        width: UInt16,
        height: UInt16,
        ackedInputID: UInt32,
        capturedInputIDs: [UInt32],
        isRecoveryKeyframe: Bool,
        onEncoded: (@Sendable () -> Void)?,
        onDropped: EncodeDroppedHandler?
    ) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            handleDroppedFrame(token: token, wasForcedKeyframe: wasForcedKeyframe, capturedInputIDs: capturedInputIDs, pipelineGeneration: pipelineGeneration, onDropped: onDropped)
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
            handleDroppedFrame(token: token, wasForcedKeyframe: wasForcedKeyframe, capturedInputIDs: capturedInputIDs, pipelineGeneration: pipelineGeneration, onDropped: onDropped)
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

        let (handler, encodeMs, encodeUs) = callbackLock.withLock { () -> (EncodedFrameHandler?, Double, UInt32) in
            guard self.activeCallbackGeneration == callbackGen else {
                return (nil, 0, 0)
            }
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

        guard let handler else {
            onDropped?(capturedInputIDs, pipelineGeneration)
            return
        }

        // Allocate wire frameID ONLY now in actual encoded output order (zero false loss gaps on drops!)
        let frameID = sequencer.allocateOutputFrameID()
        if wasForcedKeyframe && !isKeyframe {
            sequencer.requestKeyframe()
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
        onEncoded?()
        handler(frame, encodeMs, capturedInputIDs, isRecoveryKeyframe, pipelineGeneration)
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

/// Safe Sendable transfer box for retaining a `CVPixelBuffer` across the serial `encodeQueue`.
private final class PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}
#endif
