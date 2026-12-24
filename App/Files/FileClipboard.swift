import AppKit
import HostdeckCore

/// The system's pasteboard for `FileClipboard`: the files under a type of this app, and their paths
/// as text for every other one.
final class SystemFilePasteboard: FilePasteboard {
    private static let clipType = NSPasteboard.PasteboardType("io.github.avp1975.hostdeck.files")

    private let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func clip() -> Data? {
        guard pasteboard.availableType(from: [Self.clipType]) != nil else { return nil }
        return pasteboard.data(forType: Self.clipType)
    }

    var hasFiles: Bool { pasteboard.availableType(from: [.fileURL]) != nil }

    /// The files and folders copied in Finder.
    var fileURLs: [URL] { FileDragSupport.fileURLs(on: pasteboard) }

    func write(_ clip: Data, text: String) -> Int? {
        let change = pasteboard.clearContents()
        let item = NSPasteboardItem()
        guard item.setData(clip, forType: Self.clipType), item.setString(text, forType: .string),
              pasteboard.writeObjects([item]) else {
            // Another app may have put something there meanwhile.
            if pasteboard.changeCount == change { pasteboard.clearContents() }
            return nil
        }
        return change
    }

    func clear() -> Int { pasteboard.clearContents() }
}
