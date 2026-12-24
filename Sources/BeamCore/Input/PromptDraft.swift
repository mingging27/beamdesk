import Foundation

/// A prompt written on the iPad before it goes to the Mac in one piece. The text only goes away once the Mac has
/// confirmed that it was pasted.
public struct PromptDraft: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case idle
        case sending
        case failed(String)
    }

    private struct Request: Equatable, Sendable {
        let id: UUID
        let text: String
        let pressReturn: Bool

        var message: ControlMessage { .pasteText(id: id, text: text, pressReturn: pressReturn) }
    }

    public static let maxBytes = 512 * 1024

    public var text: String
    public private(set) var status: Status = .idle
    private var request: Request?

    public init(text: String = "") {
        self.text = text
    }

    /// Returns the message for the Mac, or `nil` when there is nothing to send.
    public mutating func submit(pressReturn: Bool) -> ControlMessage? {
        guard status != .sending, !text.isEmpty else { return nil }
        guard text.utf8.count <= Self.maxBytes else {
            status = .failed("글이 너무 깁니다. 나눠서 넣어 주세요.")
            return nil
        }
        // Without an answer nobody knows whether the text arrived. The same id lets the Mac recognize the repetition.
        if request?.text != text || request?.pressReturn != pressReturn {
            request = Request(id: UUID(), text: text, pressReturn: pressReturn)
        }
        status = .sending
        return request?.message
    }

    /// The request to repeat after a reconnect, because the old connection may have lost it or its answer.
    public var unanswered: ControlMessage? {
        status == .sending ? request?.message : nil
    }

    /// Returns `true` when the text has been pasted.
    public mutating func received(answerTo id: UUID, failure: String?) -> Bool {
        guard let request, request.id == id else { return false }
        if let failure {
            status = .failed(failure)
            return false
        }
        status = .idle
        self.request = nil
        // More may have been typed in the meantime.
        if text.hasPrefix(request.text) { text.removeFirst(request.text.count) }
        return true
    }

    public mutating func giveUpWaiting() {
        guard status == .sending else { return }
        status = .failed("맥의 응답이 없습니다. 맥 화면을 확인한 뒤 다시 눌러 주세요.")
    }
}
