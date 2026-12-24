public struct CodingShortcutSpec: Equatable, Sendable, Identifiable {
    public enum InterceptDisposition: String, Sendable {
        /// Request `UIKeyCommand.wantsPriorityOverSystemBehavior = true` on iPadOS; also exposed on virtual bar if desired.
        case priorityOverSystem
        /// iPadOS reserves or may intercept at OS/SpringBoard/Stage Manager level; ALSO placed on the virtual special-key bar.
        case osReservedFallbackOnBar
    }

    public let id: String
    public let label: String
    public let uiKeyInput: String
    public let macKeyCode: UInt16
    public let modifiers: BeamModifiers
    public let disposition: InterceptDisposition
    public let systemShortcutFallback: SystemShortcutAction?

    public init(
        id: String,
        label: String,
        uiKeyInput: String,
        macKeyCode: UInt16,
        modifiers: BeamModifiers,
        disposition: InterceptDisposition,
        systemShortcutFallback: SystemShortcutAction? = nil
    ) {
        self.id = id
        self.label = label
        self.uiKeyInput = uiKeyInput
        self.macKeyCode = macKeyCode
        self.modifiers = modifiers
        self.disposition = disposition
        self.systemShortcutFallback = systemShortcutFallback
    }
}

/// Complete catalog of coding shortcuts prioritized over iPadOS defaults and mirrored on the virtual key bar.
public enum CodingShortcutCatalog {
    public static let all: [CodingShortcutSpec] = [
        CodingShortcutSpec(id: "cmd-p", label: "⌘P", uiKeyInput: "p", macKeyCode: KeyCodeMap.macKeyP, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-shift-p", label: "⌘⇧P", uiKeyInput: "p", macKeyCode: KeyCodeMap.macKeyP, modifiers: [.command, .shift], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-s", label: "⌘S", uiKeyInput: "s", macKeyCode: KeyCodeMap.macKeyS, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-w", label: "⌘W", uiKeyInput: "w", macKeyCode: KeyCodeMap.macKeyW, modifiers: .command, disposition: .osReservedFallbackOnBar),
        CodingShortcutSpec(id: "cmd-f", label: "⌘F", uiKeyInput: "f", macKeyCode: KeyCodeMap.macKeyF, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-shift-f", label: "⌘⇧F", uiKeyInput: "f", macKeyCode: KeyCodeMap.macKeyF, modifiers: [.command, .shift], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-slash", label: "⌘/", uiKeyInput: "/", macKeyCode: KeyCodeMap.macKeySlash, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-d", label: "⌘D", uiKeyInput: "d", macKeyCode: KeyCodeMap.macKeyD, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-b", label: "⌘B", uiKeyInput: "b", macKeyCode: KeyCodeMap.macKeyB, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-z", label: "⌘Z", uiKeyInput: "z", macKeyCode: KeyCodeMap.macKeyZ, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-shift-z", label: "⌘⇧Z", uiKeyInput: "z", macKeyCode: KeyCodeMap.macKeyZ, modifiers: [.command, .shift], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "ctrl-backtick", label: "⌃`", uiKeyInput: "`", macKeyCode: KeyCodeMap.macKeyGrave, modifiers: .control, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-left", label: "⌥←", uiKeyInput: "UIKeyInputLeftArrow", macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-right", label: "⌥→", uiKeyInput: "UIKeyInputRightArrow", macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-up", label: "⌥↑", uiKeyInput: "UIKeyInputUpArrow", macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "opt-down", label: "⌥↓", uiKeyInput: "UIKeyInputDownArrow", macKeyCode: KeyCodeMap.macKeyDownArrow, modifiers: .option, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-left", label: "⌘←", uiKeyInput: "UIKeyInputLeftArrow", macKeyCode: KeyCodeMap.macKeyLeftArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-right", label: "⌘→", uiKeyInput: "UIKeyInputRightArrow", macKeyCode: KeyCodeMap.macKeyRightArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-up", label: "⌘↑", uiKeyInput: "UIKeyInputUpArrow", macKeyCode: KeyCodeMap.macKeyUpArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-down", label: "⌘↓", uiKeyInput: "UIKeyInputDownArrow", macKeyCode: KeyCodeMap.macKeyDownArrow, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "esc", label: "Esc", uiKeyInput: "UIKeyInputEscape", macKeyCode: KeyCodeMap.macKeyEscape, modifiers: [], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "tab", label: "Tab", uiKeyInput: "\t", macKeyCode: KeyCodeMap.macKeyTab, modifiers: [], disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "shift-tab", label: "⇧Tab", uiKeyInput: "\t", macKeyCode: KeyCodeMap.macKeyTab, modifiers: .shift, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "input-switch", label: "한/영", uiKeyInput: " ", macKeyCode: KeyCodeMap.macKeySpace, modifiers: .control, disposition: .osReservedFallbackOnBar, systemShortcutFallback: .switchInputSource),
        CodingShortcutSpec(id: "spotlight", label: "Spotlight", uiKeyInput: " ", macKeyCode: KeyCodeMap.macKeySpace, modifiers: .command, disposition: .osReservedFallbackOnBar, systemShortcutFallback: .spotlight)
    ]

    /// Shortcuts displayed in the leading section of the virtual special-key bar (derived from `all`).
    public static let virtualBarLeading: [CodingShortcutSpec] = selectByIDs([
        "esc", "tab", "shift-tab", "input-switch", "spotlight"
    ])

    /// Core VS Code / coding shortcuts displayed in the middle section of the virtual bar (derived from `all`).
    public static let virtualBarCoding: [CodingShortcutSpec] = selectByIDs([
        "cmd-w", "cmd-p", "cmd-shift-p", "cmd-s", "cmd-f", "cmd-shift-f",
        "cmd-slash", "cmd-d", "cmd-b", "cmd-z", "cmd-shift-z", "ctrl-backtick"
    ])

    /// Word/line navigation and clipboard shortcuts displayed in the trailing section of the virtual bar.
    public static let virtualBarNavigationAndEdit: [CodingShortcutSpec] = selectByIDs([
        "opt-left", "opt-right", "cmd-left", "cmd-right"
    ]) + [
        CodingShortcutSpec(id: "cmd-c", label: "⌘C", uiKeyInput: "c", macKeyCode: KeyCodeMap.macKeyC, modifiers: .command, disposition: .priorityOverSystem),
        CodingShortcutSpec(id: "cmd-v", label: "⌘V", uiKeyInput: "v", macKeyCode: KeyCodeMap.macKeyV, modifiers: .command, disposition: .priorityOverSystem)
    ]

    private static func selectByIDs(_ ids: [String]) -> [CodingShortcutSpec] {
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }
}
