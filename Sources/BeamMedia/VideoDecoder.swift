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
    public typealias DecodeAbortHandler = @Sendable (_ abandonedFrameIDs: [UInt32], _ flags: FrameAckFlags, _ shouldRequestKeyframe: Bool) -> Void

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
            isKeyframe: frame.isKeyframe,
            item: item
        )

        if !outcome.flushedFrameIDs.isEmpty {
            let abortHandler = handlerLock.withLock { self.onDecodeAborted }
            abortHandler?(outcome.flushedFrameIDs, [.abandoned, .decodeQueueOverflow], outcome.shouldRequestKeyframe)
        }

        if outcome.shouldScheduleDrain {
            decodeQueue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    /// Every later frame refers to the broken one, so a keyframe is always needed.
    private func notifyDecodeError(frameID: UInt32) {
        let droppedQueued = queueGate.markDecodeError().droppedFrameIDs
        let abortHandler = handlerLock.withLock { self.onDecodeAborted }
        abortHandler?([frameID] + droppedQueued, [.abandoned, .decodeError], true)
    }

    // MARK: - On `decodeQueue`

    private struct UndecodableFrame: Error {}

    private func drainLoop() {
        while let entry = queueGate.popNext() {
            do {
                try submit(entry.item)
            } catch {
                notifyDecodeError(frameID: entry.frameID)
            }
        }
    }

    private func submit(_ item: PendingDecodeFrame) throws {
        let frame = item.frame
        guard let (parameterSets, picture) = VideoPayload.split(frame.payload) else { throw UndecodableFrame() }
        if !parameterSets.isEmpty, parameterSets != lastParamSets || currentCodec != frame.codec || session == nil {
            try makeSession(codec: frame.codec, parameterSets: parameterSets)
        }
        guard let session, let formatDesc else { throw UndecodableFrame() }
        let sampleBuffer = try Self.sampleBuffer(holding: picture, format: formatDesc, timestampUs: frame.timestampUs)

        let handler = handlerLock.withLock { self.onDecodedFrame }
        let startedNs = DispatchTime.now().uptimeNanoseconds
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else {
                self?.notifyDecodeError(frameID: frame.frameID)
                return
            }
            handler?(imageBuffer, DecodedFrameMetadata(
                frameID: frame.frameID,
                ackedInputID: frame.ackedInputID,
                encodeMs: Double(frame.encodeTimeUs) / 1_000,
                reassemblyMs: item.reassemblyMs,
                decodeMs: Double(DispatchTime.now().uptimeNanoseconds - startedNs) / 1_000_000,
                hostTimestampUs: frame.timestampUs,
                frameCompletedAt: item.completedAt,
                decodedAt: ProcessInfo.processInfo.systemUptime,
                width: Int(frame.width),
                height: Int(frame.height)
            ))
        }
        if status == kVTInvalidSessionErr {
            invalidateLocked()
        }
        guard status == noErr else { throw UndecodableFrame() }
    }

    private static func sampleBuffer(holding picture: Data, format: CMVideoFormatDescription, timestampUs: UInt64) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: picture.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: picture.count,
            flags: 0,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else { throw UndecodableFrame() }

        let copyStatus = picture.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: picture.count)
        }
        guard copyStatus == kCMBlockBufferNoErr else { throw UndecodableFrame() }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(timestampUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = picture.count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { throw UndecodableFrame() }
        return sampleBuffer
    }

    private func makeSession(codec: VideoCodec, parameterSets: [Data]) throws {
        invalidateLocked()

        var newFormat: CMVideoFormatDescription?
        let sizes = parameterSets.map(\.count)
        let formatStatus: OSStatus = withUnsafePointers(to: parameterSets) { pointers in
            if codec == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &newFormat
                )
            } else {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )
            }
        }
        guard formatStatus == noErr, let newFormat else { throw UndecodableFrame() }

        let imageBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var newSession: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: nil,
            imageBufferAttributes: imageBufferAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        ) == noErr, let newSession else { throw UndecodableFrame() }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        formatDesc = newFormat
        session = newSession
        currentCodec = codec
        lastParamSets = parameterSets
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
