import ApplicationServices
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// What macOS gets to see when the iPad types and clicks. Nothing here reaches the real keyboard or pointer.
final class InputInjectorTests: XCTestCase {
    private struct Event: Equatable, CustomStringConvertible {
        let key: UInt16?
        let mouse: CGEventType?
        let flags: CGEventFlags

        init(_ key: UInt16, _ flags: CGEventFlags = []) {
            (self.key, mouse, self.flags) = (key, nil, flags)
        }

        init(_ mouse: CGEventType) {
            (key, self.mouse, flags) = (nil, mouse, [])
        }

        init(_ event: CGEvent) {
            switch event.type {
            case .leftMouseDown, .leftMouseUp, .mouseMoved: self.init(event.type)
            default:
                self.init(
                    UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
                    event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, .maskNumericPad])
                )
            }
        }

        var description: String { key.map { "key \($0) flags \(flags.rawValue)" } ?? "mouse \(mouse?.rawValue ?? 0)" }
    }

    private final class Posted: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [Event] = []
        var events: [Event] { lock.withLock { _events } }
        func add(_ event: CGEvent) { lock.withLock { _events.append(Event(event)) } }
    }

    private let space = KeyCodeMap.macKeySpace, control: UInt16 = 0x3B, command: UInt16 = 0x37, r: UInt16 = 0x0F
    private let posted = Posted()

    private func makeInjector(settings: [String: Any] = [:]) -> InputInjector {
        InputInjector(hotKeySettings: { settings }, post: { [posted] in posted.add($0) })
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
        injector.handle(.keyDown(macKeyCode: r, modifiers: 0))
        injector.handle(.keyUp(macKeyCode: r, modifiers: 0))
        injector.handle(.mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 1))
        injector.handle(.mouseUp(button: 0, x: 0.5, y: 0.5))
        XCTAssertEqual(finish(injector), [
            Event(control, .maskControl), Event(space, .maskControl), Event(space, .maskControl), Event(control),
            Event(r), Event(r), Event(.leftMouseDown), Event(.leftMouseUp)
        ])
    }

    /// macOS 26 switches the input source back when the key and ⌃ are let go at the same moment.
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

        injector.handle(.keyDown(macKeyCode: left, modifiers: BeamModifiers.control.rawValue))
        injector.handle(.keyUp(macKeyCode: left, modifiers: BeamModifiers.control.rawValue))
        XCTAssertEqual(finish(injector).suffix(2), [Event(left, [.maskControl, .maskSecondaryFn, .maskNumericPad]), Event(left, .maskControl)])
    }

    func testAShortcutThatIsTurnedOffPressesNothing() {
        let off: [String: Any] = ["enabled": false]
        let injector = makeInjector(settings: ["60": off, "61": off])
        injector.handle(.systemShortcut(.switchInputSource))
        XCTAssertEqual(finish(injector), [])
    }
}
