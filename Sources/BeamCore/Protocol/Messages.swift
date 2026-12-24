import Foundation

public enum VideoCodec: String, Codable, CaseIterable, Sendable, Identifiable {
    case hevc = "HEVC"
    case h264 = "H264"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hevc: return "HEVC (H.265 · 추천)"
        case .h264: return "H.264 (호환성 우선)"
        }
    }
}

public enum ResolutionPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case codingFit = "codingFit"
    case native = "native"
    case p1440 = "1440p"
    case p1080 = "1080p"
    case p720 = "720p"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codingFit: return "코딩 맞춤 (iPad 화면 비율 · 기본)"
        case .native: return "원본 해상도"
        case .p1440: return "QHD (2560×1440)"
        case .p1080: return "FHD (1920×1080)"
        case .p720: return "HD (1280×720)"
        }
    }

    /// Maximum long-edge dimension in pixels for fixed presets; nil preserves source resolution (capped at 3840).
    public var maxLongEdge: Int? {
        switch self {
        case .codingFit: return StreamLimits.codingMaxLongEdge
        case .native: return nil
        case .p1440: return 2560
        case .p1080: return StreamLimits.codingMinLongEdge
        case .p720: return 1280
        }
    }
}

/// Computes exact output dimensions for the default "코딩" profile:
/// fits Mac's aspect ratio into iPad's actually displayed pixels (capped at maxLongEdge, e.g. 2360 for iPad Air 4)
/// without ever upscaling beyond Mac's native pixels.
public enum CodingResolutionCalculator {
    public static let iPadAir4MaxLongEdge = StreamLimits.codingMaxLongEdge
    public static let defaultClientWidthPx = StreamLimits.defaultClientWidthPx
    public static let defaultClientHeightPx = StreamLimits.defaultClientHeightPx

    public static func compute(
        macPixelWidth: Int,
        macPixelHeight: Int,
        clientPixelWidth: Int = defaultClientWidthPx,
        clientPixelHeight: Int = defaultClientHeightPx,
        maxLongEdge: Int = iPadAir4MaxLongEdge
    ) -> (width: Int, height: Int) {
        let srcW = Double(max(2, macPixelWidth))
        let srcH = Double(max(2, macPixelHeight))

        // Orient iPad viewport bounds to match landscape/portrait of its long/short edges vs Mac
        let rawClientW = Double(max(2, clientPixelWidth))
        let rawClientH = Double(max(2, clientPixelHeight))
        let clientLong = min(Double(maxLongEdge), max(rawClientW, rawClientH))
        let clientShort = min(Double(maxLongEdge), min(rawClientW, rawClientH))
        let (targetBoxW, targetBoxH): (Double, Double) = (srcW >= srcH)
            ? (clientLong, clientShort)
            : (clientShort, clientLong)

        // Aspect-fit into displayed iPad pixels, cap long edge at maxLongEdge, and never upscale (> 1.0)
        let fitScale = min(targetBoxW / srcW, targetBoxH / srcH)
        let longEdgeScale = Double(maxLongEdge) / max(srcW, srcH)
        let scale = min(1.0, min(fitScale, longEdgeScale))

        let outW = max(2, (Int((srcW * scale).rounded()) / 2) * 2)
        let outH = max(2, (Int((srcH * scale).rounded()) / 2) * 2)
        return (outW, outH)
    }
}

public enum QualityPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case coding = "coding"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .coding: return "코딩 (기본)"
        }
    }

    public func apply(to base: StreamConfig) -> StreamConfig {
        patch().applied(to: base)
    }

    public func patch() -> StreamConfigPatch {
        switch self {
        case .coding:
            return StreamConfigPatch(
                codec: .hevc,
                fps: StreamLimits.maxFPS,
                resolutionPreset: .codingFit,
                targetBitrateKbps: StreamLimits.defaultCodingBitrateKbps,
                adaptiveBitrate: true,
                fecEnabled: true,
                audioEnabled: false
            )
        }
    }
}

public enum TransportPathKind: String, Codable, Equatable, Sendable {
    case homeWiFi = "Wi-Fi 직접"
    case tailscale = "Tailscale"
}

public struct DisplayInfo: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let scaleFactor: Double
    public let isMain: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, scaleFactor: Double, isMain: Bool) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.isMain = isMain
    }
}

public struct StreamConfig: Codable, Equatable, Sendable {
    public var displayID: UInt32
    public var codec: VideoCodec
    public var fps: Int
    public var resolutionPreset: ResolutionPreset
    public var targetBitrateKbps: Int
    public var adaptiveBitrate: Bool
    public var fecEnabled: Bool
    public var audioEnabled: Bool
    public var clipboardSyncEnabled: Bool
    public var showCursor: Bool
    public var remoteQuality: RemoteQuality

    public init(
        displayID: UInt32 = 0,
        codec: VideoCodec = .hevc,
        fps: Int = StreamLimits.maxFPS,
        resolutionPreset: ResolutionPreset = .codingFit,
        targetBitrateKbps: Int = StreamLimits.defaultCodingBitrateKbps,
        adaptiveBitrate: Bool = true,
        fecEnabled: Bool = true,
        audioEnabled: Bool = false,
        clipboardSyncEnabled: Bool = true,
        showCursor: Bool = true,
        remoteQuality: RemoteQuality = .standard
    ) {
        self.displayID = displayID
        self.codec = codec
        self.fps = StreamLimits.clampFPS(fps)
        self.resolutionPreset = resolutionPreset
        self.targetBitrateKbps = targetBitrateKbps
        self.adaptiveBitrate = adaptiveBitrate
        self.fecEnabled = fecEnabled
        self.audioEnabled = audioEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.showCursor = showCursor
        self.remoteQuality = remoteQuality
    }

    public static func codingDefault() -> StreamConfig {
        StreamConfig()
    }

    /// Settings saved by an older version may lack newer fields; those get their default.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            displayID: values.decode(UInt32.self, forKey: .displayID),
            codec: values.decode(VideoCodec.self, forKey: .codec),
            fps: values.decode(Int.self, forKey: .fps),
            resolutionPreset: values.decode(ResolutionPreset.self, forKey: .resolutionPreset),
            targetBitrateKbps: values.decode(Int.self, forKey: .targetBitrateKbps),
            adaptiveBitrate: values.decode(Bool.self, forKey: .adaptiveBitrate),
            fecEnabled: values.decode(Bool.self, forKey: .fecEnabled),
            audioEnabled: values.decode(Bool.self, forKey: .audioEnabled),
            clipboardSyncEnabled: values.decode(Bool.self, forKey: .clipboardSyncEnabled),
            showCursor: values.decode(Bool.self, forKey: .showCursor),
            remoteQuality: values.decodeIfPresent(RemoteQuality.self, forKey: .remoteQuality) ?? .standard
        )
    }
}

/// Partial update sent by iPad so client requests change only targeted fields without clobbering Mac-owned settings.
public struct StreamConfigPatch: Codable, Equatable, Sendable {
    public var displayID: UInt32?
    public var codec: VideoCodec?
    public var fps: Int?
    public var resolutionPreset: ResolutionPreset?
    public var targetBitrateKbps: Int?
    public var adaptiveBitrate: Bool?
    public var fecEnabled: Bool?
    public var audioEnabled: Bool?
    public var clipboardSyncEnabled: Bool?
    public var showCursor: Bool?
    public var remoteQuality: RemoteQuality?

    public init(
        displayID: UInt32? = nil,
        codec: VideoCodec? = nil,
        fps: Int? = nil,
        resolutionPreset: ResolutionPreset? = nil,
        targetBitrateKbps: Int? = nil,
        adaptiveBitrate: Bool? = nil,
        fecEnabled: Bool? = nil,
        audioEnabled: Bool? = nil,
        clipboardSyncEnabled: Bool? = nil,
        showCursor: Bool? = nil,
        remoteQuality: RemoteQuality? = nil
    ) {
        self.displayID = displayID
        self.codec = codec
        self.fps = fps
        self.resolutionPreset = resolutionPreset
        self.targetBitrateKbps = targetBitrateKbps
        self.adaptiveBitrate = adaptiveBitrate
        self.fecEnabled = fecEnabled
        self.audioEnabled = audioEnabled
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.showCursor = showCursor
        self.remoteQuality = remoteQuality
    }

    public var isEmpty: Bool {
        displayID == nil && codec == nil && fps == nil && resolutionPreset == nil &&
        targetBitrateKbps == nil && adaptiveBitrate == nil && fecEnabled == nil &&
        audioEnabled == nil && clipboardSyncEnabled == nil && showCursor == nil && remoteQuality == nil
    }

    public func applied(to current: StreamConfig) -> StreamConfig {
        var out = current
        if let displayID { out.displayID = displayID }
        if let codec { out.codec = codec }
        if let fps { out.fps = StreamLimits.clampFPS(fps) }
        if let resolutionPreset { out.resolutionPreset = resolutionPreset }
        if let targetBitrateKbps { out.targetBitrateKbps = targetBitrateKbps }
        if let adaptiveBitrate { out.adaptiveBitrate = adaptiveBitrate }
        if let fecEnabled { out.fecEnabled = fecEnabled }
        if let audioEnabled { out.audioEnabled = audioEnabled }
        if let clipboardSyncEnabled { out.clipboardSyncEnabled = clipboardSyncEnabled }
        if let showCursor { out.showCursor = showCursor }
        if let remoteQuality { out.remoteQuality = remoteQuality }
        return out
    }

    public static func diff(from old: StreamConfig, to new: StreamConfig) -> StreamConfigPatch {
        StreamConfigPatch(
            displayID: old.displayID != new.displayID ? new.displayID : nil,
            codec: old.codec != new.codec ? new.codec : nil,
            fps: old.fps != new.fps ? new.fps : nil,
            resolutionPreset: old.resolutionPreset != new.resolutionPreset ? new.resolutionPreset : nil,
            targetBitrateKbps: old.targetBitrateKbps != new.targetBitrateKbps ? new.targetBitrateKbps : nil,
            adaptiveBitrate: old.adaptiveBitrate != new.adaptiveBitrate ? new.adaptiveBitrate : nil,
            fecEnabled: old.fecEnabled != new.fecEnabled ? new.fecEnabled : nil,
            audioEnabled: old.audioEnabled != new.audioEnabled ? new.audioEnabled : nil,
            clipboardSyncEnabled: old.clipboardSyncEnabled != new.clipboardSyncEnabled ? new.clipboardSyncEnabled : nil,
            showCursor: old.showCursor != new.showCursor ? new.showCursor : nil,
            remoteQuality: old.remoteQuality != new.remoteQuality ? new.remoteQuality : nil
        )
    }
}

public enum SystemShortcutAction: UInt8, Codable, Sendable {
    case missionControl = 1
    case spaceLeft = 2
    case spaceRight = 3
    case spotlight = 4
    case switchInputSource = 5
}

/// High-frequency input events serialized in compact binary format for sub-millisecond transmission.
public enum InputEvent: Equatable, Sendable {
    case mouseMove(x: Float, y: Float, seq: UInt32)
    case mouseMoveDelta(dx: Float, dy: Float, seq: UInt32)
    case mouseDown(button: UInt8, x: Float, y: Float, clickCount: UInt8)
    case mouseUp(button: UInt8, x: Float, y: Float)
    /// `x` and `y` are where the fingers are, or negative for wherever the pointer is.
    case scroll(dx: Float, dy: Float, isPrecise: Bool, x: Float = -1, y: Float = -1)
    /// The fingers left the glass at this speed (points per second). Zero stops a scroll that is still running out.
    case scrollEnd(vx: Float, vy: Float)
    case keyDown(macKeyCode: UInt16, modifiers: UInt32)
    case keyUp(macKeyCode: UInt16, modifiers: UInt32)
    case unicodeText(String)
    case systemShortcut(SystemShortcutAction)
    /// 0.1s heartbeat sent by iPad while a hardware key is held so Mac repeats safely with a 0.3s dead-man cutoff.
    case keyHoldKeepAlive(macKeyCode: UInt16, modifiers: UInt32)

    private enum Tag: UInt8 {
        case mouseMove = 1
        case mouseMoveDelta = 2
        case mouseDown = 3
        case mouseUp = 4
        case scroll = 5
        case keyDown = 6
        case keyUp = 7
        case unicodeText = 8
        case systemShortcut = 10
        case keyHoldKeepAlive = 11
        case scrollEnd = 12
    }

    public var isMeasurableClickOrKey: Bool {
        switch self {
        case .mouseDown, .keyDown, .unicodeText:
            return true
        default:
            return false
        }
    }

    public func encode() -> Data {
        var out = Data()
        switch self {
        case let .mouseMove(x, y, seq):
            out.append(Tag.mouseMove.rawValue)
            out.appendBigEndianFloat(x)
            out.appendBigEndianFloat(y)
            out.appendBigEndian(seq)
        case let .mouseMoveDelta(dx, dy, seq):
            out.append(Tag.mouseMoveDelta.rawValue)
            out.appendBigEndianFloat(dx)
            out.appendBigEndianFloat(dy)
            out.appendBigEndian(seq)
        case let .mouseDown(button, x, y, clickCount):
            out.append(Tag.mouseDown.rawValue)
            out.append(button)
            out.appendBigEndianFloat(x)
            out.appendBigEndianFloat(y)
            out.append(clickCount)
        case let .mouseUp(button, x, y):
            out.append(Tag.mouseUp.rawValue)
            out.append(button)
            out.appendBigEndianFloat(x)
            out.appendBigEndianFloat(y)
        case let .scroll(dx, dy, isPrecise, x, y):
            out.append(Tag.scroll.rawValue)
            out.appendBigEndianFloat(dx)
            out.appendBigEndianFloat(dy)
            out.append(isPrecise ? 1 : 0)
            out.appendBigEndianFloat(x)
            out.appendBigEndianFloat(y)
        case let .scrollEnd(vx, vy):
            out.append(Tag.scrollEnd.rawValue)
            out.appendBigEndianFloat(vx)
            out.appendBigEndianFloat(vy)
        case let .keyDown(macKeyCode, modifiers):
            out.append(Tag.keyDown.rawValue)
            out.appendBigEndian(macKeyCode)
            out.appendBigEndian(modifiers)
        case let .keyUp(macKeyCode, modifiers):
            out.append(Tag.keyUp.rawValue)
            out.appendBigEndian(macKeyCode)
            out.appendBigEndian(modifiers)
        case let .unicodeText(text):
            let utf8 = Data(text.utf8)
            out.append(Tag.unicodeText.rawValue)
            out.appendBigEndian(UInt16(min(utf8.count, Int(UInt16.max))))
            out.append(utf8.prefix(Int(UInt16.max)))
        case let .systemShortcut(action):
            out.append(Tag.systemShortcut.rawValue)
            out.append(action.rawValue)
        case let .keyHoldKeepAlive(macKeyCode, modifiers):
            out.append(Tag.keyHoldKeepAlive.rawValue)
            out.appendBigEndian(macKeyCode)
            out.appendBigEndian(modifiers)
        }
        return out
    }

    public static func decode(_ data: Data) -> InputEvent? {
        guard let first = data.first, let tag = Tag(rawValue: first) else { return nil }
        switch tag {
        case .mouseMove:
            guard data.count >= 13,
                  let x = data.readBigEndianFloat(at: 1),
                  let y = data.readBigEndianFloat(at: 5),
                  let seq = data.readBigEndianUInt32(at: 9) else { return nil }
            return .mouseMove(x: x, y: y, seq: seq)
        case .mouseMoveDelta:
            guard data.count >= 13,
                  let dx = data.readBigEndianFloat(at: 1),
                  let dy = data.readBigEndianFloat(at: 5),
                  let seq = data.readBigEndianUInt32(at: 9) else { return nil }
            return .mouseMoveDelta(dx: dx, dy: dy, seq: seq)
        case .mouseDown:
            guard data.count >= 11,
                  let x = data.readBigEndianFloat(at: 2),
                  let y = data.readBigEndianFloat(at: 6) else { return nil }
            let s = data.startIndex
            return .mouseDown(button: data[s + 1], x: x, y: y, clickCount: data[s + 10])
        case .mouseUp:
            guard data.count >= 10,
                  let x = data.readBigEndianFloat(at: 2),
                  let y = data.readBigEndianFloat(at: 6) else { return nil }
            let s = data.startIndex
            return .mouseUp(button: data[s + 1], x: x, y: y)
        case .scroll:
            guard let dx = data.readBigEndianFloat(at: 1),
                  let dy = data.readBigEndianFloat(at: 5),
                  let isPrecise = data.dropFirst(9).first,
                  let x = data.readBigEndianFloat(at: 10),
                  let y = data.readBigEndianFloat(at: 14) else { return nil }
            return .scroll(dx: dx, dy: dy, isPrecise: isPrecise != 0, x: x, y: y)
        case .scrollEnd:
            guard let vx = data.readBigEndianFloat(at: 1),
                  let vy = data.readBigEndianFloat(at: 5) else { return nil }
            return .scrollEnd(vx: vx, vy: vy)
        case .keyDown:
            guard data.count >= 7,
                  let code = data.readBigEndianUInt16(at: 1),
                  let mods = data.readBigEndianUInt32(at: 3) else { return nil }
            return .keyDown(macKeyCode: code, modifiers: mods)
        case .keyUp:
            guard data.count >= 7,
                  let code = data.readBigEndianUInt16(at: 1),
                  let mods = data.readBigEndianUInt32(at: 3) else { return nil }
            return .keyUp(macKeyCode: code, modifiers: mods)
        case .unicodeText:
            guard data.count >= 3, let len = data.readBigEndianUInt16(at: 1) else { return nil }
            let endOffset = 3 + Int(len)
            guard data.count >= endOffset else { return nil }
            let s = data.startIndex
            let slice = data.subdata(in: (s + 3)..<(s + endOffset))
            guard let text = String(data: slice, encoding: .utf8) else { return nil }
            return .unicodeText(text)
        case .systemShortcut:
            guard data.count >= 2 else { return nil }
            let s = data.startIndex
            guard let action = SystemShortcutAction(rawValue: data[s + 1]) else { return nil }
            return .systemShortcut(action)
        case .keyHoldKeepAlive:
            guard data.count >= 7,
                  let code = data.readBigEndianUInt16(at: 1),
                  let mods = data.readBigEndianUInt32(at: 3) else { return nil }
            return .keyHoldKeepAlive(macKeyCode: code, modifiers: mods)
        }
    }
}

/// Binary wrapper attaching a monotonic `inputID` (`0` = untracked) for click-to-display latency measurement.
public struct TrackedInputPacket: Equatable, Sendable {
    public let inputID: UInt32
    public let event: InputEvent

    public init(inputID: UInt32 = 0, event: InputEvent) {
        self.inputID = inputID
        self.event = event
    }

    public func encodeInner() -> Data {
        let evBytes = event.encode()
        var out = Data(capacity: 5 + evBytes.count)
        out.append(InnerPayloadType.inputBinary.rawValue)
        out.appendBigEndian(inputID)
        out.append(evBytes)
        return out
    }

    public static func decodeBody(_ body: Data) -> TrackedInputPacket? {
        guard body.count >= 5, let inputID = body.readBigEndianUInt32(at: 0) else { return nil }
        let s = body.startIndex
        let evData = body.subdata(in: (s + 4)..<body.endIndex)
        guard let ev = InputEvent.decode(evData) else { return nil }
        return TrackedInputPacket(inputID: inputID, event: ev)
    }
}

public enum ControlMessage: Codable, Sendable, Equatable {
    case hostInfo(
        hostName: String,
        displays: [DisplayInfo],
        activeConfig: StreamConfig,
        audioSampleRate: Int,
        audioChannels: Int,
        directUDPPort: UInt16,
        pathKind: TransportPathKind,
        grantedDeviceKey: String?
    )
    case clientDisplayMetrics(widthPx: Int, heightPx: Int)
    case inputCaptureResult(inputID: UInt32, captured: Bool, frameID: UInt32)
    case updateConfig(StreamConfig)
    case updateConfigPatch(StreamConfigPatch)
    case configSync(activeConfig: StreamConfig, audioSampleRate: Int, audioChannels: Int)
    case requestKeyframe
    /// Something on the Mac keeps the picture away and its owner can fix it. `nil` means that it is over.
    case hostNotice(String?)
    /// The iPad app went to the background or came back.
    case pauseStream
    case resumeStream
    case abrFeedback(
        rttMs: Double,
        lossRate: Double,
        receivedFPS: Double,
        decodeMs: Double,
        fecRecovered: Int,
        lastPresentedFrameID: UInt32,
        lossSampleCount1s: Int = 0
    )
    case clipboardUpdate(text: String, originID: String)
    /// Insert `text` at the Mac's cursor in one piece. The same `id` again means that the answer got lost, not that the
    /// text should be inserted twice.
    case pasteText(id: UUID, text: String, pressReturn: Bool)
    /// `failure` tells the user what went wrong; `nil` means that the text was pasted.
    case pasteResult(id: UUID, failure: String?)
    case releaseAllInputs
    case disconnect(reason: String)

    public func encodeInner() throws -> Data {
        let json = try JSONEncoder().encode(self)
        var out = Data(capacity: 1 + json.count)
        out.append(InnerPayloadType.controlJSON.rawValue)
        out.append(json)
        return out
    }

    public static func decodeJSON(_ data: Data) throws -> ControlMessage {
        try JSONDecoder().decode(ControlMessage.self, from: data)
    }
}

public struct StreamTelemetry: Equatable, Sendable {
    public var rttMs: Double = 0
    public var fps: Double = 0
    public var bitrateMbps: Double = 0
    public var packetLossPercent: Double = 0
    public var decodeMs: Double = 0
    public var encodeMs: Double = 0
    public var fecRecovered: Int = 0
    public var transportMode: String = "UDP 전용 E2EE"
    public var pathKind: TransportPathKind = .homeWiFi
    public var inFlightFrames: Int = 0
    public var codec: VideoCodec = .hevc
    public var width: Int = 0
    public var height: Int = 0

    public init() {}
}
