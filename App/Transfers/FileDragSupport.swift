import AppKit
import HostdeckCore
import UniformTypeIdentifiers

/// Dragging rows out of the file table to Finder: one `NSFilePromiseProvider` per row. Finder
/// names the destination; the item is downloaded there as an ordinary transfer (it shows in the
/// list with its progress) and Finder waits until the completion handler is called. An item
/// already at that name is never overwritten or merged into: the download takes the next free
/// name ("name 2.ext", "name 2").
enum FileDragSupport {
    /// The provider for one row, or nil for what cannot be downloaded as is: a link to a folder
    /// (never followed), a broken link, a special file.
    @MainActor static func promise(for item: RemoteItem, transfers: TransferManager) -> NSFilePromiseProvider? {
        let type: UTType
        switch item.kind {
        case .directory:
            type = .folder
        case .file, .symlink(target: .file?):
            let ext = (item.name as NSString).pathExtension
            type = ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
        case .symlink, .other:
            return nil
        }
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: FilePromiseSource.shared)
        provider.userInfo = PromisedItem(item: item, transfers: transfers)
        return provider
    }

    /// The file URLs on a drag pasteboard (files and folders from Finder); empty if there are none.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return objects ?? []
    }

    static func hasFileURLs(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }
}

/// What one promise delivers: the remote item and the tab's transfer manager.
final class PromisedItem: Sendable {
    let item: RemoteItem
    let transfers: TransferManager

    init(item: RemoteItem, transfers: TransferManager) {
        self.item = item
        self.transfers = transfers
    }
}

/// The delegate of every file promise. One shared instance: a provider only holds its
/// delegate weakly, and Finder may ask for the file after the drag session has ended.
final class FilePromiseSource: NSObject, NSFilePromiseProviderDelegate, Sendable {
    static let shared = FilePromiseSource()

    /// Promise work runs here, never on the main queue (AppKit waits on it while writing).
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Hostdeck file promises"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        guard let promised = provider.userInfo as? PromisedItem else { return String(localized: "Untitled") }
        // A server name may contain ":" (shown as "/" in Finder) or line breaks; Finder copes
        // with the former, a line break is not allowed in a file name here.
        let name = promised.item.name.replacingOccurrences(of: "\n", with: " ")
        return name.isEmpty ? String(localized: "Untitled") : name
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    /// Called on `queue` with the exact URL Finder wants. The download runs as a job of the
    /// tab; the handler gets its error (connection lost, cancelled, a file that failed).
    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard let promised = provider.userInfo as? PromisedItem else {
            completionHandler(CocoaError(.fileWriteUnknown))
            return
        }
        Task { @MainActor in
            do throws(RemoteError) {
                try await promised.transfers.download(promised.item, toExactURL: url)
                completionHandler(nil)
            } catch {
                completionHandler(NSError(
                    domain: "Hostdeck.Transfer", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: error.userMessage]))
            }
        }
    }
}
