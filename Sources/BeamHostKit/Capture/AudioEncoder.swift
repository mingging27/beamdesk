import Foundation
import AudioToolbox
import CoreMedia
import BeamCore

/// Real-time 48kHz stereo Float32 PCM -> AAC-LC hardware/AudioToolbox encoder (~21.3ms per frame, 128kbps).
public final class AudioEncoder: @unchecked Sendable {
    public typealias EncodedAudioHandler = @Sendable (AudioFramePacket) -> Void

    private let lock = NSLock()
    private var converter: AudioConverterRef?
    private let sampleRate: Double = 48_000
    private let channels: UInt32 = 2
    private let framesPerAACPacket: Int = 1024
    private var interleavedBuffer: [Float] = []
    private var sequence: UInt32 = 0
    private var onEncodedAudio: EncodedAudioHandler?
    private var outBuffer = [UInt8](repeating: 0, count: 4096)

    public init() {}

    deinit {
        stop()
    }

    public func start(bitrateBps: UInt32 = 128_000, onEncodedAudio: @escaping EncodedAudioHandler) throws {
        try lock.withLock {
            stopLocked()
            self.onEncodedAudio = onEncodedAudio
            self.interleavedBuffer.removeAll(keepingCapacity: true)
            self.sequence = 0

            var inDesc = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4 * channels,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4 * channels,
                mChannelsPerFrame: channels,
                mBitsPerChannel: 32,
                mReserved: 0
            )

            var outDesc = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
                mBytesPerPacket: 0,
                mFramesPerPacket: UInt32(framesPerAACPacket),
                mBytesPerFrame: 0,
                mChannelsPerFrame: channels,
                mBitsPerChannel: 0,
                mReserved: 0
            )

            var conv: AudioConverterRef?
            let status = AudioConverterNew(&inDesc, &outDesc, &conv)
            guard status == noErr, let conv else {
                throw NSError(
                    domain: "BeamHost.AudioEncoder",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "AAC 오디오 인코더 초기화 실패 (\(status))"]
                )
            }

            var br = bitrateBps
            AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &br)
            self.converter = conv
        }
    }

    public func stop() {
        lock.withLock { stopLocked() }
    }

    private func stopLocked() {
        if let conv = converter {
            AudioConverterDispose(conv)
            converter = nil
        }
        interleavedBuffer.removeAll()
        onEncodedAudio = nil
    }

    public func encode(sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return }

        // Extract audio buffer list cleanly (handles both non-interleaved & interleaved ScreenCaptureKit audio)
        var blockBuffer: CMBlockBuffer?
        let bufferListSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * 2
        let rawListPtr = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawListPtr.deallocate() }
        let ablPtr = rawListPtr.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        var newInterleaved: [Float] = []
        newInterleaved.reserveCapacity(numSamples * 2)

        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard isFloat else { return }

        if isNonInterleaved {
            if buffers.count >= 2,
               let leftPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
               let rightPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let count = min(numSamples, Int(buffers[0].mDataByteSize) / 4, Int(buffers[1].mDataByteSize) / 4)
                for i in 0..<count {
                    newInterleaved.append(leftPtr[i])
                    newInterleaved.append(rightPtr[i])
                }
            } else if buffers.count == 1,
                      let monoPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let count = min(numSamples, Int(buffers[0].mDataByteSize) / 4)
                for i in 0..<count {
                    let s = monoPtr[i]
                    newInterleaved.append(s)
                    newInterleaved.append(s)
                }
            }
        } else if let ptr = buffers.first?.mData?.assumingMemoryBound(to: Float.self) {
            let totalFloats = Int(buffers[0].mDataByteSize) / 4
            if asbd.mChannelsPerFrame == 2 {
                let count = min(numSamples * 2, totalFloats)
                newInterleaved.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
            } else if asbd.mChannelsPerFrame == 1 {
                let count = min(numSamples, totalFloats)
                for i in 0..<count {
                    newInterleaved.append(ptr[i])
                    newInterleaved.append(ptr[i])
                }
            }
        }

        guard !newInterleaved.isEmpty else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let tsUs: UInt64 = (pts.isValid && pts.seconds.isFinite && pts.seconds >= 0)
            ? UInt64(pts.seconds * 1_000_000.0)
            : (DispatchTime.now().uptimeNanoseconds / 1_000)

        var emittedPackets: [AudioFramePacket] = []
        var handler: EncodedAudioHandler?

        lock.withLock {
            guard let conv = self.converter else { return }
            handler = self.onEncodedAudio
            self.interleavedBuffer.append(contentsOf: newInterleaved)
            let floatsNeeded = self.framesPerAACPacket * Int(self.channels)

            while self.interleavedBuffer.count >= floatsNeeded {
                var chunk = Array(self.interleavedBuffer.prefix(floatsNeeded))
                self.interleavedBuffer.removeFirst(floatsNeeded)

                if let aacData = encodeSingleChunk(converter: conv, pcmInterleaved: &chunk) {
                    self.sequence &+= 1
                    emittedPackets.append(
                        AudioFramePacket(
                            sequence: self.sequence,
                            timestampUs: tsUs,
                            sampleRate: UInt32(self.sampleRate),
                            channels: UInt8(self.channels),
                            payload: aacData
                        )
                    )
                }
            }
        }

        if let handler {
            for pkt in emittedPackets {
                handler(pkt)
            }
        }
    }

    private final class EncodeInputContext {
        let ptr: UnsafeMutableRawPointer
        let byteSize: UInt32
        let frameCount: UInt32
        var consumed = false

        init(ptr: UnsafeMutableRawPointer, byteSize: UInt32, frameCount: UInt32) {
            self.ptr = ptr
            self.byteSize = byteSize
            self.frameCount = frameCount
        }
    }

    private func encodeSingleChunk(converter: AudioConverterRef, pcmInterleaved: inout [Float]) -> Data? {
        let byteCount = UInt32(pcmInterleaved.count * MemoryLayout<Float>.size)
        let frameCount = UInt32(framesPerAACPacket)

        return pcmInterleaved.withUnsafeMutableBytes { rawBuf -> Data? in
            guard let baseAddr = rawBuf.baseAddress else { return nil }
            let ctx = EncodeInputContext(ptr: baseAddr, byteSize: byteCount, frameCount: frameCount)
            let userData = Unmanaged.passUnretained(ctx).toOpaque()

            var outputPacketCount: UInt32 = 1
            var packetDesc = AudioStreamPacketDescription()

            let status: OSStatus = outBuffer.withUnsafeMutableBytes { outRaw in
                var outABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: self.channels,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                )

                let inputProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, _, inUserData in
                    guard let inUserData else {
                        ioNumberDataPackets.pointee = 0
                        return noErr
                    }
                    let c = Unmanaged<EncodeInputContext>.fromOpaque(inUserData).takeUnretainedValue()
                    if c.consumed {
                        ioNumberDataPackets.pointee = 0
                        return noErr
                    }
                    c.consumed = true
                    ioNumberDataPackets.pointee = c.frameCount
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    ioData.pointee.mBuffers.mData = c.ptr
                    ioData.pointee.mBuffers.mDataByteSize = c.byteSize
                    return noErr
                }

                return AudioConverterFillComplexBuffer(
                    converter,
                    inputProc,
                    userData,
                    &outputPacketCount,
                    &outABL,
                    &packetDesc
                )
            }

            guard status == noErr, outputPacketCount > 0, packetDesc.mDataByteSize > 0 else {
                return nil
            }
            return Data(bytes: outBuffer, count: Int(packetDesc.mDataByteSize))
        }
    }
}
