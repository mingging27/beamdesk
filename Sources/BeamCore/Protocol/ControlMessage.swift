import Foundation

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

public enum ControlMessage: Codable, Sendable, Equatable {
    case hostInfo(
        hostName: String,
        displays: [DisplayInfo],
        activeConfig: StreamConfig,
        audioSampleRate: Int,
        audioChannels: Int,
        grantedDeviceKey: String?
    )
    case clientDisplayMetrics(widthPx: Int, heightPx: Int)
    /// `injectedAtUs` is when the Mac carried the input out, on its own clock.
    case inputCaptureResult(inputID: UInt32, captured: Bool, frameID: UInt32, injectedAtUs: UInt64? = nil)
    case updateConfigPatch(StreamConfigPatch)
    case configSync(activeConfig: StreamConfig, audioSampleRate: Int, audioChannels: Int)
    case requestKeyframe
    /// Something on the Mac keeps the picture away and its owner can fix it. `nil` means that it is over.
    case hostNotice(String?)
    /// Something for the person to read once, such as why a key does nothing.
    case briefNotice(String)
    /// The iPad app went to the background or came back.
    case pauseStream
    case resumeStream
    /// What arrived on the iPad during the last second.
    case abrFeedback(lossRate: Double, lossSampleCount1s: Int, receivedFPS: Double)
    case connectionReport(ConnectionReport)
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
    public var encodeMs: Double = 0
    public var pathKind: TransportPathKind = .homeWiFi
    public var inFlightFrames: Int = 0
    public var codec: VideoCodec = .hevc
    public var width: Int = 0
    public var height: Int = 0

    public init() {}
}
