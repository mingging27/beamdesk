import Foundation
import XCTest
@testable import BeamCore

/// What happens to a prompt on the iPad between pressing the button and the Mac's answer.
final class PromptDraftTests: XCTestCase {
    private let prompt = "로그인 화면을 고쳐줘.\n\n1. \"비밀번호\" 칸이 안 보임\n2. C:\\경로 / 이모지 👩🏽‍💻\n\t들여쓴 줄"

    func testALongKoreanPromptSurvivesTheTripToTheMac() throws {
        let message = ControlMessage.pasteText(id: UUID(), text: prompt, pressReturn: true)
        XCTAssertEqual(try ControlMessage.decodeJSON(message.encodeInner().dropFirst()), message)
    }

    func testTheTextStaysUntilTheMacHasPastedIt() throws {
        var draft = PromptDraft(text: prompt)
        let request = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        XCTAssertEqual(request.text, prompt)
        XCTAssertTrue(request.pressReturn)
        XCTAssertEqual(draft.text, prompt)
        XCTAssertEqual(draft.status, .sending)

        XCTAssertTrue(draft.received(answerTo: request.id, failure: nil))
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.status, .idle)
    }

    func testAFailureKeepsTheTextAndSaysWhy() throws {
        var draft = PromptDraft(text: prompt)
        let request = try XCTUnwrap(Request(draft.submit(pressReturn: false)))
        XCTAssertFalse(draft.received(answerTo: request.id, failure: "권한이 꺼져 있습니다."))
        XCTAssertEqual(draft.text, prompt)
        XCTAssertEqual(draft.status, .failed("권한이 꺼져 있습니다."))
    }

    func testSendingAgainAfterSilenceIsTheSameRequest() throws {
        var draft = PromptDraft(text: prompt)
        let first = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        draft.giveUpWaiting()
        XCTAssertEqual(draft.text, prompt)
        guard case .failed = draft.status else { return XCTFail("답이 없었다는 것을 알려야 합니다.") }

        let second = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        XCTAssertEqual(second.id, first.id, "맥이 이미 넣었다면 두 번 넣지 않게 같은 번호여야 합니다.")
        XCTAssertTrue(draft.received(answerTo: first.id, failure: nil))
    }

    func testAnotherTextOrAnotherButtonIsANewRequest() throws {
        var draft = PromptDraft(text: prompt)
        let first = try XCTUnwrap(Request(draft.submit(pressReturn: false)))
        draft.giveUpWaiting()
        let withReturn = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        XCTAssertNotEqual(withReturn.id, first.id)
        draft.giveUpWaiting()
        draft.text += "!"
        XCTAssertNotEqual(Request(draft.submit(pressReturn: true))?.id, withReturn.id)
    }

    func testTheSameWordsAfterASuccessAreANewRequest() throws {
        var draft = PromptDraft(text: "계속")
        let first = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        XCTAssertTrue(draft.received(answerTo: first.id, failure: nil))
        draft.text = "계속"
        XCTAssertNotEqual(Request(draft.submit(pressReturn: true))?.id, first.id)
    }

    func testARequestIsRepeatedAfterReconnectingUntilItIsAnswered() throws {
        var draft = PromptDraft(text: prompt)
        XCTAssertNil(draft.unanswered)
        let sent = draft.submit(pressReturn: true)
        XCTAssertEqual(draft.unanswered, sent)
        XCTAssertTrue(draft.received(answerTo: try XCTUnwrap(Request(sent)).id, failure: nil))
        XCTAssertNil(draft.unanswered)

        draft.text = "다른 글"
        XCTAssertNotNil(draft.submit(pressReturn: true))
        draft.giveUpWaiting()
        XCTAssertNil(draft.unanswered, "실패라고 알린 뒤에 저절로 들어가면 안 됩니다.")
    }

    func testWordsTypedWhileSendingStay() throws {
        var draft = PromptDraft(text: "첫 문장.")
        let request = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        draft.text += " 다음 문장"
        XCTAssertTrue(draft.received(answerTo: request.id, failure: nil))
        XCTAssertEqual(draft.text, " 다음 문장")

        let second = try XCTUnwrap(Request(draft.submit(pressReturn: true)))
        draft.text = "가운데를 고친 글"
        XCTAssertTrue(draft.received(answerTo: second.id, failure: nil))
        XCTAssertEqual(draft.text, "가운데를 고친 글", "무엇이 들어갔는지 확실하지 않으면 지우지 않습니다.")
    }

    func testAnAnswerToAnotherRequestChangesNothing() {
        var draft = PromptDraft(text: prompt)
        _ = draft.submit(pressReturn: true)
        XCTAssertFalse(draft.received(answerTo: UUID(), failure: nil))
        XCTAssertEqual(draft.text, prompt)
        XCTAssertEqual(draft.status, .sending)
    }

    func testPressingTwiceSendsOnce() {
        var draft = PromptDraft(text: prompt)
        XCTAssertNotNil(draft.submit(pressReturn: true))
        XCTAssertNil(draft.submit(pressReturn: true))
    }

    func testNothingAndTooMuchAreNotSent() {
        var empty = PromptDraft()
        XCTAssertNil(empty.submit(pressReturn: true))
        XCTAssertEqual(empty.status, .idle)

        var huge = PromptDraft(text: String(repeating: "가", count: PromptDraft.maxBytes / 3 + 1))
        XCTAssertNil(huge.submit(pressReturn: true))
        guard case .failed = huge.status else { return XCTFail("너무 길다고 알려야 합니다.") }
        XCTAssertFalse(huge.text.isEmpty)
    }

    private struct Request {
        let id: UUID
        let text: String
        let pressReturn: Bool

        init?(_ message: ControlMessage?) {
            guard case let .pasteText(id, text, pressReturn)? = message else { return nil }
            (self.id, self.text, self.pressReturn) = (id, text, pressReturn)
        }
    }
}
