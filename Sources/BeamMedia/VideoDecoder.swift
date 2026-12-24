import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo
import BeamCore

public struct DecodedFrameMetadata: Sendable {
    public let frameID: UInt32
    public let ackedInputID: UInt32
    public let encodeMs: Double
    public let reassemblyMs: Double
    public let decodeMs: Double
    public let hostTimestampUs: UInt64
    public let frameCompletedAt: TimeInterval
    public let decodedAt: TimeInterval
    public let width: Int
    public let height: Int

    public init(
        frameID: UInt32,
        ackedInputID: UInt32,
        encodeMs: Double,
        reassemblyMs: Double,
        decodeMs: Double,
        hostTimestampUs: UInt64,
        frameCompletedAt: TimeInterval,
        decodedAt: TimeInterval,
        width: Int,
        height: Int
    ) {
        self.frameID = frameID
        self.ackedInputID = ackedInputID
        self.encodeMs = encodeMs
        self.reassemblyMs = reassemblyMs
        self.decodeMs = decodeMs
        self.hostTimestampUs = hostTimestampUs
        self.frameCompletedAt = frameCompletedAt
        self.decodedAt = decodedAt
        self.width = width
        self.height = height
    }
}

/// Ultra-low-latency hardware HEVC / H.264 decoder using iPad VideoToolbox Media Engine.
/// Decodes directly into zero-copy `IOSurface`-backed NV12 `CVPixelBuffer`s for Metal rendering.
/// Enforces a bounded decode queue (> 3 pending frames flushes and requests keyframe) and reports all decode errors.
public final class VideoDecoder: @unchecked Sendable {
    public typealias DecodedFrameHandler = @Sendable (CVPixelBuffer, DecodedFrameMetadata) -> Void
    public typealias DecodeAbortHandler = @Sendable (_ abandonedFrameIDs: [UInt32], _ hostTimestampUs: UInt64, _ flags: FrameAckFlags, _ shouldRequestKeyframe: Bool) -> Void

    private struct PendingDecodeFrame {
        let frame: EncodedVideoFrame
        let reassemblyMs: Double
        let completedAt: TimeInterval
    }

    private let decodeQueue = DispatchQueue(label: "com.beamdesk.ipad.videodecode", qos: .userInteractive)
    private let queueGate = DecodeQueueGate<PendingDecodeFrame>(maxPendingFrames: 3)
    private let handlerLock = NSLock()

    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var currentCodec: VideoCodec?
    private var lastParamSets: [Data] = []
    private var onDecodedFrame: DecodedFrameHandler?
    private var onDecodeAborted: DecodeAbortHandler?

    public init() {}

    deinit {
        reset()
    }

    public var pendingQueueDepth: Int {
        queueGate.pendingCount
    }

    public var isAwaitingKeyframe: Bool {
        queueGate.isAwaitingKeyframe
    }

    public func setOutputHandler(_ handler: @escaping DecodedFrameHandler) {
        handlerLock.withLock {
            self.onDecodedFrame = handler
        }
    }

    public func setAbortHandler(_ handler: @escaping DecodeAbortHandler) {
        handlerLock.withLock {
            self.onDecodeAborted = handler
        }
    }

    public func reset() {
        _ = queueGate.clear()
        decodeQueue.async { [weak self] in
            self?.invalidateLocked()
        }
    }

    /// Synchronously clears pending decode items and invalidates the active VideoToolbox decompression session.
    public func invalidateSync() {
        _ = queueGate.clear()
        decodeQueue.sync {
            invalidateLocked()
        }
    }

    public func decode(_ frame: EncodedVideoFrame, reassemblyMs: Double, completedAt: TimeInterval) {
        let item = PendingDecodeFrame(frame: frame, reassemblyMs: reassemblyMs, completedAt: completedAt)
        let outcome = queueGate.enqueue(
            frameID: frame.frameID,
            hostTimestampUs: frame.timestampUs,
            isKeyframe: frame.isKeyframe,
            item: item
        )

        if !outcome.flushedFrameIDs.isEmpty {
            let abortHandler = handlerLock.withLock { self.onDecodeAborted }
            abortHandler?(outcome.flushedFrameIDs, frame.timestampUs, [.abandoned, .decodeQueueOverflow], outcome.shouldRequestKeyframe)
        }

        if outcome.shouldScheduleDrain {
            decodeQueue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    private func drainLoop() {
        while let entry = queueGate.popNext() {
            decodeLocked(
                entry.item.frame,
                reassemblyMs: entry.item.reassemblyMs,
                completedAt: entry.item.completedAt
            )
        }
    }

    private func notifyDecodeError(frameID: UInt32, hostTimestampUs: UInt64) {
        let (droppedQueued, needKey) = queueGate.markDecodeError()
        let allAbandoned = ([frameID] + droppedQueued).sorted()
        let abortHandler = handlerLock.withLock { self.onDecodeAborted }
        abortHandler?(allAbandoned, hostTimestampUs, [.abandoned, .decodeError], needKey || true)
    }

    private func decodeLocked(_ frame: EncodedVideoFrame, reassemblyMs: Double, completedAt: TimeInterval) {
        let payload = frame.payload
        guard !payload.isEmpty else {
            notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
            return
        }

        let s = payload.startIndex
        let paramSetCount = Int(payload[s])
        var offset = 1
        var paramSets: [Data] = []

        if paramSetCount > 0 {
            paramSets.reserveCapacity(paramSetCount)
            for _ in 0..<paramSetCount {
                guard let len = payload.readBigEndianUInt16(at: offset) else {
                    notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
                    return
                }
                let nextOffset = offset + 2 + Int(len)
                guard nextOffset <= payload.count else {
                    notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
                    return
                }
                paramSets.append(payload.subdata(in: (s + offset + 2)..<(s + nextOffset)))
                offset = nextOffset
            }

            if paramSets != lastParamSets || currentCodec != frame.codec || session == nil {
                if !recreateSession(codec: frame.codec, paramSets: paramSets) {
                    notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
                    return
                }
            }
        }

        guard let session, let formatDesc, offset < payload.count else {
            notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
            return
        }

        let sampleData = payload.subdata(in: (s + offset)..<payload.endIndex)
        guard !sampleData.isEmpty else {
            notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
            return
        }

        var blockBuffer: CMBlockBuffer?
        let statusCreate = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: sampleData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: sampleData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard statusCreate == kCMBlockBufferNoErr, let blockBuffer else {
            notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
            return
        }

        let copyStatus = sampleData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: sampleData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
            return
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(frame.timestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = sampleData.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            notifyDecodeError(frameID: frame.frameID, hostTimestampUs: frame.timestampUs)
            return
        }

        let decodeStartNs = DispatchTime.now().uptimeNanoseconds
        let (handler, abortHandler) = handlerLock.withLock { (self.onDecodedFrame, self.onDecodeAborted) }
        let encodeMs = Double(frame.encodeTimeUs) / 1_000.0
        let frameID = frame.frameID
        let ackedInputID = frame.ackedInputID
        let hostTsUs = frame.timestampUs
        let w = Int(frame.width)
        let h = Int(frame.height)

        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else {
                let extraDropped = self?.queueGate.markDecodeError().droppedFrameIDs ?? []
                let allAbandoned = ([frameID] + extraDropped).sorted()
                abortHandler?(allAbandoned, hostTsUs, [.abandoned, .decodeError], true)
                return
            }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - decodeStartNs) / 1_000_000.0
            let decodedAt = ProcessInfo.processInfo.systemUptime
            let meta = DecodedFrameMetadata(
                frameID: frameID,
                ackedInputID: ackedInputID,
                encodeMs: encodeMs,
                reassemblyMs: reassemblyMs,
                decodeMs: elapsedMs,
                hostTimestampUs: hostTsUs,
                frameCompletedAt: completedAt,
                decodedAt: decodedAt,
                width: w,
                height: h
            )
            handler?(pixelBuffer, meta)
        }

        if decodeStatus != noErr {
            if decodeStatus == kVTInvalidSessionErr {
                invalidateLocked()
            }
            notifyDecodeError(frameID: frameID, hostTimestampUs: hostTsUs)
        }
    }

    private func recreateSession(codec: VideoCodec, paramSets: [Data]) -> Bool {
        invalidateLocked()
        guard !paramSets.isEmpty else { return false }

        var newDesc: CMVideoFormatDescription?
        let sizes = paramSets.map(\.count)
        let status: OSStatus = withUnsafePointers(to: paramSets) { pointers in
            if codec == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &newDesc
                )
            } else {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newDesc
                )
            }
        }

        guard status == noErr, let desc = newDesc else { return false }

        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let created = newSession else { return false }

        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        self.formatDesc = desc
        self.session = created
        self.currentCodec = codec
        self.lastParamSets = paramSets
        return true
    }

    private func invalidateLocked() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        currentCodec = nil
        lastParamSets.removeAll()
    }

    private func withUnsafePointers<R>(to datas: [Data], body: ([UnsafePointer<UInt8>]) -> R) -> R {
        var pointers: [UnsafePointer<UInt8>] = []
        pointers.reserveCapacity(datas.count)

        func recurse(_ index: Int) -> R {
            if index == datas.count {
                return body(pointers)
            }
            return datas[index].withUnsafeBytes { raw in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                pointers.append(ptr)
                return recurse(index + 1)
            }
        }
        return recurse(0)
    }
}
