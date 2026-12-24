import AppKit
import Foundation

/// One item of the clipboard in all its formats, the richest one first.
struct PasteboardItem: Equatable, Sendable {
    struct Format: Equatable, Sendable {
        let type: String
        let data: Data
    }

    let formats: [Format]
}

extension PasteboardItem {
    init(text: String) {
        self.init(formats: [Format(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))])
    }
}

/// What BeamDesk needs from the Mac's clipboard. Tests use a made-up one, so they never touch the real one.
@MainActor
protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    /// The formats of all items. Unlike the contents, macOS always lets an app see them.
    var types: [String] { get }
    var text: String? { get }
    /// `nil` when macOS would first ask the person at the Mac, because nobody is there.
    func contents() -> [PasteboardItem]?
    /// Returns the change count of the new contents, or `nil` if they were refused.
    func replaceContents(with items: [PasteboardItem]) -> Int?
}

@MainActor
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard = NSPasteboard.general

    var changeCount: Int { pasteboard.changeCount }
    var types: [String] {
        let all = (pasteboard.types ?? []) + (pasteboard.pasteboardItems ?? []).flatMap(\.types)
        return all.map(\.rawValue)
    }
    var text: String? { pasteboard.string(forType: .string) }

    func contents() -> [PasteboardItem]? {
        if #available(macOS 15.4, *), pasteboard.accessBehavior == .ask || pasteboard.accessBehavior == .alwaysDeny { return nil }
        return (pasteboard.pasteboardItems ?? []).map { item in
            // A format without data can still be a marker, such as the one for passwords.
            PasteboardItem(formats: item.types.map { .init(type: $0.rawValue, data: item.data(forType: $0) ?? Data()) })
        }
    }

    func replaceContents(with items: [PasteboardItem]) -> Int? {
        // Universal Clipboard would otherwise replace what was copied on the iPad.
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard !items.isEmpty else { return changeCount }
        let isWritten = pasteboard.writeObjects(items.map { item in
            let copy = NSPasteboardItem()
            for format in item.formats { copy.setData(format.data, forType: NSPasteboard.PasteboardType(format.type)) }
            return copy
        })
        return isWritten ? changeCount : nil
    }
}
