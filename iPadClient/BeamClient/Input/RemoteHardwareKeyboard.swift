import UIKit
import BeamCore

/// External hardware keyboard handling for `RemoteInputSurfaceView`:
/// - Caps Lock, the 한/영 key and a lone tap on the right ⌘ switch the Mac between Korean and English
/// - Coding shortcut priority (`UIKeyCommand.wantsPriorityOverSystemBehavior`)
/// - `pressesBegan` / `pressesEnded` / `pressesCancelled` with held-key deduplication
/// - 0.1s `.common` RunLoop `keyHoldKeepAlive` heartbeats for Mac-side key repeat
extension RemoteInputSurfaceView {
    internal func buildCodingKeyCommands() -> [UIKeyCommand] {
        var commands: [UIKeyCommand] = []
        for (idx, spec) in CodingShortcutCatalog.all.enumerated() {
            let input: String
            switch spec.uiKeyInput {
            case "UIKeyInputLeftArrow": input = UIKeyCommand.inputLeftArrow
            case "UIKeyInputRightArrow": input = UIKeyCommand.inputRightArrow
            case "UIKeyInputUpArrow": input = UIKeyCommand.inputUpArrow
            case "UIKeyInputDownArrow": input = UIKeyCommand.inputDownArrow
            case "UIKeyInputEscape": input = UIKeyCommand.inputEscape
            default: input = spec.uiKeyInput
            }

            let cmd = UIKeyCommand(
                title: spec.label,
                image: nil,
                action: #selector(handleCodingKeyCommand(_:)),
                input: input,
                modifierFlags: uiModifierFlags(from: spec.modifiers),
                propertyList: idx
            )
            cmd.wantsPriorityOverSystemBehavior = true
            cmd.discoverabilityTitle = spec.label
            commands.append(cmd)
        }
        return commands
    }

    @objc internal func handleCodingKeyCommand(_ command: UIKeyCommand) {
        guard let idx = command.propertyList as? Int,
              idx >= 0 && idx < CodingShortcutCatalog.all.count else {
            return
        }
        let spec = CodingShortcutCatalog.all[idx]
        let now = ProcessInfo.processInfo.systemUptime
        let combinedMods = KeyboardShortcutDeduplicator.normalizedModifiers(spec.modifiers.union(stickyModifiers))

        // Deduplicate strictly against currently held keys so repeat UIKeyCommands and Caps Lock never duplicate shortcuts.
        guard shortcutDeduplicator.onUIKeyCommand(macKeyCode: spec.macKeyCode, modifiers: combinedMods) else {
            return
        }

        if let sysAction = spec.systemShortcutFallback {
            session?.sendInput(.systemShortcut(sysAction), occurredAt: now)
            _ = shortcutDeduplicator.finishCommandDispatchTurn()
        } else {
            session?.sendInput(.keyDown(macKeyCode: spec.macKeyCode, modifiers: combinedMods.rawValue), occurredAt: now)
            // If `pressesBegan` does not claim this press within the current turn (OS-only UIKeyCommand),
            // emit matching `.keyUp` on the next runloop turn so subsequent presses work cleanly.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for released in self.shortcutDeduplicator.finishCommandDispatchTurn() {
                    self.session?.sendInput(.keyUp(macKeyCode: released.macKeyCode, modifiers: released.modifiers.rawValue))
                }
            }
        }
        if !stickyModifiers.isEmpty {
            stickyModifiers = []
            onModifiersConsumed?()
        }
    }

    internal func handleHardwarePressesBegan(_ presses: Set<UIPress>, eventTimestamp: TimeInterval?) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let hidUsage = Int(key.keyCode.rawValue)
            if KeyCodeMap.switchesInputSource(hidUsage: hidUsage) {
                session?.sendInput(.systemShortcut(.switchInputSource), occurredAt: eventTimestamp)
                handled = true
            } else if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: hidUsage) {
                languageKeyTap.keyDown(macCode, at: press.timestamp)
                let mods = KeyboardShortcutDeduplicator.normalizedModifiers(mapModifiers(key.modifierFlags).union(stickyModifiers))
                if shortcutDeduplicator.onPressesBegan(macKeyCode: macCode, modifiers: mods) {
                    session?.sendInput(.keyDown(macKeyCode: macCode, modifiers: mods.rawValue), occurredAt: eventTimestamp)
                }
                ensureKeyKeepAliveTimerRunning()
                handled = true
            }
        }
        return handled
    }

    internal func handleHardwarePressRelease(_ presses: Set<UIPress>) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let hidUsage = Int(key.keyCode.rawValue)
            if KeyCodeMap.switchesInputSource(hidUsage: hidUsage) {
                handled = true
            } else if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: hidUsage) {
                if let mods = shortcutDeduplicator.onPressesEndedOrCancelled(macKeyCode: macCode) {
                    session?.sendInput(.keyUp(macKeyCode: macCode, modifiers: mods.rawValue))
                }
                if languageKeyTap.keyUp(macCode, at: press.timestamp) {
                    session?.sendInput(.systemShortcut(.switchInputSource))
                }
                if !stickyModifiers.isEmpty {
                    stickyModifiers = []
                    onModifiersConsumed?()
                }
                handled = true
            }
        }
        if shortcutDeduplicator.heldKeys.isEmpty {
            keyKeepAliveTimer?.invalidate()
            keyKeepAliveTimer = nil
        }
        return handled
    }

    /// Sends 0.1s `keyHoldKeepAlive` heartbeats on `.common` RunLoop mode so scrolling/tracking never stalls Mac-side key repeat.
    private func ensureKeyKeepAliveTimerRunning() {
        guard keyKeepAliveTimer == nil else { return }
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            // The timer runs on the main run loop, so this closure is already on the main actor.
            MainActor.assumeIsolated { self?.sendKeyHoldKeepAlives() }
        }
        RunLoop.main.add(timer, forMode: .common)
        keyKeepAliveTimer = timer
    }

    private func sendKeyHoldKeepAlives() {
        let held = shortcutDeduplicator.heldKeys
        if held.isEmpty {
            keyKeepAliveTimer?.invalidate()
            keyKeepAliveTimer = nil
            return
        }
        for (code, mods) in held {
            session?.sendInput(.keyHoldKeepAlive(macKeyCode: code, modifiers: mods.rawValue))
        }
    }

    internal func mapModifiers(_ flags: UIKeyModifierFlags) -> BeamModifiers {
        var mods: BeamModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.alternate) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.alphaShift) { mods.insert(.capsLock) }
        return mods
    }

    internal func uiModifierFlags(from mods: BeamModifiers) -> UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if mods.contains(.shift) { flags.insert(.shift) }
        if mods.contains(.control) { flags.insert(.control) }
        if mods.contains(.option) { flags.insert(.alternate) }
        if mods.contains(.command) { flags.insert(.command) }
        if mods.contains(.capsLock) { flags.insert(.alphaShift) }
        return flags
    }
}
