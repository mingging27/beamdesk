import Foundation
import AVFoundation
import AudioToolbox
import BeamCore

/// Ultra-low-latency AAC-LC hardware decoder + AVAudioEngine player with drift-guard synchronization.
public final class AudioDecoderPlayer: @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "com.beamdesk.ipad.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var converter: AudioConverterRef?
    private var pcmFormat: AVAudioFormat?
    private var isStarted = false
    private var isMuted = false

    private let lock = NSLock()
    private var pendingBuffers: Int = 0
    private let maxQueuedBuffers: Int = 4 // ~85ms ceiling prevents audio lag/drift on cellular bursts

    public init() {
        engine.attach(playerNode)
    }

    deinit {
        stop()
    }

    public func start(sampleRate: Double = 48_000, channels: UInt32 = 2) {
        audioQueue.async { [weak self] in
            self?.startLocked(sampleRate: sampleRate, channels: channels)
        }
    }

    public func stop() {
        audioQueue.async { [weak self] in
            self?.stopLocked()
        }
    }

    public func setMuted(_ muted: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.isMuted = muted
            self.playerNode.volume = muted ? 0.0 : 1.0
        }
    }

    public func enqueue(_ packet: AudioFramePacket) {
        audioQueue.async { [weak self] in
            self?.decodeAndPlayLocked(packet)
        }
    }

    private func startLocked(sampleRate: Double, channels: UInt32) {
        stopLocked()

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredSampleRate(sampleRate)
        try? session.setPreferredIOBufferDuration(0.005) // 5ms low-latency audio IO
        try? session.setActive(true)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else { return }
        self.pcmFormat = format

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var conv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &conv) == noErr, let conv else { return }
        self.converter = conv

        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        playerNode.volume = isMuted ? 0.0 : 1.0

        do {
            try engine.start()
            playerNode.play()
            isStarted = true
        } catch {
            stopLocked()
        }
    }

    private func stopLocked() {
        isStarted = false
        playerNode.stop()
        engine.stop()
        if let conv = converter {
            AudioConverterDispose(conv)
            converter = nil
        }
        lock.withLock { pendingBuffers = 0 }
    }

    private final class DecodeContext {
        let data: Data
        var packetDesc: AudioStreamPacketDescription
        var consumed = false

        init(data: Data) {
            self.data = data
            self.packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(data.count)
            )
        }
    }

    private func decodeAndPlayLocked(_ packet: AudioFramePacket) {
        guard isStarted, let conv = converter, let format = pcmFormat, !packet.payload.isEmpty else {
            return
        }

        // Drift guard: if bursty LTE packets queued > 85ms of audio, drop stale frame to keep A/V synced
        let queued = lock.withLock { pendingBuffers }
        if queued >= maxQueuedBuffers {
            return
        }

        let frameCapacity: AVAudioFrameCount = 1024
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
            return
        }
        pcmBuffer.frameLength = frameCapacity

        let ctx = DecodeContext(data: packet.payload)
        var outFrames: UInt32 = frameCapacity
        let userData = Unmanaged.passUnretained(ctx).toOpaque()

        let inputProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
            guard let inUserData else {
                ioNumberDataPackets.pointee = 0
                return noErr
            }
            let c = Unmanaged<DecodeContext>.fromOpaque(inUserData).takeUnretainedValue()
            if c.consumed {
                ioNumberDataPackets.pointee = 0
                return noErr
            }
            c.consumed = true
            ioNumberDataPackets.pointee = 1
            c.data.withUnsafeBytes { raw in
                ioData.pointee.mNumberBuffers = 1
                ioData.pointee.mBuffers.mNumberChannels = 2
                ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: raw.baseAddress)
                ioData.pointee.mBuffers.mDataByteSize = UInt32(c.data.count)
            }
            if let descOut = outDataPacketDescription {
                withUnsafeMutablePointer(to: &c.packetDesc) { ptr in
                    descOut.pointee = ptr
                }
            }
            return noErr
        }

        let status = AudioConverterFillComplexBuffer(
            conv,
            inputProc,
            userData,
            &outFrames,
            pcmBuffer.mutableAudioBufferList,
            nil
        )
        guard status == noErr, outFrames > 0 else { return }
        pcmBuffer.frameLength = outFrames

        lock.withLock { pendingBuffers += 1 }
        playerNode.scheduleBuffer(pcmBuffer) { [weak self] in
            self?.lock.withLock {
                if let self, self.pendingBuffers > 0 {
                    self.pendingBuffers -= 1
                }
            }
        }
    }
}
