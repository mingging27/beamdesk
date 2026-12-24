import Foundation

/// A keyboard shortcut of the Mac, such as the one that switches between Korean and English.
public struct SystemHotKey: Equatable, Sendable {
    public struct Stroke: Equatable, Sendable {
        public let macKeyCode: UInt16
        public let modifiers: BeamModifiers
        public let isDown: Bool
    }

    public let macKeyCode: UInt16
    public let modifiers: BeamModifiers

    public init(macKeyCode: UInt16, modifiers: BeamModifiers) {
        self.macKeyCode = macKeyCode
        self.modifiers = modifiers
    }

    /// The shortcut as it is set in System Settings > Keyboard > Keyboard Shortcuts, or `nil` when it is turned off there.
    /// `settings` is `AppleSymbolicHotKeys` of `com.apple.symbolichotkeys`. Shortcuts that nobody changed are missing from it.
    public static func find(for action: SystemShortcutAction, in settings: [String: Any]) -> SystemHotKey? {
        for (id, standard) in candidates(for: action) {
            guard let entry = settings[String(id)] as? [String: Any] else { return standard }
            guard entry["enabled"] as? Bool ?? true else { continue }
            guard let parameters = (entry["value"] as? [String: Any])?["parameters"] as? [Int] else { return standard }
            // The parameters are a character, the key and the modifiers.
            guard parameters.count >= 3, let key = UInt16(exactly: parameters[1]), key != noKey else { continue }
            return SystemHotKey(macKeyCode: key, modifiers: modifiers(ofMask: parameters[2]))
        }
        return nil
    }

    /// The key events in the order in which fingers would make them. The last one has no modifiers: macOS keeps those of
    /// the latest event, and a leftover ⌃ would turn the next click into a right click.
    public var strokes: [Stroke] {
        let modifierKeys = Self.modifierKeys.filter { modifiers.contains($0.modifier) }
        var held: BeamModifiers = []
        var strokes: [Stroke] = []
        for key in modifierKeys {
            held.insert(key.modifier)
            strokes.append(Stroke(macKeyCode: key.macKeyCode, modifiers: held, isDown: true))
        }
        strokes.append(Stroke(macKeyCode: macKeyCode, modifiers: modifiers, isDown: true))
        strokes.append(Stroke(macKeyCode: macKeyCode, modifiers: held, isDown: false))
        for key in modifierKeys.reversed() {
            held.remove(key.modifier)
            strokes.append(Stroke(macKeyCode: key.macKeyCode, modifiers: held, isDown: false))
        }
        return strokes
    }

    private static let noKey: UInt16 = 0xFFFF

    private static let modifierKeys: [(modifier: BeamModifiers, macKeyCode: UInt16)] = [
        (.control, 0x3B), (.option, 0x3A), (.shift, 0x38), (.command, 0x37)
    ]

    /// The numbers under which macOS stores the shortcuts, and what they are set to on a new Mac, best choice first.
    private static func candidates(for action: SystemShortcutAction) -> [(id: Int, standard: SystemHotKey)] {
        switch action {
        case .missionControl: return [(32, SystemHotKey(macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: [.control, .function]))]
        case .spaceLeft: return [(79, SystemHotKey(macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: [.control, .function]))]
        case .spaceRight: return [(81, SystemHotKey(macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: [.control, .function]))]
        case .spotlight: return [(64, SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .command))]
        case .switchInputSource: return [
            (60, SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: .control)), // "Select the previous input source"
            (61, SystemHotKey(macKeyCode: KeyCodeMap.macKeySpace, modifiers: [.control, .option])) // "Select next source in Input menu"
        ]
        }
    }

    /// The mask uses the bits of `NSEvent.ModifierFlags`.
    private static func modifiers(ofMask mask: Int) -> BeamModifiers {
        let bits: [(bit: Int, modifier: BeamModifiers)] = [(17, .shift), (18, .control), (19, .option), (20, .command), (23, .function)]
        return bits.reduce(into: []) { if mask & (1 << $1.bit) != 0 { $0.insert($1.modifier) } }
    }
}
