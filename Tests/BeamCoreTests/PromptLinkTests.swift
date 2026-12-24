import Foundation
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// A prompt's way from the iPad over the encrypted connection to the Mac, and the answer's way back.
@MainActor
final class PromptLinkTests: XCTestCase {
    private let prompt = "여러 줄로 쓴\n한글 프롬프트 ✅\n\"끝\""

    func testAPromptReachesTheMacAndIsConfirmed() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        var draft = PromptDraft(text: prompt)
        rig.connection.send(try XCTUnwrap(draft.submit(pressReturn: true)))
        await rig.wait("맥의 확인") { rig.passAnswers(to: &draft) }
        XCTAssertEqual(rig.input.pastes, [.init(text: prompt, pressReturn: true)])
        XCTAssertEqual(draft.text, "")
        await rig.tearDown()
    }

    func testTheReasonForAFailureReachesTheIPad() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.input.setPasteFailure("권한이 꺼져 있습니다.")
        var draft = PromptDraft(text: prompt)
        rig.connection.send(try XCTUnwrap(draft.submit(pressReturn: false)))
        await rig.wait("맥의 답") {
            _ = rig.passAnswers(to: &draft)
            return draft.status == .failed("권한이 꺼져 있습니다.")
        }
        XCTAssertEqual(draft.text, prompt)
        await rig.tearDown()
    }

    func testAPromptLostWithTheConnectionArrivesAfterReconnecting() async throws {
        let rig = LoopbackRig()
        try await rig.startStreaming()
        rig.network.setCut(true)
        var draft = PromptDraft(text: prompt)
        rig.connection.send(try XCTUnwrap(draft.submit(pressReturn: true)))
        rig.network.setCut(false)
        rig.connection.networkChanged(LoopbackRig.hotspot)
        await rig.waitForPicture("재연결")
        XCTAssertEqual(rig.input.pastes, [])

        rig.connection.send(try XCTUnwrap(draft.unanswered))
        await rig.wait("맥의 확인") { rig.passAnswers(to: &draft) }
        XCTAssertEqual(rig.input.pastes, [.init(text: prompt, pressReturn: true)])
        await rig.tearDown()
    }
}

private extension LoopbackRig {
    /// Returns `true` once the Mac has confirmed the prompt.
    func passAnswers(to draft: inout PromptDraft) -> Bool {
        messages.contains { message in
            guard case let .pasteResult(id, failure) = message else { return false }
            return draft.received(answerTo: id, failure: failure)
        }
    }
}
