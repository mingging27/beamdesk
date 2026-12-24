import Foundation
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// Inserting a prompt on the Mac through its clipboard, with a made-up clipboard, app and clock.
@MainActor
final class TextPasterTests: XCTestCase {
    private let prompt = "로그인 화면을 고쳐줘.\n\n1. \"비밀번호\" 칸이 안 보임\n2. 이모지 👩🏽‍💻\n\t들여쓴 줄"
    private let clock = ManualClock()
    private let clipboard = FakeClipboard()
    private lazy var app = FakeApp(clipboard: clipboard, clock: clock)
    private lazy var paster = TextPaster(
        pasteboard: clipboard,
        sleep: { [clock] in await clock.sleep($0) },
        pressKey: { [app] in app.press($0, $1) }
    )

    override func tearDown() async throws {
        await clock.advance(by: 60)
    }

    func testAMultiLineKoreanPromptGoesInWholeAndIsSentOnce() async {
        app.pasteDelay = 0.3 // Electron apps read the clipboard some time after ⌘V.
        let failure = await paste(prompt, pressReturn: true)
        XCTAssertNil(failure)
        XCTAssertEqual(app.sent, [prompt])
        XCTAssertEqual(app.field, "")
    }

    func testInsertingWithoutReturnLeavesTheTextInTheField() async {
        let failure = await paste(prompt, pressReturn: false)
        XCTAssertNil(failure)
        await clock.advance(by: 10)
        XCTAssertEqual(app.sent, [])
        XCTAssertEqual(app.field, prompt)
    }

    func testTheOldClipboardComesBackInEveryFormat() async {
        clipboard.copy([
            PasteboardItem(formats: [.init(type: "public.html", data: Data("<b>표</b>".utf8)), .init(type: "public.utf8-plain-text", data: Data("표".utf8))]),
            PasteboardItem(formats: [.init(type: "public.png", data: Data([0x89, 0x50, 0x4E, 0x47]))])
        ])
        let old = clipboard.items
        _ = await paste(prompt, pressReturn: true)
        XCTAssertEqual(clipboard.text, prompt, "앱이 늦게 읽을 수 있으니 바로 되돌리면 안 됩니다.")
        await clock.advance(by: 5)
        XCTAssertEqual(clipboard.items, old)
    }

    func testWhatIsCopiedOnTheMacInTheMeantimeStays() async {
        clipboard.copy("예전 글")
        _ = await paste(prompt, pressReturn: false)
        clipboard.copy("방금 맥에서 복사한 글")
        await clock.advance(by: 10)
        XCTAssertEqual(clipboard.text, "방금 맥에서 복사한 글")
    }

    func testTwoPromptsInARowBothArriveAndTheOldClipboardComesBack() async {
        clipboard.copy("예전 글")
        app.pasteDelay = 0.3
        let first = Task { await paster.paste(id: UUID(), text: "첫 번째 ", pressReturn: false) }
        let second = Task { await paster.paste(id: UUID(), text: "두 번째", pressReturn: true) }
        await clock.advance(by: 2)
        let failures = await [first.value, second.value]
        XCTAssertEqual(failures, [nil, nil])
        XCTAssertEqual(app.sent, ["첫 번째 두 번째"])
        await clock.advance(by: 10)
        XCTAssertEqual(clipboard.text, "예전 글")
    }

    func testTheSameRequestAgainIsNotPastedTwice() async {
        let id = UUID()
        let first = Task { await paster.paste(id: id, text: prompt, pressReturn: true) }
        let whileWorking = Task { await paster.paste(id: id, text: prompt, pressReturn: true) }
        await clock.advance(by: 1)
        let afterwards = Task { await paster.paste(id: id, text: prompt, pressReturn: true) }
        await clock.advance(by: 1)
        let failures = await [first.value, whileWorking.value, afterwards.value]
        XCTAssertEqual(failures, [nil, nil, nil])
        XCTAssertEqual(app.sent, [prompt])
    }

    /// Clipboard managers must not keep the prompt, and BeamDesk's own sync must not send it back to the iPad.
    func testThePromptIsMarkedAsPassingThrough() async {
        _ = await paste(prompt, pressReturn: false)
        XCTAssertTrue(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: clipboard.types))
    }

    func testACopiedPasswordIsStillMarkedSecretAfterItComesBack() async {
        clipboard.copy([PasteboardItem(formats: [
            .init(type: "public.utf8-plain-text", data: Data("비밀".utf8)),
            .init(type: "org.nspasteboard.ConcealedType", data: Data())
        ])])
        _ = await paste(prompt, pressReturn: false)
        await clock.advance(by: 10)
        XCTAssertEqual(clipboard.text, "비밀")
        XCTAssertTrue(ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: clipboard.types))
    }

    func testNothingIsPastedWhenAnotherAppTakesTheClipboardFirst() async {
        clipboard.onWrite = { [clipboard] in
            clipboard.onWrite = nil
            clipboard.copy("다른 앱이 복사한 글")
        }
        let id = UUID()
        let failure = await paste(prompt, pressReturn: true, id: id)
        XCTAssertNotNil(failure)
        XCTAssertEqual(app.pressedKeys, 0)
        await clock.advance(by: 10)
        XCTAssertEqual(clipboard.text, "다른 앱이 복사한 글")

        let secondTry = await paste(prompt, pressReturn: true, id: id)
        XCTAssertNil(secondTry, "실패한 요청은 같은 번호로 다시 시도할 수 있어야 합니다.")
        XCTAssertEqual(app.sent, [prompt])
    }

    func testItStillPastesWhenTheOldClipboardCannotBeRead() async {
        clipboard.copy("읽을 수 없는 글")
        clipboard.isReadable = false
        _ = await paste(prompt, pressReturn: true)
        XCTAssertEqual(app.sent, [prompt])
        await clock.advance(by: 10)
        XCTAssertEqual(clipboard.text, prompt, "되돌릴 것이 없으면 그대로 둡니다.")
    }

    func testAClipboardThatRefusesTheTextIsReported() async {
        clipboard.refusesWrites = true
        let failure = await paste(prompt, pressReturn: true)
        XCTAssertNotNil(failure)
        XCTAssertEqual(app.pressedKeys, 0)
    }

    private func paste(_ text: String, pressReturn: Bool, id: UUID = UUID()) async -> String? {
        let paster = self.paster
        let task = Task { await paster.paste(id: id, text: text, pressReturn: pressReturn) }
        await clock.advance(by: 1)
        return await task.value
    }
}

/// Time that only passes when the test says so.
@MainActor
private final class ManualClock {
    private var now: TimeInterval = 0
    private var sleepers: [(wakeAt: TimeInterval, continuation: CheckedContinuation<Void, Never>)] = []

    func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { sleepers.append((now + seconds, $0)) }
    }

    func advance(by seconds: TimeInterval) async {
        let end = now + seconds
        await letOthersRun()
        while let next = sleepers.indices.min(by: { sleepers[$0].wakeAt < sleepers[$1].wakeAt }), sleepers[next].wakeAt <= end {
            let sleeper = sleepers.remove(at: next)
            now = sleeper.wakeAt
            sleeper.continuation.resume()
            await letOthersRun()
        }
        now = end
    }

    private func letOthersRun() async {
        for _ in 0..<30 { await Task.yield() }
    }
}

@MainActor
private final class FakeClipboard: PasteboardAccess {
    private(set) var items: [PasteboardItem] = []
    private(set) var changeCount = 7
    var isReadable = true
    var refusesWrites = false
    var onWrite: (() -> Void)?

    var types: [String] { items.flatMap(\.formats).map(\.type) }
    var text: String? {
        items.lazy.flatMap(\.formats).first { $0.type == "public.utf8-plain-text" }.map { String(decoding: $0.data, as: UTF8.self) }
    }

    /// Someone uses this Mac.
    func copy(_ items: [PasteboardItem]) {
        self.items = items
        changeCount += 1
    }

    func copy(_ text: String) {
        copy([PasteboardItem(formats: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])])
    }

    func contents() -> [PasteboardItem]? { isReadable ? items : nil }

    func replaceContents(with items: [PasteboardItem]) -> Int? {
        guard !refusesWrites else { return nil }
        copy(items)
        defer { onWrite?() }
        return changeCount
    }
}

/// The app in front on the Mac, with one text field that sends its text on Return.
@MainActor
private final class FakeApp {
    var pasteDelay: TimeInterval = 0
    private(set) var field = ""
    private(set) var sent: [String] = []
    private(set) var pressedKeys = 0
    private let clipboard: FakeClipboard
    private let clock: ManualClock

    init(clipboard: FakeClipboard, clock: ManualClock) {
        self.clipboard = clipboard
        self.clock = clock
    }

    func press(_ key: UInt16, _ modifiers: BeamModifiers) {
        pressedKeys += 1
        if key == KeyCodeMap.macKeyV, modifiers == .command {
            Task {
                await clock.sleep(pasteDelay)
                field += clipboard.text ?? ""
            }
        } else if key == KeyCodeMap.macKeyReturn, modifiers.isEmpty {
            sent.append(field)
            field = ""
        } else {
            XCTFail("예상하지 못한 키입니다: \(key)")
        }
    }
}
