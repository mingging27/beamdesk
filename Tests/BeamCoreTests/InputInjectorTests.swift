import ApplicationServices
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// What macOS gets to see when the iPad types and clicks. Nothing here reaches the real keyboard or pointer.
final class InputInjectorTests: XCTestCase {
    private struct Event: Equatable, CustomStringConvertible {
        let key: UInt16?
        let mouse: CGEventType?
        let clickCount: Int64
        let flags: CGEventFlags

        init(_ key: UInt16, _ flags: CGEventFlags = []) {
            (self.key, mouse, clickCount, self.flags) = (key, nil, 0, flags)
        }

        init(_ mouse: CGEventType, clickCount: Int64 = 1, _ flags: CGEventFlags = []) {
            (key, self.mouse, self.clickCount, self.flags) = (nil, mouse, clickCount, flags)
        }

        init(_ event: CGEvent) {
            let flags = event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, .maskNumericPad])
            switch event.type {
            case .leftMouseDown, .leftMouseUp:
                self.init(event.type, clickCount: event.getIntegerValueField(.mouseEventClickState), flags)
            case .mouseMoved, .leftMouseDragged, .scrollWheel:
                self.init(event.type, clickCount: 0, flags)
            default:
                self.init(UInt16(event.getIntegerValueField(.keyboardEventKeycode)), flags)
            }
        }

        var description: String { (key.map { "key \($0)" } ?? "mouse \(mouse?.rawValue ?? 0) ×\(clickCount)") + " flags \(flags.rawValue)" }
    }

    private final class Posted: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [Event] = []
        private var _times: [TimeInterval] = []
        var events: [Event] { lock.withLock { _events } }
        var times: [TimeInterval] { lock.withLock { _times } }
        func add(_ event: CGEvent) {
            lock.withLock {
                _events.append(Event(event))
                _times.append(ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    /// One window in front of the desktop.
    private final class Windows: WindowLookup, @unchecked Sendable {
        private static let desktop = 1, dialog = 2
        private let lock = NSLock()
        private var _isDialogOpen = true

        func closeDialog() { lock.withLock { _isDialogOpen = false } }
        private var isDialogOpen: Bool { lock.withLock { _isDialogOpen } }

        /// As on the Mac, the answer comes from another thread a moment later.
        func findWindow(at place: CGPoint, _ answer: @escaping @Sendable (Int) -> Void) {
            let window = isDialogOpen ? Self.dialog : Self.desktop
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.002) { answer(window) }
        }
        func isWindow(_ number: Int, at place: CGPoint) -> Bool { number == Self.desktop || isDialogOpen }
    }

    private let space = KeyCodeMap.macKeySpace, control: UInt16 = 0x3B, command: UInt16 = 0x37, r: UInt16 = 0x0F
    private let posted = Posted()
    private let windows = Windows()

    private func makeInjector(settings: [String: Any] = [:]) -> InputInjector {
        InputInjector(hotKeySettings: { settings }, windows: windows, post: { [posted] in posted.add($0) })
    }

    private func click(_ injector: InputInjector) {
        injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
    }

    /// Returns the mouse events so far, once the injector has done everything it was told.
    private func mouseEvents(_ injector: InputInjector) -> [CGEventType] {
        let before = posted.events.filter { $0.key == r }.count
        injector.handle(.keyDown(macKeyCode: r))
        injector.handle(.keyUp(macKeyCode: r))
        let limit = ProcessInfo.processInfo.systemUptime + 2
        while posted.events.filter({ $0.key == r }).count < before + 2, ProcessInfo.processInfo.systemUptime < limit { Thread.sleep(forTimeInterval: 0.002) }
        return posted.events.compactMap(\.mouse)
    }

    /// Returns once everything the injector was told before has been done.
    private func finish(_ injector: InputInjector) -> [Event] {
        injector.releaseAllAndReset()
        return posted.events
    }

    func testSwitchingBetweenKoreanAndEnglishPressesTheMacsOwnShortcut() {
        let injector = makeInjector()
        injector.handle(.systemShortcut(.switchInputSource))
        XCTAssertEqual(finish(injector), [
            Event(control, .maskControl), Event(space, .maskControl), Event(space, .maskControl), Event(control)
        ])
    }

    /// The keys of a word typed right after 한/영 often arrive together with it.
    func testWhatFollowsWaitsUntilTheShortcutHasBeenPressed() {
        let injector = makeInjector()
        injector.handle(.systemShortcut(.switchInputSource))
        injector.handle(.keyDown(macKeyCode: r))
        injector.handle(.keyUp(macKeyCode: r))
        injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
        XCTAssertEqual(finish(injector), [
            Event(control, .maskControl), Event(space, .maskControl), Event(space, .maskControl), Event(control),
            Event(r), Event(r), Event(.leftMouseDown), Event(.leftMouseUp)
        ])
    }

    /// Some apps open a double-clicked file when the button comes up the second time.
    func testBothHalvesOfAClickSayHowManyClicksItIs() {
        let injector = makeInjector()
        for count: UInt8 in 1...2 {
            injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: count))
            injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
        }
        XCTAssertEqual(finish(injector), [
            Event(.leftMouseDown), Event(.leftMouseUp), Event(.leftMouseDown, clickCount: 2), Event(.leftMouseUp, clickCount: 2)
        ])
    }

    /// macOS 26 switches the input source back when the key and ⌃ are let go at the same moment.
    /// It looks once per frame whether the button is down. A finger's tap brings both halves of a click at once, and so
    /// does the end of a stall.
    func testAGameSeesEveryClickThatArrivesAtOnce() {
        let injector = makeInjector()
        for _ in 1...3 {
            injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
            injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
        }
        XCTAssertEqual(finish(injector).map(\.mouse), [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        for (change, next) in zip(posted.times, posted.times.dropFirst()) {
            XCTAssertGreaterThan(next - change, 1.0 / 60, "버튼이 눌리거나 떼진 채로 한 프레임은 있어야 합니다.")
        }
    }

    func testAClickOfAHandIsNotSlowedDown() {
        let injector = makeInjector()
        let waited = (1...5).map { _ -> TimeInterval in
            injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
            Thread.sleep(forTimeInterval: 0.05)
            let releasedAt = ProcessInfo.processInfo.systemUptime
            injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
            _ = finish(injector)
            return posted.times.last! - releasedAt
        }
        XCTAssertLessThan(waited.min()!, 0.01)
    }

    /// The iPad still shows the window, so the person clicks again.
    func testAnotherClickOnAClosedWindowDoesNotReachWhatIsBehindIt() {
        let injector = makeInjector()
        click(injector)
        XCTAssertEqual(mouseEvents(injector), [.leftMouseDown, .leftMouseUp])
        windows.closeDialog()
        injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        injector.handle(.mouseMove(x: 0.5, y: 0.5, seq: 1))
        injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
        XCTAssertEqual(mouseEvents(injector), [.leftMouseDown, .leftMouseUp, .mouseMoved], "누름을 무시했으면 끌기도 뗌도 없어야 합니다.")

        Thread.sleep(forTimeInterval: 0.35)
        click(injector)
        XCTAssertEqual(mouseEvents(injector).suffix(2), [.leftMouseDown, .leftMouseUp], "창이 닫힌 것을 본 뒤의 클릭은 들어가야 합니다.")
    }

    /// After a stall both clicks arrive at once, and the app needs a moment to close its window after the first one.
    func testTheSecondOfTwoClicksThatArriveAtOnceIsIgnoredToo() {
        let injector = InputInjector(hotKeySettings: { [:] }, windows: windows, post: { [posted, windows] event in
            posted.add(event)
            if event.type == .leftMouseUp { DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { windows.closeDialog() } }
        })
        click(injector)
        click(injector)
        XCTAssertEqual(mouseEvents(injector), [.leftMouseDown, .leftMouseUp])
    }

    /// The connection broke off between the press and the release.
    func testNoButtonStaysDownAfterAnIgnoredPress() {
        let injector = makeInjector()
        click(injector)
        _ = mouseEvents(injector)
        windows.closeDialog()
        injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        _ = finish(injector)
        click(injector)
        XCTAssertEqual(mouseEvents(injector), [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
    }

    func testALongWayGivesThePersonMoreTimeToSeeTheClosedWindow() {
        let injector = makeInjector()
        injector.roundTripMeasured(0.6)
        click(injector)
        _ = mouseEvents(injector)
        windows.closeDialog()
        Thread.sleep(forTimeInterval: 0.45)
        click(injector)
        XCTAssertEqual(mouseEvents(injector), [.leftMouseDown, .leftMouseUp])
    }

    func testClicksInAWindowThatStaysAllCount() {
        let injector = makeInjector()
        for _ in 1...10 { click(injector) }
        XCTAssertEqual(mouseEvents(injector).count, 20)
    }

    func testTheKeyAndTheModifierAreNotLetGoAtTheSameMoment() {
        let start = ProcessInfo.processInfo.systemUptime
        let injector = makeInjector()
        injector.handle(.systemShortcut(.switchInputSource))
        _ = finish(injector)
        XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime - start, 0.035)
    }

    func testAnotherDesktopIsReachedByGestureAndByKeyboard() {
        let injector = makeInjector()
        let left = KeyCodeMap.macKeyLeftArrow
        injector.handle(.systemShortcut(.spaceLeft))
        XCTAssertEqual(finish(injector).dropFirst().first, Event(left, [.maskControl, .maskSecondaryFn, .maskNumericPad]))

        injector.handle(.keyDown(macKeyCode: left, modifiers: .control))
        injector.handle(.keyUp(macKeyCode: left))
        XCTAssertEqual(finish(injector).suffix(2), [Event(left, [.maskControl, .maskSecondaryFn, .maskNumericPad]), Event(left)])
    }

    /// macOS keeps the modifiers of the latest event. One that is left over would make a ⌘-click of the next click.
    func testNoModifierIsLeftOverWhicheverKeyComesUpFirst() {
        let c = KeyCodeMap.macKeyC
        for order in [[c, command], [command, c]] {
            let injector = makeInjector()
            injector.handle(.keyDown(macKeyCode: command, modifiers: .command))
            injector.handle(.keyDown(macKeyCode: c, modifiers: .command))
            order.forEach { injector.handle(.keyUp(macKeyCode: $0)) }
            let events = finish(injector).suffix(4)
            XCTAssertEqual(events.prefix(2), [Event(command, .maskCommand), Event(c, .maskCommand)])
            XCTAssertEqual(events.last, Event(order[1]))
        }
    }

    func testAModifierCountsForItsOwnPress() {
        let injector = makeInjector()
        injector.handle(.keyDown(macKeyCode: command))
        XCTAssertEqual(finish(injector), [Event(command, .maskCommand), Event(command)])
    }

    func testLettingGoOfEverythingLeavesNoModifierOver() {
        let injector = makeInjector()
        injector.handle(.keyDown(macKeyCode: command, modifiers: .command))
        injector.handle(.keyDown(macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: .command))
        XCTAssertEqual(finish(injector).suffix(2), [Event(command), Event(KeyCodeMap.macKeyLeftArrow)])
    }

    func testClicksAndScrollingCarryTheModifiersThatAreHeld() {
        let injector = makeInjector()
        func clickAndScroll() {
            injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
            injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
            injector.handle(.scroll(dx: 0, dy: 5, isPrecise: true, x: -1, y: -1))
        }
        injector.handle(.keyDown(macKeyCode: command, modifiers: .command))
        clickAndScroll()
        injector.handle(.keyUp(macKeyCode: command))
        clickAndScroll()
        XCTAssertEqual(finish(injector), [
            Event(command, .maskCommand),
            Event(.leftMouseDown, .maskCommand), Event(.leftMouseUp, .maskCommand), Event(.scrollWheel, clickCount: 0, .maskCommand),
            Event(command),
            Event(.leftMouseDown), Event(.leftMouseUp), Event(.scrollWheel, clickCount: 0)
        ])
    }

    /// Keys are let go when the iPad has not been heard of for 0.3 s. If ⌘ is still held after that, it counts again. A
    /// letter would appear a second time.
    func testAModifierIsHeldAgainAfterAPauseButALetterIsNot() {
        let injector = makeInjector()
        injector.handle(.keyDown(macKeyCode: command, modifiers: .command))
        injector.handle(.keyDown(macKeyCode: r, modifiers: .command))
        Thread.sleep(forTimeInterval: 0.4)
        injector.handle(.keyHoldKeepAlive(macKeyCode: command))
        injector.handle(.keyHoldKeepAlive(macKeyCode: r))
        injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        let events = finish(injector)
        XCTAssertEqual(events.filter { $0.key == r }.count, 2, "한 번 눌렀다 뗀 것")
        XCTAssertEqual(events.suffix(4), [Event(command, .maskCommand), Event(.leftMouseDown, .maskCommand), Event(.leftMouseUp), Event(command)])
    }

    /// Otherwise the text of the on-screen keyboard could turn into a shortcut.
    func testTextIsTypedWithoutModifiers() {
        let injector = makeInjector()
        injector.handle(.unicodeText("가"))
        XCTAssertEqual(finish(injector), [Event(0), Event(0)])
    }

    func testAnImpossiblyLongMovementOnlyMovesThePointer() {
        let injector = makeInjector()
        injector.handle(.mouseMoveDelta(dx: .greatestFiniteMagnitude, dy: -.greatestFiniteMagnitude, seq: 1))
        XCTAssertEqual(finish(injector), [Event(.mouseMoved, clickCount: 0)])
    }

    func testAShortcutThatIsTurnedOffPressesNothing() {
        let off: [String: Any] = ["enabled": false]
        let injector = makeInjector(settings: ["60": off, "61": off])
        injector.handle(.systemShortcut(.switchInputSource))
        XCTAssertEqual(finish(injector), [])
    }
}
