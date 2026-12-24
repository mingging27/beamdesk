import XCTest
@testable import BeamCore

/// Pressing the Mac's own shortcuts, as they are set in System Settings.
final class SystemHotKeyTests: XCTestCase {
    private func entry(enabled: Bool = true, _ parameters: Int...) -> [String: Any] {
        ["enabled": enabled, "value": ["type": "standard", "parameters": parameters] as [String: Any]]
    }

    func testAMacWhereNobodyChangedAnythingUsesTheStandardShortcuts() {
        XCTAssertEqual(SystemHotKey.find(for: .switchInputSource, in: [:]), SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .control))
        XCTAssertEqual(SystemHotKey.find(for: .spotlight, in: [:]), SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .command))
        XCTAssertEqual(SystemHotKey.find(for: .missionControl, in: [:]), SystemHotKey(macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: [.control, .function]))
        XCTAssertEqual(SystemHotKey.find(for: .spaceLeft, in: [:]), SystemHotKey(macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: [.control, .function]))
        XCTAssertEqual(SystemHotKey.find(for: .spaceRight, in: [:]), SystemHotKey(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: [.control, .function]))
    }

    func testAChangedShortcutIsUsedAsItIsSet() {
        // F18, a common choice for 한/영, and Spotlight and 한/영 swapped as on older Macs
        XCTAssertEqual(SystemHotKey.find(for: .switchInputSource, in: ["60": entry(65_535, 79, 8_388_608)]), SystemHotKey(macKeyCode: 79, modifiers: .function))
        let swapped = ["60": entry(32, 49, 1_048_576), "64": entry(32, 49, 262_144)]
        XCTAssertEqual(SystemHotKey.find(for: .switchInputSource, in: swapped), SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .command))
        XCTAssertEqual(SystemHotKey.find(for: .spotlight, in: swapped), SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .control))
    }

    func testWithoutThePreviousSourceShortcutTheNextSourceOneIsPressed() {
        // People who write code often turn ⌃Space off, because VS Code uses it too.
        let previousIsOff = ["60": entry(enabled: false, 32, 49, 262_144)]
        XCTAssertEqual(SystemHotKey.find(for: .switchInputSource, in: previousIsOff), SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: [.control, .option]))
        XCTAssertNil(SystemHotKey.find(for: .switchInputSource, in: previousIsOff.merging(["61": entry(enabled: false, 32, 49, 786_432)]) { $1 }))
    }

    func testAnEntryThatOnlySaysOnMeansTheStandardShortcut() {
        XCTAssertEqual(SystemHotKey.find(for: .switchInputSource, in: ["60": ["enabled": true]]), SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .control))
        XCTAssertNil(SystemHotKey.find(for: .missionControl, in: ["32": ["enabled": false]]))
    }

    func testAShortcutWithoutAKeyCannotBePressed() {
        XCTAssertNil(SystemHotKey.find(for: .missionControl, in: ["32": entry(65_535, 65_535, 0)]))
    }

    func testTheKeysGoDownAndUpAsUnderFingers() {
        let space = KeyCodeMap.macKeySpace, control: UInt16 = 0x3B, option: UInt16 = 0x3A
        XCTAssertEqual(SystemHotKey(macKeyCode: space, modifiers: [.control, .option]).strokes, [
            .init(macKeyCode: control, modifiers: .control, isDown: true),
            .init(macKeyCode: option, modifiers: [.control, .option], isDown: true),
            .init(macKeyCode: space, modifiers: [.control, .option], isDown: true),
            .init(macKeyCode: space, modifiers: [.control, .option], isDown: false),
            .init(macKeyCode: option, modifiers: .control, isDown: false),
            .init(macKeyCode: control, modifiers: [], isDown: false)
        ])
    }

    /// macOS takes over the modifiers of the last event it got, so a leftover ⌃ would turn the next click into a right click.
    func testNothingStaysPressedAfterwards() {
        let hotKeys = [SystemHotKey(macKeyCode: 79, modifiers: .function), SystemHotKey(macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: [.control, .function]),
                       SystemHotKey(macKeyCode: KeyCodeMap.macKeyReturn, modifiers: [])]
        for hotKey in hotKeys {
            XCTAssertEqual(hotKey.strokes.last?.modifiers, [], "\(hotKey)")
            XCTAssertEqual(hotKey.strokes.last?.isDown, false, "\(hotKey)")
            let held = hotKey.strokes.reduce(into: Set<UInt16>()) { held, stroke in
                if stroke.isDown { held.insert(stroke.macKeyCode) } else { held.remove(stroke.macKeyCode) }
            }
            XCTAssertTrue(held.isEmpty, "\(hotKey)")
        }
    }
}
