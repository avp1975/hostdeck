import Foundation

/// What a person has chosen of a comparison, and what the window says about it. Each comparison gets a draft of its
/// own: deleting is off in it, and nothing is taken over from an earlier one.
public struct SyncDraft: Sendable {
    /// Something to know about the comparison before one starts.
    public struct Notice: Identifiable, Sendable {
        public enum ID: Sendable {
            /// The reason why nothing can be started while files are to be deleted.
            case cannotDelete
            case hiddenNames, unreadableOnMac, unreadableOnServer, leftOut, blocked, sizesOnly
        }

        public let id: ID
        public let text: String
        /// The files and folders it is about, one line each; empty when there is nothing more to say.
        public let details: [String]
    }

    public let comparison: FolderComparison
    /// The folders that were compared.
    public let mac: URL, server: String

    /// Whether files that only the destination has are listed, and deleted if they are chosen.
    public var deletes = false {
        didSet { update() }
    }
    public private(set) var chosen: Set<SyncEntry.ID> = []
    /// The entries in the list: deletions only while `deletes`.
    public private(set) var shown: [SyncEntry] = []

    private let serverName: String
    /// Why nothing may be deleted at the destination, whatever is chosen.
    private let refusal: String?
    /// What was chosen or taken out by hand.
    private var byHand: [SyncEntry.ID: Bool] = [:]
    /// Counted once per change: the window asks for the texts again and again, and there may be many thousand entries.
    private var counts = Counts()

    private struct Counts {
        var files = 0, folders = 0, bytes: UInt64 = 0
        var deletions = 0
        /// Something is deleted from a folder inside the destination.
        var mayEmptyFolders = false

        var sent: Int { files + folders }
    }

    /// `mac` and `server` are the folders that were compared. `serverHome`: the home folder of the account; nil when
    /// it is not known.
    public init(comparison: FolderComparison, mac: URL, server: String, serverName: String, serverHome: String?,
                macHome: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.comparison = comparison
        self.mac = mac
        self.server = server
        self.serverName = serverName
        let isUpload = comparison.direction == .toServer
        if comparison.sourceIsEmpty {
            refusal = isUpload
                ? loc("No files were found in the folder on this Mac, so nothing can be deleted from the server.")
                : loc("No files were found in the folder on the server, so nothing can be moved to the Trash.")
        } else if isUpload ? Self.names(serverHome).starts(with: Self.names(server))
                    : Self.names(macHome).starts(with: Self.names(mac)) {
            let folder = isUpload ? server : Self.text(mac)
            refusal = loc("Nothing can be deleted in \(folder): it is the root folder, the home folder or a folder around it. Choose another folder, or turn deleting off.")
        } else {
            refusal = nil
        }
        update()
    }

    // MARK: Folders that are not cleared

    // Letter case makes no difference: to most disks of a Mac it does not, and nobody knows what the server thinks of it.

    /// The folders on the way to `path`; none for the root and for a folder that is not known.
    private static func names(_ path: String?) -> [String] {
        RemotePath.names(in: LocalPathRegistry.fold(path.flatMap { RemotePath.resolve($0, relativeTo: "/") } ?? "/"))
    }

    /// Of the folder that a link leads to.
    private static func names(_ url: URL) -> [String] {
        RemotePath.names(in: LocalPathRegistry.fold(url.resolvingSymlinksInPath().path(percentEncoded: false)))
    }

    // MARK: What is chosen

    /// What is blocked can never be chosen.
    public func canChoose(_ entry: SyncEntry) -> Bool {
        if case .blocked = entry.action { false } else { true }
    }

    public mutating func setChosen(_ id: SyncEntry.ID, _ on: Bool) {
        guard let entry = shown.first(where: { $0.id == id }), canChoose(entry) else { return }
        byHand[id] = on
        update()
    }

    private mutating func update() {
        shown = deletes ? comparison.entries : comparison.entries.filter { $0.action != .delete }
        chosen = []
        counts = Counts()
        for entry in shown where canChoose(entry) {
            guard byHand[entry.id] ?? (entry.action != .newerAtDestination) else { continue }
            chosen.insert(entry.id)
            if entry.action == .delete {
                counts.deletions += 1
                if entry.destination.count > 1 { counts.mayEmptyFolders = true }
            } else if entry.isFolder {
                counts.folders += 1
            } else {
                counts.files += 1
                let file = isUpload ? entry.mac : entry.server
                counts.bytes = counts.bytes.addingSaturated(file?.size ?? 0)
            }
        }
    }

    private var isUpload: Bool { comparison.direction == .toServer }

    // MARK: Whether it can run

    public var canRun: Bool { !chosen.isEmpty && !(deletes && refusal != nil) }

    /// Something is deleted, so `confirmation` is to be asked first.
    public var needsConfirmation: Bool { counts.deletions > 0 }

    /// Of the button.
    public var actionTitle: String {
        if counts.deletions > 0 { return loc("Synchronize…") }
        return switch (isUpload, counts.sent) {
        case (true, 0): loc("Upload")
        case (false, 0): loc("Download")
        case (true, let sent): counts.folders == 0 ? loc("Upload \(sent) Files") : loc("Upload \(sent) Items")
        case (false, let sent): counts.folders == 0 ? loc("Download \(sent) Files") : loc("Download \(sent) Items")
        }
    }

    /// The question before something is deleted.
    public var confirmation: (title: String, message: String) {
        let sent = counts.sent, deleted = counts.deletions, areFiles = counts.folders == 0
        let folders = counts.mayEmptyFolders ? " " + loc("Folders that this leaves empty are deleted, too.") : ""
        if isUpload {
            let title = if sent == 0 {
                loc("Delete \(deleted) files from the server?")
            } else if areFiles {
                loc("Upload \(sent) files and delete \(deleted) files from the server?")
            } else {
                loc("Upload \(sent) items and delete \(deleted) files from the server?")
            }
            return (title, loc("The \(deleted) files in \(server) on “\(serverName)” are deleted at once. This cannot be undone.") + folders)
        }
        let title = if sent == 0 {
            loc("Move \(deleted) files to the Trash?")
        } else if areFiles {
            loc("Download \(sent) files and move \(deleted) files to the Trash?")
        } else {
            loc("Download \(sent) items and move \(deleted) files to the Trash?")
        }
        return (title, loc("The \(deleted) files in \(Self.text(mac)) are moved to the Trash. They are not in \(server) on “\(serverName)”.") + folders)
    }

    /// Of the button that answers `confirmation` with yes.
    public var confirmationAction: String {
        switch (isUpload, counts.sent) {
        case (true, 0): loc("Delete")
        case (true, _): loc("Upload and Delete")
        case (false, 0): loc("Move to Trash")
        case (false, _): loc("Download and Move to Trash")
        }
    }

    // MARK: What the window says

    /// `statusParts` in one line.
    public var status: String { statusParts.map(\.text).joined(separator: " · ") }

    /// How much is chosen, and how many files are the same already.
    public var statusParts: [(text: String, isDeletion: Bool)] {
        var parts: [(text: String, isDeletion: Bool)] = []
        let entries = comparison.entries.lazy.filter { $0.action != .delete && canChoose($0) }
        let all = entries.count, sent = counts.sent
        if all > 0 {
            let areFiles = !entries.contains(where: \.isFolder)
            let text = switch (sent == all, areFiles) {
            case (true, true): loc("\(all) files")
            case (true, false): loc("\(all) items")
            case (false, true): loc("\(sent) of \(all) files")
            case (false, false): loc("\(sent) of \(all) items")
            }
            parts.append((text, false))
        }
        if counts.files > 0 {
            parts.append((Int64(clamping: counts.bytes).formatted(
                .byteCount(style: .file, allowedUnits: .all, spellsOutZero: false).locale(Localized.locale)), false))
        }
        if counts.deletions > 0 {
            parts.append((isUpload ? loc("\(counts.deletions) will be deleted")
                                   : loc("\(counts.deletions) will be moved to the Trash"), true))
        }
        if comparison.unchanged > 0 { parts.append((loc("\(comparison.unchanged) unchanged"), false)) }
        return parts
    }

    /// Instead of the list when there is nothing in it.
    public var emptyText: (title: String, message: String)? {
        guard shown.isEmpty else { return nil }
        let title = isUpload ? loc("Nothing to upload") : loc("Nothing to download")
        if comparison.sourceIsEmpty {
            return (title, isUpload ? loc("No files were found in the folder on this Mac.")
                                    : loc("No files were found in the folder on the server."))
        }
        guard comparison.unreadable.isEmpty, comparison.leftOut.isEmpty else {
            return (title, isUpload ? loc("Every file that could be compared is already on the server.")
                                    : loc("Every file that could be compared is already on this Mac."))
        }
        return (title, isUpload ? loc("Every file on this Mac is already on the server.")
                                : loc("Every file on the server is already on this Mac."))
    }

    /// What happens to the file, or why nothing does.
    public func outcome(of entry: SyncEntry) -> String {
        switch entry.action {
        case .add: loc("Add")
        case .replace: loc("Replace")
        case .newerAtDestination: isUpload ? loc("Newer on the server") : loc("Newer on this Mac")
        case .delete: isUpload ? loc("Delete from server") : loc("Move to Trash")
        case .blocked(let reason): reason
        }
    }

    /// Above the list.
    public var notices: [Notice] {
        var notices: [Notice] = []
        func add(_ id: Notice.ID, _ found: [(name: String, message: String)], _ text: (Int) -> String) {
            guard !found.isEmpty else { return }
            notices.append(Notice(id: id, text: text(found.count), details: found.map { "\($0.name): \($0.message)" }))
        }
        if deletes, let refusal { notices.append(Notice(id: .cannotDelete, text: refusal, details: [])) }
        // These folders were read; only the names that the server may keep to itself are left alone.
        let hiding = comparison.unreadable.filter { $0.message == FolderComparison.hiddenNamesMessage }
        if deletes, !hiding.isEmpty {
            notices.append(Notice(id: .hiddenNames, text: loc("\(hiding.count) folders on the server may hide files whose names begin with a dot, so such files are not moved to the Trash."),
                                  details: hiding.map(\.name)))
        }
        func unreadable(_ side: SyncSide) -> [(name: String, message: String)] {
            comparison.unreadable.filter { $0.side == side && $0.message != FolderComparison.hiddenNamesMessage }
                .map { ($0.name, $0.message) }
        }
        add(.unreadableOnMac, unreadable(.mac)) {
            loc("\($0) items on this Mac could not be read in full, so nothing is deleted there on either side.")
        }
        add(.unreadableOnServer, unreadable(.server)) {
            loc("\($0) items on the server could not be read in full, so nothing is deleted there on either side.")
        }
        add(.leftOut, comparison.leftOut) { loc("\($0) items are left out: links to folders, or not regular files.") }
        let blocked = comparison.entries.count { !canChoose($0) }
        if blocked > 0 {
            notices.append(Notice(id: .blocked, text: loc("\(blocked) items in the list cannot be synchronized and stay as they are."),
                                  details: []))
        }
        if comparison.comparesSizesOnly {
            notices.append(Notice(id: .sizesOnly, text: loc("The server gives no exact dates, so only sizes are compared."),
                                  details: []))
        }
        return notices
    }

    private static func text(_ url: URL) -> String {
        (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
    }
}
