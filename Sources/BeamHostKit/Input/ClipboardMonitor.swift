import Foundation
import BeamCore

/// Echo-free bidirectional macOS clipboard monitor (`NSPasteboard.general`).
@MainActor
public final class ClipboardMonitor {
    private let localOriginID: String
    private let pasteboard: any PasteboardAccess
    private var timer: Timer?
    private var lastChangeCount: Int
    private var lastSyncedHash: String = ""
    private var onLocalChange: ((String) -> Void)?

    public convenience init(localOriginID: String) {
        self.init(localOriginID: localOriginID, pasteboard: SystemPasteboard())
    }

    init(localOriginID: String, pasteboard: any PasteboardAccess) {
        self.localOriginID = localOriginID
        self.pasteboard = pasteboard
        self.lastChangeCount = pasteboard.changeCount
        if let text = pasteboard.text {
            self.lastSyncedHash = ClipboardSyncHelper.contentHash(text)
        }
    }

    public func start(onLocalChange: @escaping (String) -> Void) {
        self.onLocalChange = onLocalChange
        self.lastChangeCount = pasteboard.changeCount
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
        guard originID != localOriginID, text != pasteboard.text else { return }
        lastSyncedHash = ClipboardSyncHelper.contentHash(text)
        _ = pasteboard.replaceContents(with: [PasteboardItem(text: text)])
        lastChangeCount = pasteboard.changeCount
    }

    func pollPasteboard() {
        guard pasteboard.changeCount != lastChangeCount else { return }
        let types = pasteboard.types
        // Apps empty the clipboard before they fill it, and filling does not count as another change.
        guard !types.isEmpty else { return }
        lastChangeCount = pasteboard.changeCount

        // Exclude password-manager concealed, transient, and auto-generated pasteboard items from Mac -> iPad clipboard sync.
        guard !ClipboardPrivacyFilter.shouldExcludeFromSync(pasteboardTypeIdentifiers: types) else { return }

        guard let text = pasteboard.text, !text.isEmpty else { return }
        // Guard against excessively large clipboard blobs stalling the control channel (cap at 512 KB)
        guard text.utf8.count <= 512 * 1024 else { return }

        let hash = ClipboardSyncHelper.contentHash(text)
        guard hash != lastSyncedHash else { return }
        lastSyncedHash = hash
        onLocalChange?(text)
    }
}
