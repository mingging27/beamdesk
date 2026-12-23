import Foundation

public enum VideoCodec: String, Codable, CaseIterable, Sendable, Identifiable {
    case hevc = "HEVC"
    case h264 = "H264"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hevc: return "HEVC (H.265 · LTE/5G 추천)"
        case .h264: return "H.264 (호환성 우선)"
        }
    }
}

public enum ResolutionPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case native = "native"
    case p1440 = "1440p"
    case p1080 = "1080p"
    case p720 = "720p"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .native: return "원본 해상도"
        case .p1440: return "QHD (2560×1440)"
        case .p1080: return "FHD (1920×1080)"
        case .p720: return "HD (1280×720 · LTE 절약)"
        }
    }

    /// Maximum long-edge dimension in pixels; nil preserves source resolution (capped at 3840).
    public var maxLongEdge: Int? {
        switch self {
        case .native: return nil
        case .p1440: return 2560
        case .p1080: return 1920
        case .p720: return 1280
        }
    }
}

public enum QualityPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case ultraLowLatency = "ultraLowLatency"
    case balanced = "balanced"
    case highQuality = "highQuality"
    case cellularSaver = "cellularSaver"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ultraLowLatency: return "초저지연"
        case .balanced: return "균형 (추천)"
        case .highQuality: return "고화질"
        case .cellularSaver: return "LTE/5G 절약"
        }
    }

    public func apply(to base: StreamConfig) -> StreamConfig {
        var cfg = base
        switch self {
        case .ultraLowLatency:
            cfg.codec = .hevc
            cfg.fps = 60
            cfg.resolutionPreset = .p1080
            cfg.targetBitrateKbps = 8_000
            cfg.adaptiveBitrate = true
            cfg.fecEnabled = true
        case .balanced:
            cfg.codec = .hevc
            cfg.fps = 60
            cfg.resolutionPreset = .p1440
            cfg.targetBitrateKbps = 12_000
            cfg.adaptiveBitrate = true
            cfg.fecEnabled = true
        case .highQuality:
            cfg.codec = .hevc
            cfg.fps = 60
            cfg.resolutionPreset = .native
            cfg.targetBitrateKbps = 25_000
            cfg.adaptiveBitrate = true
            cfg.fecEnabled = false
        case .cellularSaver:
            cfg.codec = .hevc
            cfg.fps = 60
            cfg.resolutionPreset = .p720
            cfg.targetBitrateKbps = 4_000
            cfg.adaptiveBitrate = true
            cfg.fecEnabled = true
        }
        return cfg
    }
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

    public init(
        displayID: UInt32 = 0,
        codec: VideoCodec = .hevc,
        fps: Int = 60,
        resolutionPreset: ResolutionPreset = .p1080,
        targetBitrateKbps: Int = 10_000,
        adaptiveBitrate: Bool = true,
        fecEnabled: Bool = true,
        audioEnabled: Bool = true,
        clipboardSyncEnabled: Bool = true,
        showCursor: Bool = true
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
    }
}

public enum SystemShortcutAction: UInt8, Codable, Sendable {
    case missionControl = 1
    case spaceLeft = 2
    case spaceRight = 3
    case spotlight = 4
    case switchInputSource = 5 // 한/영 전환 (Ctrl+Space or CapsLock)
    case showDesktop = 6
    case lockScreen = 7
}

/// High-frequency input events serialized in compact binary format for sub-millisecond transmission.
public enum InputEvent: Equatable, Sendable {
    case mouseMove(x: Float, y: Float, seq: UInt32)
    case mouseMoveDelta(dx: Float, dy: Float, seq: UInt32)
    case mouseDown(button: UInt8, x: Float, y: Float, clickCount: UInt8)
    case mouseUp(button: UInt8, x: Float, y: Float)
    case scroll(dx: Float, dy: Float, isPrecise: Bool)
    case keyDown(macKeyCode: UInt16, modifiers: UInt32)
    case keyUp(macKeyCode: UInt16, modifiers: UInt32)
    case unicodeText(String)
    case magnify(delta: Float)
    case systemShortcut(SystemShortcutAction)

    private enum Tag: UInt8 {
        case mouseMove = 1
        case mouseMoveDelta = 2
        case mouseDown = 3
        case mouseUp = 4
        case scroll = 5
        case keyDown = 6
        case keyUp = 7
        case unicodeText = 8
        case magnify = 9
        case systemShortcut = 10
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
        case let .scroll(dx, dy, isPrecise):
            out.append(Tag.scroll.rawValue)
            out.appendBigEndianFloat(dx)
            out.appendBigEndianFloat(dy)
            out.append(isPrecise ? 1 : 0)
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
        case let .magnify(delta):
            out.append(Tag.magnify.rawValue)
            out.appendBigEndianFloat(delta)
        case let .systemShortcut(action):
            out.append(Tag.systemShortcut.rawValue)
            out.append(action.rawValue)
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
            guard data.count >= 10,
                  let dx = data.readBigEndianFloat(at: 1),
                  let dy = data.readBigEndianFloat(at: 5) else { return nil }
            let s = data.startIndex
            return .scroll(dx: dx, dy: dy, isPrecise: data[s + 9] != 0)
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
        case .magnify:
            guard data.count >= 5, let delta = data.readBigEndianFloat(at: 1) else { return nil }
            return .magnify(delta: delta)
        case .systemShortcut:
            guard data.count >= 2 else { return nil }
            let s = data.startIndex
            guard let action = SystemShortcutAction(rawValue: data[s + 1]) else { return nil }
            return .systemShortcut(action)
        }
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
        grantedDeviceToken: String?
    )
    case updateConfig(StreamConfig)
    case requestKeyframe
    case ping(clientTimestampNs: UInt64)
    case pong(clientTimestampNs: UInt64, serverTimestampNs: UInt64)
    case abrFeedback(
        rttMs: Double,
        lossRate: Double,
        receivedFPS: Double,
        decodeMs: Double,
        fecRecovered: Int
    )
    case clipboardUpdate(text: String, originID: String)
    case transportSwitch(useTCPFallback: Bool)
    case clientUDPReady(port: UInt16)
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

public enum RelayRole: String, Codable, Sendable {
    case host
    case client
}

public enum RelayControlMessage: Codable, Sendable, Equatable {
    case register(role: RelayRole, roomCode: String, deviceName: String)
    case registered(roomCode: String, peerOnline: Bool)
    case peerJoined(role: RelayRole, deviceName: String)
    case peerEndpoint(host: String, udpPort: UInt16)
    case peerDisconnected
    case keepalive
    case error(String)
}

public struct StreamTelemetry: Equatable, Sendable {
    public var rttMs: Double = 0
    public var fps: Double = 0
    public var bitrateMbps: Double = 0
    public var packetLossPercent: Double = 0
    public var decodeMs: Double = 0
    public var encodeMs: Double = 0
    public var fecRecovered: Int = 0
    public var transportMode: String = "UDP E2EE"
    public var codec: VideoCodec = .hevc
    public var width: Int = 0
    public var height: Int = 0

    public init() {}
}
