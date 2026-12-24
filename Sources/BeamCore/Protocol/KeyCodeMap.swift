import Foundation

/// Platform-independent modifier bitmask shared between iPadOS client and macOS host.
public struct BeamModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift    = BeamModifiers(rawValue: 1 << 0)
    public static let control  = BeamModifiers(rawValue: 1 << 1)
    public static let option   = BeamModifiers(rawValue: 1 << 2)
    public static let command  = BeamModifiers(rawValue: 1 << 3)
    public static let capsLock = BeamModifiers(rawValue: 1 << 4)
    public static let function = BeamModifiers(rawValue: 1 << 5)
}

/// Maps USB HID Usage Page 0x07 key codes (used by iPadOS `UIKeyboardHIDUsage.rawValue`)
/// to macOS Carbon/CGEvent virtual key codes (`CGKeyCode`).
public enum KeyCodeMap {
    public static let macKeyReturn: UInt16 = 0x24
    public static let macKeyTab: UInt16 = 0x30
    public static let macKeySpace: UInt16 = 0x31
    public static let macKeyDelete: UInt16 = 0x33
    public static let macKeyEscape: UInt16 = 0x35
    public static let macKeyForwardDelete: UInt16 = 0x75
    public static let macKeyLeftArrow: UInt16 = 0x7B
    public static let macKeyRightArrow: UInt16 = 0x7C
    public static let macKeyDownArrow: UInt16 = 0x7D
    public static let macKeyUpArrow: UInt16 = 0x7E
    public static let macKeyC: UInt16 = 0x08
    public static let macKeyV: UInt16 = 0x09
    public static let macKeyZ: UInt16 = 0x06
    public static let macKeyW: UInt16 = 0x0D
    public static let macKeyP: UInt16 = 0x23
    public static let macKeyS: UInt16 = 0x01
    public static let macKeyF: UInt16 = 0x03
    public static let macKeyD: UInt16 = 0x02
    public static let macKeyB: UInt16 = 0x0B
    public static let macKeySlash: UInt16 = 0x2C
    public static let macKeyGrave: UInt16 = 0x32
    public static let macKeyRightCommand: UInt16 = 0x36

    /// macOS virtual key codes for pure modifier keys (tracked & released, never auto-repeated).
    public static let modifierKeyCodes: Set<UInt16> = [
        0x36, // Right Command
        0x37, // Left Command
        0x38, // Left Shift
        0x39, // Caps Lock
        0x3A, // Left Option
        0x3B, // Left Control
        0x3C, // Right Shift
        0x3D, // Right Option
        0x3E  // Right Control
    ]

    public static func isArrowKey(_ macKeyCode: UInt16) -> Bool {
        (macKeyLeftArrow...macKeyUpArrow).contains(macKeyCode)
    }

    /// The arrows, F1 to F20 and the keys around them, such as Home. A Mac keyboard reports them as if fn were held, and
    /// macOS only recognises its own shortcuts, such as ⌃← for the desktop on the left, with that.
    public static func isFunctionKey(_ macKeyCode: UInt16) -> Bool {
        isArrowKey(macKeyCode) || functionKeyCodes.contains(macKeyCode)
    }

    private static let functionKeyCodes: Set<UInt16> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, // F1 to F10
        0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A, // F11 to F20
        0x72, 0x73, 0x74, macKeyForwardDelete, 0x77, 0x79 // Help, Home, Page Up, Forward Delete, End, Page Down
    ]

    /// Converts USB HID usage code (`UIKeyboardHIDUsage.rawValue`) -> macOS `CGKeyCode`.
    public static func macKeyCode(fromHIDUsage hid: Int) -> UInt16? {
        hidToMac[hid]
    }

    /// Caps Lock, as on a Mac that is set up for Korean, and the 한/영 key (LANG1). They have no Mac key code here, because
    /// macOS ignores both when an app presses them.
    public static func switchesInputSource(hidUsage: Int) -> Bool {
        hidUsage == 0x39 || hidUsage == 0x90
    }

    /// Converts a lowercase single ASCII character (from soft keyboard + sticky modifiers) -> macOS `CGKeyCode`.
    public static func macKeyCode(fromASCII char: String) -> UInt16? {
        asciiToMac[char.lowercased()]
    }

    private static let asciiToMac: [String: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
        "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
        "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15,
        "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C,
        "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23,
        "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, ",": 0x2B, "/": 0x2C,
        "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32, " ": 0x31
    ]

    /// Lookup table: USB HID Keyboard/Keypad Page (0x07) -> macOS virtual key code.
    private static let hidToMac: [Int: UInt16] = [
        // Letters A-Z (HID 0x04 ... 0x1D)
        0x04: 0x00, // A
        0x05: 0x0B, // B
        0x06: 0x08, // C
        0x07: 0x02, // D
        0x08: 0x0E, // E
        0x09: 0x03, // F
        0x0A: 0x05, // G
        0x0B: 0x04, // H
        0x0C: 0x22, // I
        0x0D: 0x26, // J
        0x0E: 0x28, // K
        0x0F: 0x25, // L
        0x10: 0x2E, // M
        0x11: 0x2D, // N
        0x12: 0x1F, // O
        0x13: 0x23, // P
        0x14: 0x0C, // Q
        0x15: 0x0F, // R
        0x16: 0x01, // S
        0x17: 0x11, // T
        0x18: 0x20, // U
        0x19: 0x09, // V
        0x1A: 0x0D, // W
        0x1B: 0x07, // X
        0x1C: 0x10, // Y
        0x1D: 0x06, // Z

        // Digits 1-0 (HID 0x1E ... 0x27)
        0x1E: 0x12, // 1
        0x1F: 0x13, // 2
        0x20: 0x14, // 3
        0x21: 0x15, // 4
        0x22: 0x17, // 5
        0x23: 0x16, // 6
        0x24: 0x1A, // 7
        0x25: 0x1C, // 8
        0x26: 0x19, // 9
        0x27: 0x1D, // 0

        // Control / Whitespace / Punctuation
        0x28: 0x24, // Return
        0x29: 0x35, // Escape
        0x2A: 0x33, // Backspace / Delete
        0x2B: 0x30, // Tab
        0x2C: 0x31, // Space
        0x2D: 0x1B, // -
        0x2E: 0x18, // =
        0x2F: 0x21, // [
        0x30: 0x1E, // ]
        0x31: 0x2A, // \
        0x33: 0x29, // ;
        0x34: 0x27, // '
        0x35: 0x32, // `
        0x36: 0x2B, // ,
        0x37: 0x2F, // .
        0x38: 0x2C, // /

        // Function keys F1-F12
        0x3A: 0x7A, // F1
        0x3B: 0x78, // F2
        0x3C: 0x63, // F3
        0x3D: 0x76, // F4
        0x3E: 0x60, // F5
        0x3F: 0x61, // F6
        0x40: 0x62, // F7
        0x41: 0x64, // F8
        0x42: 0x65, // F9
        0x43: 0x6D, // F10
        0x44: 0x67, // F11
        0x45: 0x6F, // F12

        // Navigation
        0x4A: 0x73, // Home
        0x4B: 0x74, // Page Up
        0x4C: 0x75, // Forward Delete
        0x4D: 0x77, // End
        0x4E: 0x79, // Page Down
        0x4F: 0x7C, // Right Arrow
        0x50: 0x7B, // Left Arrow
        0x51: 0x7D, // Down Arrow
        0x52: 0x7E, // Up Arrow

        // Modifiers
        0xE0: 0x3B, // Left Control
        0xE1: 0x38, // Left Shift
        0xE2: 0x3A, // Left Option/Alt
        0xE3: 0x37, // Left Command/GUI
        0xE4: 0x3E, // Right Control
        0xE5: 0x3C, // Right Shift
        0xE6: 0x3D, // Right Option/Alt
        0xE7: macKeyRightCommand,

        0x91: 0x66 // LANG2 (한자)
    ]
}
