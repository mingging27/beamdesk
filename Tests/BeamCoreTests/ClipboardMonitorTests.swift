import Foundation
import XCTest
@testable import BeamCore
@testable import BeamHostKit

@MainActor
final class ClipboardMonitorTests: XCTestCase {
    private let clipboard = FakeClipboard()
    private lazy var monitor = ClipboardMonitor(localOriginID: "mac", pasteboard: clipboard)
    private var sent: [String] = []

    override func setUp() async throws {
        clipboard.copy("앱을 켜기 전부터 있던 글")
        monitor.start { [weak self] in self?.sent.append($0) }
    }

    override func tearDown() async throws {
        monitor.stop()
    }

    func testWhatIsCopiedOnTheMacGoesToTheIPadOnce() {
        clipboard.copy("맥에서 복사")
        monitor.pollPasteboard()
        monitor.pollPasteboard()
        clipboard.copy("맥에서 복사") // some clipboard managers write everything again
        monitor.pollPasteboard()
        XCTAssertEqual(sent, ["맥에서 복사"])
    }

    func testTextFromTheIPadIsNotSentBack() {
        monitor.applyRemoteText("iPad에서 보냄", originID: "ipad")
        XCTAssertEqual(clipboard.text, "iPad에서 보냄")
        monitor.pollPasteboard()
        XCTAssertEqual(sent, [])
    }

    func testTheIPadCanSendTheSameTextAgainAfterSomethingElseWasCopiedOnTheMac() {
        monitor.applyRemoteText("주소", originID: "ipad")
        clipboard.copy([PasteboardItem(formats: [.init(type: "public.png", data: Data([1]))])])
        monitor.pollPasteboard()
        monitor.applyRemoteText("주소", originID: "ipad")
        XCTAssertEqual(clipboard.text, "주소")
    }

    func testACopySeenHalfDoneIsNotMissed() {
        clipboard.copy([]) // apps empty the clipboard first and then fill it
        monitor.pollPasteboard()
        clipboard.fill("채워진 글")
        monitor.pollPasteboard()
        XCTAssertEqual(sent, ["채워진 글"])
    }

    func testNeitherAPassingPromptNorTheRestoredClipboardIsSent() async {
        clipboard.copy("원래 있던 글")
        monitor.pollPasteboard()
        let paster = TextPaster(pasteboard: clipboard, sleep: { _ in await Task.yield() }, pressKey: { [self] _, _ in
            monitor.pollPasteboard()
        })
        let failure = await paster.paste(id: UUID(), text: "프롬프트", pressReturn: true)
        XCTAssertNil(failure)
        for _ in 0..<50 where clipboard.text != "원래 있던 글" { await Task.yield() }
        XCTAssertEqual(clipboard.text, "원래 있던 글")
        monitor.pollPasteboard()
        XCTAssertEqual(sent, ["원래 있던 글"])
    }
}
