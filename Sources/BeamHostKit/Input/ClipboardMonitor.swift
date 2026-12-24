import Foundation
import AppKit
import BeamCore

/// Echo-free bidirectional macOS clipboard monitor (`NSPasteboard.general`).
@MainActor
public final class ClipboardMonitor {
    private let localOriginID: String
    private var timer: Timer?
    private var lastChangeCount: Int
    private var lastSyncedHash: String = ""
    private var onLocalChange: ((String) -> Void)?

    public init(localOriginID: String) {
        self.localOriginID = localOriginID
        self.lastChangeCount = NSPasteboard.general.changeCount
        if let text = NSPasteboard.general.string(forType: .string) {
            self.lastSyncedHash = ClipboardSyncHelper.contentHash(text)
        }
    }

    public func start(onLocalChange: @escaping (String) -> Void) {
        self.onLocalChange = onLocalChange
        self.lastChangeCount = NSPasteboard.general.changeCount
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollPasteboard()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        onLocalChange = nil
    }

    /// Applies clipboard text received from iPad without echoing it back.
    public func applyRemoteText(_ text: String, originID: String) {
        guard originID != localOriginID else { return }
        let hash = ClipboardSyncHelper.contentHash(text)
        guard hash != lastSyncedHash else { return }

        lastSyncedHash = hash
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastChangeCount = pasteboard.changeCount
    }

    private func pollPasteboard() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount

        // Exclude password-manager concealed, transient, and auto-generated pasteboard items from Mac -> iPad clipboard sync.
        var typeIDs: [String] = (pasteboard.types ?? []).map(\.rawValue)
        if let items = pasteboard.pasteboardItems {
            for item in items {
                typeIDs.append(contentsOf: item.types.map(\.rawValue))
            }
        }
        if ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: typeIDs) {
            return
        }

        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        // Guard against excessively large clipboard blobs stalling the control channel (cap at 512 KB)
        guard text.utf8.count <= 512 * 1024 else { return }

        let hash = ClipboardSyncHelper.contentHash(text)
        guard hash != lastSyncedHash else { return }
        lastSyncedHash = hash
        onLocalChange?(text)
    }
}
