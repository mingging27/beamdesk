import UIKit
import BeamCore

/// External hardware keyboard handling for `RemoteInputSurfaceView`:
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
            if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: Int(key.keyCode.rawValue)) {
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
            if let macCode = KeyCodeMap.macKeyCode(fromHIDUsage: Int(key.keyCode.rawValue)) {
                let fallbackMods = KeyboardShortcutDeduplicator.normalizedModifiers(mapModifiers(key.modifierFlags).union(stickyModifiers))
                if let mods = shortcutDeduplicator.onPressesEndedOrCancelled(macKeyCode: macCode, fallbackModifiers: fallbackMods) {
                    session?.sendInput(.keyUp(macKeyCode: macCode, modifiers: mods.rawValue))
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
            guard let self else { return }
            let held = self.shortcutDeduplicator.heldKeys
            if held.isEmpty {
                self.keyKeepAliveTimer?.invalidate()
                self.keyKeepAliveTimer = nil
                return
            }
            for (code, mods) in held {
                self.session?.sendInput(.keyHoldKeepAlive(macKeyCode: code, modifiers: mods.rawValue))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        keyKeepAliveTimer = timer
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
