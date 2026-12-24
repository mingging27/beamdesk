import Foundation
import BeamCore

/// What to capture and how large to send it.
public struct CaptureRequest: Sendable {
    public let config: StreamConfig
    public let clientPixelWidth: Int
    public let clientPixelHeight: Int
    /// Tighter long-edge limit chosen by the quality controller; nil uses the preset's own limit.
    public let maxLongEdge: Int?

    public init(config: StreamConfig, clientPixelWidth: Int, clientPixelHeight: Int, maxLongEdge: Int? = nil) {
        self.config = config
        self.clientPixelWidth = clientPixelWidth
        self.clientPixelHeight = clientPixelHeight
        self.maxLongEdge = maxLongEdge
    }
}

/// Everything the capture pipeline shares with, or reports to, the rest of the host while it runs.
public struct CaptureHooks: Sendable {
    public typealias VideoFrameHandler = @Sendable (_ frame: EncodedVideoFrame, _ encodeMs: Double) -> Void
    public typealias FrameCapturedHandler = @Sendable (_ frameID: UInt32, _ capturedInputIDs: [UInt32], _ noChangeInputIDs: [UInt32]) -> Void

    public var flowController: InFlightFrameController
    public var sharpener: StaticScreenSharpener?
    public var inputCaptureTracker: InputCaptureTracker?
    public var isSendingKeyframe: (@Sendable () -> Bool)?
    public var keyframeBudgetBytes: (@Sendable () -> Int)?
    public var onVideoFrame: VideoFrameHandler
    public var onAudioPacket: (@Sendable (AudioFramePacket) -> Void)?
    public var onFrameCaptured: FrameCapturedHandler?
    /// The running capture stopped by itself. `userStopped` is true when the person ended it from the macOS menu bar.
    public var onCaptureStopped: (@Sendable (_ error: Error, _ userStopped: Bool) -> Void)?

    public init(
        flowController: InFlightFrameController,
        sharpener: StaticScreenSharpener? = nil,
        inputCaptureTracker: InputCaptureTracker? = nil,
        isSendingKeyframe: (@Sendable () -> Bool)? = nil,
        keyframeBudgetBytes: (@Sendable () -> Int)? = nil,
        onVideoFrame: @escaping VideoFrameHandler,
        onAudioPacket: (@Sendable (AudioFramePacket) -> Void)? = nil,
        onFrameCaptured: FrameCapturedHandler? = nil,
        onCaptureStopped: (@Sendable (_ error: Error, _ userStopped: Bool) -> Void)? = nil
    ) {
        self.flowController = flowController
        self.sharpener = sharpener
        self.inputCaptureTracker = inputCaptureTracker
        self.isSendingKeyframe = isSendingKeyframe
        self.keyframeBudgetBytes = keyframeBudgetBytes
        self.onVideoFrame = onVideoFrame
        self.onAudioPacket = onAudioPacket
        self.onFrameCaptured = onFrameCaptured
        self.onCaptureStopped = onCaptureStopped
    }
}

/// Stands in for the error that macOS should have given when the capture stopped.
struct CaptureStopError: LocalizedError {
    var errorDescription: String? { "macOS가 이유를 알리지 않고 화면 캡처를 멈췄습니다." }

    /// ScreenCaptureKit sometimes passes a null pointer to `stream(_:didStopWithError:)`, although Swift is told that
    /// there is always an error. Reading or describing such a value crashes the app.
    static func checked(_ error: Error) -> Error {
        unsafeBitCast(error, to: UInt.self) == 0 ? CaptureStopError() : error
    }
}

/// The screen source `HostServer` drives. The app uses `ScreenCaptureEngine`; tests plug in a fake one,
/// so connection and recovery behaviour can be checked without screen recording permission.
public protocol ScreenCapturing: AnyObject, Sendable {
    func availableDisplays() async throws -> [DisplayInfo]
    func start(_ request: CaptureRequest, hooks: CaptureHooks) async throws -> (displayID: UInt32, width: Int, height: Int)
    func stop() async
    func updateBitrate(kbps: Int)
    func updateFPS(_ fps: Int)
    func requestKeyframe()
    func sendRecoveryKeyframe()
    func drainPendingSlotIfReady()
    func emitSharpeningPass(_ pass: StaticScreenSharpener.SharpenPass)
}
