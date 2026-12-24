import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Tracks macOS privacy permissions required for zero-lag capture and input injection.
@MainActor
public final class PermissionManager: ObservableObject {
    @Published public private(set) var hasScreenRecording: Bool = false
    @Published public private(set) var hasAccessibility: Bool = false

    private var timer: Timer?

    public init() {
        refresh()
    }

    public var allGranted: Bool {
        hasScreenRecording && hasAccessibility
    }

    public func startMonitoring() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    public func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    public func refresh() {
        let sr = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        if hasScreenRecording != sr { hasScreenRecording = sr }
        if hasAccessibility != ax { hasAccessibility = ax }
    }

    public func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openScreenRecordingSettings()
        refresh()
    }

    public func requestAccessibility() {
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options)
        openAccessibilitySettings()
        refresh()
    }

    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
