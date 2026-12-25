import AppKit
import ApplicationServices

/// The windows on the Mac's screen. Tests have some of their own.
protocol WindowLookup: Sendable {
    /// Tells the number of the window that gets a click at `place`, if there is one.
    func findWindow(at place: CGPoint, _ answer: @escaping @Sendable (Int) -> Void)
    func isWindow(_ number: Int, at place: CGPoint) -> Bool
}

struct SystemWindows: WindowLookup {
    func findWindow(at place: CGPoint, _ answer: @escaping @Sendable (Int) -> Void) {
        Task { @MainActor in
            // AppKit measures from the lower edge of the main display.
            let point = NSPoint(x: place.x, y: CGDisplayBounds(CGMainDisplayID()).height - place.y)
            let window = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
            if window > 0 { answer(window) }
        }
    }

    /// In doubt it is there, so that no click gets lost.
    func isWindow(_ number: Int, at place: CGPoint) -> Bool {
        guard let id = CGWindowID(exactly: number),
              let found = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] else { return true }
        guard let window = found.first, window[kCGWindowIsOnscreen as String] as? Bool == true else { return false }
        guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return true }
        return frame.contains(place)
    }
}
