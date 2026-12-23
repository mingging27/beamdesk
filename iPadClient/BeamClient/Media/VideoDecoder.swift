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
}

/// Ultra-low-latency hardware HEVC / H.264 decoder using iPad VideoToolbox Media Engine.
/// Decodes directly into zero-copy `IOSurface`-backed NV12 `CVPixelBuffer`s for Metal rendering.
public final class VideoDecoder: @unchecked Sendable {
    public typealias DecodedFrameHandler = @Sendable (CVPixelBuffer, DecodedFrameMetadata) -> Void

    private let decodeQueue = DispatchQueue(label: "com.beamdesk.ipad.videodecode", qos: .userInteractive)
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var currentCodec: VideoCodec?
    private var lastParamSets: [Data] = []
    private var onDecodedFrame: DecodedFrameHandler?

    public init() {}

    deinit {
        reset()
    }

    public func setOutputHandler(_ handler: @escaping DecodedFrameHandler) {
        decodeQueue.async { [weak self] in
            self?.onDecodedFrame = handler
        }
    }

    public func reset() {
        decodeQueue.async { [weak self] in
            self?.invalidateLocked()
        }
    }

    public func decode(_ frame: EncodedVideoFrame, reassemblyMs: Double, completedAt: TimeInterval) {
        decodeQueue.async { [weak self] in
            self?.decodeLocked(frame, reassemblyMs: reassemblyMs, completedAt: completedAt)
        }
    }

    private func decodeLocked(_ frame: EncodedVideoFrame, reassemblyMs: Double, completedAt: TimeInterval) {
        let payload = frame.payload
        guard !payload.isEmpty else { return }

        let s = payload.startIndex
        let paramSetCount = Int(payload[s])
        var offset = 1
        var paramSets: [Data] = []

        if paramSetCount > 0 {
            paramSets.reserveCapacity(paramSetCount)
            for _ in 0..<paramSetCount {
                guard let len = payload.readBigEndianUInt16(at: offset) else { return }
                let nextOffset = offset + 2 + Int(len)
                guard nextOffset <= payload.count else { return }
                paramSets.append(payload.subdata(in: (s + offset + 2)..<(s + nextOffset)))
                offset = nextOffset
            }

            if paramSets != lastParamSets || currentCodec != frame.codec || session == nil {
                if !recreateSession(codec: frame.codec, paramSets: paramSets) {
                    return
                }
            }
        }

        guard let session, let formatDesc, offset < payload.count else {
            return
        }

        let sampleData = payload.subdata(in: (s + offset)..<payload.endIndex)
        guard !sampleData.isEmpty else { return }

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
        guard statusCreate == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = sampleData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: sampleData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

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
        guard sampleStatus == noErr, let sampleBuffer else { return }

        let decodeStartNs = DispatchTime.now().uptimeNanoseconds
        let handler = self.onDecodedFrame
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
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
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

        if decodeStatus == kVTInvalidSessionErr {
            invalidateLocked()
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
