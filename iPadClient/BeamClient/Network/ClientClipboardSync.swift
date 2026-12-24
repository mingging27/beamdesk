import Foundation
import UIKit
import BeamCore

/// Echo-free iPad clipboard synchronization helper.
/// iPad -> Mac clipboard is ONLY transmitted on explicit user button press (`pushLocalClipboard`).
@MainActor
public final class ClientClipboardSync {
    private var lastClipboardHash: String = ""

    public init() {}

    public func reset() {
        lastClipboardHash = ""
    }

    /// Reads the local pasteboard and sends it to the authenticated Mac host.
    /// Returns a brief user-facing notice on success, or `nil` if skipped.
    public func pushLocalClipboard(
        isConnected: Bool,
        clientDeviceID: String,
        secureSession: ClientSecureSessionController
    ) -> String? {
        guard isConnected, secureSession.isAuthenticated else { return nil }
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return nil }
        guard secureSession.sendClipboardUpdate(text: text, originID: clientDeviceID) else { return nil }
        lastClipboardHash = ClipboardSyncHelper.contentHash(text)
        return "iPad 클립보드 → 맥북 전송됨"
    }

    /// Applies clipboard text received from Mac without echoing it back.
    /// Returns a brief user-facing notice when updated, or `nil` if ignored.
    public func applyRemoteClipboard(
        text: String,
        originID: String,
        localDeviceID: String,
        autoSyncEnabled: Bool
    ) -> String? {
        guard autoSyncEnabled, originID != localDeviceID else { return nil }
        let hash = ClipboardSyncHelper.contentHash(text)
        guard hash != lastClipboardHash else { return nil }
        lastClipboardHash = hash
        UIPasteboard.general.string = text
        return "맥북 클립보드 동기화됨"
    }
}
