import Foundation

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
    /// `modifiers` are those that the key is meant to be pressed with, even when they are only buttons on the screen.
    case keyDown(macKeyCode: UInt16, modifiers: BeamModifiers = [])
    case keyUp(macKeyCode: UInt16)
    case unicodeText(String)
    case systemShortcut(SystemShortcutAction)
    /// 0.1s heartbeat sent by iPad while a hardware key is held so Mac repeats safely with a 0.3s dead-man cutoff.
    case keyHoldKeepAlive(macKeyCode: UInt16)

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
            out.appendBigEndian(modifiers.rawValue)
        case let .keyUp(macKeyCode):
            out.append(Tag.keyUp.rawValue)
            out.appendBigEndian(macKeyCode)
        case let .unicodeText(text):
            let utf8 = Data(text.utf8)
            out.append(Tag.unicodeText.rawValue)
            out.appendBigEndian(UInt16(min(utf8.count, Int(UInt16.max))))
            out.append(utf8.prefix(Int(UInt16.max)))
        case let .systemShortcut(action):
            out.append(Tag.systemShortcut.rawValue)
            out.append(action.rawValue)
        case let .keyHoldKeepAlive(macKeyCode):
            out.append(Tag.keyHoldKeepAlive.rawValue)
            out.appendBigEndian(macKeyCode)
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
            guard let code = data.readBigEndianUInt16(at: 1), let mods = data.readBigEndianUInt32(at: 3) else { return nil }
            return .keyDown(macKeyCode: code, modifiers: BeamModifiers(rawValue: mods))
        case .keyUp:
            guard let code = data.readBigEndianUInt16(at: 1) else { return nil }
            return .keyUp(macKeyCode: code)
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
            guard let code = data.readBigEndianUInt16(at: 1) else { return nil }
            return .keyHoldKeepAlive(macKeyCode: code)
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

    func encodeInner() -> Data {
        Data([InnerPayloadType.inputBinary.rawValue]) + encodeBody()
    }

    func encodeBody() -> Data {
        var out = Data()
        out.appendBigEndian(inputID)
        out.append(event.encode())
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
