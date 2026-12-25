import Foundation
@testable import BeamCore
@testable import BeamHostKit

/// Produces made-up video frames through the same flow control as the real capture engine, and starts and stops as
/// slowly as ScreenCaptureKit does.
final class FakeScreen: ScreenCapturing, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "test.screen")
    private let sequence = MonotonicFrameSequence()
    private var hooks: CaptureHooks?
    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var needsKeyframe = true
    private var hasWaitingFrame = false
    private var busyOperations = 0
    private var _overlaps = 0
    private var _requests: [CaptureRequest] = []
    private var _failNextStart = false
    private var failsToStart = false
    private var isStill = false
    private var _bitratesKbps: [Int] = []
    private var _fps: [Int] = []

    let displays = [DisplayInfo(id: 1, name: "내장 디스플레이", width: 2560, height: 1664, scaleFactor: 2, isMain: true)]

    var isRunning: Bool { lock.withLock { hooks != nil } }
    var requests: [CaptureRequest] { lock.withLock { _requests } }
    /// How often a start or stop began before the previous one had finished.
    var overlappingOperations: Int { lock.withLock { _overlaps } }

    /// What the server asked for while the stream was running.
    var bitratesKbps: [Int] { lock.withLock { _bitratesKbps } }
    var framesPerSecond: [Int] { lock.withLock { _fps } }

    /// Nothing on the screen changes, so no frames are captured.
    func setStill(_ still: Bool) { lock.withLock { isStill = still } }

    /// Another file full of code appears at once and then stays still. The real encoder made frames of these sizes on
    /// a 3 Mbps connection (`BeamSelfCheck --sharpness`).
    func switchFile() {
        queue.async {
            self.lock.withLock { self.hooks }?.sharpener?.onScreenChanged(dirtyAreaRatio: 1)
            self.emit(keyframe: false, bytes: 95_000)
        }
    }

    func emitSharpeningPass(_ pass: StaticScreenSharpener.SharpenPass) {
        queue.async {
            guard let hooks = self.lock.withLock({ self.hooks }) else { return }
            guard hooks.flowController.inFlightCount == 0 else {
                hooks.sharpener?.cancelPendingPass(pass)
                return
            }
            let bytes = [49_000, 62_000, 8_000][min(pass.passIndex, 3) - 1]
            self.emit(keyframe: false, bytes: bytes)
            hooks.sharpener?.markPassEncoded(pass, encodedBytes: bytes)
        }
    }

    /// As if screen recording permission were missing.
    func setFailsToStart(_ fails: Bool) { lock.withLock { failsToStart = fails } }

    func failNextStart() { lock.withLock { _failNextStart = true } }

    /// The capture dies the way ScreenCaptureKit reports it.
    func breakDown(userStopped: Bool = false) {
        let hooks = lock.withLock { () -> CaptureHooks? in
            timer?.cancel()
            timer = nil
            defer { self.hooks = nil }
            return self.hooks
        }
        hooks?.onCaptureStopped?(Failure(), userStopped)
    }

    func availableDisplays() async throws -> [DisplayInfo] { displays }

    func start(_ request: CaptureRequest, hooks: CaptureHooks) async throws -> (displayID: UInt32, width: Int, height: Int) {
        beginOperation()
        defer { endOperation() }
        halt()
        try? await Task.sleep(for: .milliseconds(40))
        let fails = lock.withLock { () -> Bool in
            _requests.append(request)
            defer { _failNextStart = false }
            return _failNextStart || failsToStart
        }
        if fails { throw Failure() }
        let fps = max(1, request.config.fps)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
        timer.setEventHandler { [weak self] in self?.captured() }
        lock.withLock {
            generation = hooks.flowController.onPipelineReconfigured(targetFPS: fps)
            self.hooks = hooks
            self.timer = timer
            needsKeyframe = true
            hasWaitingFrame = false
        }
        timer.resume()
        return (1, 2360, 1534)
    }

    func stop() async {
        beginOperation()
        defer { endOperation() }
        halt()
        try? await Task.sleep(for: .milliseconds(120))
        // The real engine switches its encoder off only now, whichever stream that encoder belongs to.
        halt()
    }

    func updateBitrate(kbps: Int) { lock.withLock { _bitratesKbps.append(kbps) } }
    func updateFPS(_ fps: Int) { lock.withLock { _fps.append(fps) } }
    func requestKeyframe() { lock.withLock { needsKeyframe = true } }
    func sendRecoveryKeyframe() { queue.async { self.emit(keyframe: true) } }

    func drainPendingSlotIfReady() {
        queue.async {
            guard let hooks = self.lock.withLock({ self.hasWaitingFrame ? self.hooks : nil }),
                  hooks.flowController.canEncodeNow(isSendingKeyframe: hooks.isSendingKeyframe?() ?? false) else { return }
            self.lock.withLock { self.hasWaitingFrame = false }
            self.emit(keyframe: false)
        }
    }

    // MARK: - Frames

    private func captured() {
        guard let hooks = lock.withLock({ isStill ? nil : self.hooks }) else { return }
        if hooks.flowController.onCaptureArrival(isSendingKeyframe: hooks.isSendingKeyframe?() ?? false) == .encodeImmediately {
            emit(keyframe: false)
        } else {
            lock.withLock { hasWaitingFrame = true }
        }
    }

    private func emit(keyframe: Bool, bytes: Int = 3_000) {
        guard let (hooks, isKey, generation) = lock.withLock({ () -> (CaptureHooks, Bool, UInt64)? in
            guard let hooks else { return nil }
            defer { needsKeyframe = false }
            return (hooks, keyframe || needsKeyframe, generation)
        }) else { return }
        let frame = EncodedVideoFrame(
            frameID: sequence.next(),
            timestampUs: UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000),
            codec: .hevc,
            isKeyframe: isKey,
            width: 2360,
            height: 1534,
            payload: Data(repeating: 0xA5, count: isKey ? 24_000 : bytes)
        )
        guard hooks.flowController.didSubmitFrame(
            frameID: frame.frameID,
            wireBytes: frame.payload.count,
            isRecoveryKeyframe: keyframe,
            generation: generation
        ) else { return }
        hooks.onVideoFrame(frame, 5)
    }

    private func halt() {
        lock.withLock {
            timer?.cancel()
            timer = nil
            hooks = nil
        }
    }

    private func beginOperation() {
        lock.withLock {
            if busyOperations > 0 { _overlaps += 1 }
            busyOperations += 1
        }
    }

    private func endOperation() { lock.withLock { busyOperations -= 1 } }
}

/// Remembers the input that reached the Mac and which buttons are still down.
final class FakeInput: RemoteInputInjecting, @unchecked Sendable {
    struct Paste: Equatable {
        let text: String
        let pressReturn: Bool
    }

    var onProblem: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private var _events: [InputEvent] = []
    private var _isMouseDown = false
    private var _pastes: [Paste] = []
    private var pasteFailure: String?
    private var _roundTrip: TimeInterval = 0

    var roundTrip: TimeInterval { lock.withLock { _roundTrip } }
    var events: [InputEvent] { lock.withLock { _events } }
    var isMouseDown: Bool { lock.withLock { _isMouseDown } }
    var pastes: [Paste] { lock.withLock { _pastes } }

    func setPasteFailure(_ failure: String?) { lock.withLock { pasteFailure = failure } }

    func paste(id: UUID, text: String, pressReturn: Bool) async -> String? {
        lock.withLock {
            _pastes.append(Paste(text: text, pressReturn: pressReturn))
            return pasteFailure
        }
    }

    func updateDisplay(displayID: UInt32) {}

    func roundTripMeasured(_ roundTrip: TimeInterval) { lock.withLock { _roundTrip = roundTrip } }

    func handle(_ event: InputEvent) {
        lock.withLock {
            _events.append(event)
            switch event {
            case .mouseDown: _isMouseDown = true
            case .mouseUp: _isMouseDown = false
            default: break
            }
        }
    }

    func releaseAllAndReset() { lock.withLock { _isMouseDown = false } }
}

/// Every window is gone after one click.
struct ClosingWindows: WindowLookup {
    func findWindow(at place: CGPoint, _ answer: @escaping @Sendable (Int) -> Void) { answer(1) }
    func isWindow(_ number: Int, at place: CGPoint) -> Bool { false }
}

final class RecordingHostDelegate: HostServerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _connected = 0
    private var _disconnectReasons: [String] = []
    private var _log: [String] = []
    private var _registeredDevice: RegisteredDevice?
    private var _approves = true
    private var _requests: [PendingPairingRequest.Details] = []

    var connectedCount: Int { lock.withLock { _connected } }
    var disconnectReasons: [String] { lock.withLock { _disconnectReasons } }
    var log: [String] { lock.withLock { _log } }
    var registeredDevice: RegisteredDevice? { lock.withLock { _registeredDevice } }

    /// What the person at the Mac was shown before the click on [승인].
    var approvalRequests: [PendingPairingRequest.Details] { lock.withLock { _requests } }

    func setApproves(_ approves: Bool) { lock.withLock { _approves = approves } }

    func hostServerDidLog(_ message: String, level: BeamLogLevel) { lock.withLock { _log.append(message) } }
    func hostServerClientConnected(deviceName: String) { lock.withLock { _connected += 1 } }
    func hostServerClientDisconnected(reason: String) { lock.withLock { _disconnectReasons.append(reason) } }
    func hostServerTelemetryUpdated(_ telemetry: StreamTelemetry) {}
    func hostServerDidUpdateConfig(_ config: StreamConfig) {}
    func hostServerDidReceiveRemoteClipboard(_ text: String, originID: String) {}
    func hostServerRegisteredDeviceUpdated(_ device: RegisteredDevice?) { lock.withLock { _registeredDevice = device } }
    func hostServerPairingSessionConsumed() {}
    func hostServerRequestManualApproval(of request: PendingPairingRequest.Details) async -> Bool {
        lock.withLock {
            _requests.append(request)
            return _approves
        }
    }
    func hostServerCancelPendingApproval(for connectionID: ObjectIdentifier, reason: String) {}
}

/// The Mac's clipboard, and `copy` is somebody using it.
@MainActor
final class FakeClipboard: PasteboardAccess {
    private(set) var items: [PasteboardItem] = []
    private(set) var changeCount = 7
    var isReadable = true
    var refusesWrites = false
    var onWrite: (() -> Void)?

    var types: [String] { items.flatMap(\.formats).map(\.type) }
    var text: String? {
        items.lazy.flatMap(\.formats).first { $0.type == "public.utf8-plain-text" }.map { String(decoding: $0.data, as: UTF8.self) }
    }

    func copy(_ items: [PasteboardItem]) {
        self.items = items
        changeCount += 1
    }

    func copy(_ text: String) {
        copy([PasteboardItem(text: text)])
    }

    /// Adds the contents after emptying, which does not count as another change.
    func fill(_ text: String) {
        items = [PasteboardItem(text: text)]
    }

    func contents() -> [PasteboardItem]? { isReadable ? items : nil }

    func replaceContents(with items: [PasteboardItem]) -> Int? {
        guard !refusesWrites else { return nil }
        copy(items)
        defer { onWrite?() }
        return changeCount
    }
}
