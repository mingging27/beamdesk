import Foundation

/// Why the Mac does not let an iPad in.
///
/// It cannot be encrypted, so anybody on the way could have written it. That is why only a code is sent, and the iPad has
/// its own words for each.
public enum LoginRefusal: Equatable, Sendable {
    /// Neither the registered iPad nor the QR code on the Mac's screen has this key.
    case unknownKey
    case tooManyAttempts(retryAfter: Int)
    /// Somebody at the Mac ended the last connection a moment ago.
    case endedOnMac
    case declinedOnMac
    case failed

    init(payload: Data) {
        switch payload.first {
        case 1: self = .unknownKey
        case 2: self = .tooManyAttempts(retryAfter: Int(payload.readBigEndianUInt16(at: 1) ?? 0))
        case 3: self = .endedOnMac
        case 4: self = .declinedOnMac
        default: self = .failed
        }
    }

    public func encode() -> Data {
        switch self {
        case .unknownKey: return Data([1])
        case let .tooManyAttempts(seconds):
            var out = Data([2])
            out.appendBigEndian(UInt16(clamping: seconds))
            return out
        case .endedOnMac: return Data([3])
        case .declinedOnMac: return Data([4])
        case .failed: return Data([0])
        }
    }

    /// For the Mac's log. The same every time, so that somebody who keeps trying does not fill it.
    public var reason: String {
        switch self {
        case .unknownKey: return "맥이 모르는 키"
        case .tooManyAttempts: return "실패한 시도가 많아 잠겨 있음"
        case .endedOnMac: return "맥에서 방금 연결을 끊었음"
        case .declinedOnMac: return "맥에서 승인하지 않음"
        case .failed: return "로그인을 마치지 못함"
        }
    }

    /// For the person at the iPad.
    public var message: String {
        switch self {
        case .unknownKey: return "맥이 모르는 키입니다. QR 코드가 만료됐거나 등록이 해제됐을 수 있으니, 맥에서 QR을 새로 띄워 다시 스캔해 주세요."
        case let .tooManyAttempts(seconds): return "실패한 시도가 많아 잠겨 있습니다. \(seconds)초 뒤에 다시 시도해 주세요."
        case .endedOnMac: return "맥에서 연결을 끊었습니다. 잠시 뒤에 다시 연결해 주세요."
        case .declinedOnMac: return "맥에서 이 iPad를 허용하지 않았습니다."
        case .failed: return "로그인을 마치지 못했습니다. 다시 연결해 주세요."
        }
    }
}
