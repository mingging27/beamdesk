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
    public static func compute(
        macPixelWidth: Int,
        macPixelHeight: Int,
        clientPixelWidth: Int = StreamLimits.defaultClientWidthPx,
        clientPixelHeight: Int = StreamLimits.defaultClientHeightPx,
        maxLongEdge: Int = StreamLimits.codingMaxLongEdge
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
    case coding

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

/// What to stream and how. The frame rate and the bitrate stay within `StreamLimits`, whoever sets them.
public struct StreamConfig: Codable, Equatable, Sendable {
    public var displayID: UInt32
    public var codec: VideoCodec
    public var fps: Int { didSet { fps = StreamLimits.clampFPS(fps) } }
    public var resolutionPreset: ResolutionPreset
    public var targetBitrateKbps: Int { didSet { targetBitrateKbps = StreamLimits.clampBitrateKbps(targetBitrateKbps) } }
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
        self.targetBitrateKbps = StreamLimits.clampBitrateKbps(targetBitrateKbps)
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
    var displayID: UInt32?
    public var codec: VideoCodec?
    var fps: Int?
    var resolutionPreset: ResolutionPreset?
    var targetBitrateKbps: Int?
    var adaptiveBitrate: Bool?
    var fecEnabled: Bool?
    var audioEnabled: Bool?
    var clipboardSyncEnabled: Bool?
    var showCursor: Bool?
    var remoteQuality: RemoteQuality?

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
        if let fps { out.fps = fps }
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
