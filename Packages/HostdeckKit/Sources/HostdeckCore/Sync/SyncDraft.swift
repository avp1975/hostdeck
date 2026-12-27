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

    /// The home folder of the account on the server; nil while it is not known.
    public var serverHome: String? {
        didSet { if serverHome != oldValue { refusal = refusalNow() } }
    }

    private let serverName: String, macHome: URL
    /// Why nothing may be deleted at the destination, whatever is chosen.
    private var refusal: String?
    /// What was chosen or taken out by hand.
    private var byHand: [SyncEntry.ID: Bool] = [:]
    /// Counted once per change: the window asks for the texts again and again, and there may be many thousand entries.
    private var counts = Counts()
    /// All that could be transferred, chosen or not.
    private let transferable: (count: Int, areFiles: Bool)
    /// Those that do not depend on what is chosen, and the one that matters only while files are deleted.
    private let lastingNotices: [Notice], hiddenNames: Notice?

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
        self.serverHome = serverHome
        self.macHome = macHome
        var count = 0, areFiles = true, blocked = 0
        for entry in comparison.entries {
            if case .blocked = entry.action {
                blocked += 1
            } else if entry.action != .delete {
                count += 1
                if entry.isFolder { areFiles = false }
            }
        }
        transferable = (count, areFiles)
        lastingNotices = Self.lastingNotices(comparison, blocked: blocked)
        hiddenNames = Self.hiddenNames(comparison)
        refusal = refusalNow()
        update()
    }

    // MARK: Folders that are not cleared

    // Letter case makes no difference: to most disks of a Mac it does not, and nobody knows what the server thinks of it.

    private func refusalNow() -> String? {
        if comparison.sourceIsEmpty {
            return isUpload
                ? loc("No files were found in the folder on this Mac, so nothing can be deleted from the server.")
                : loc("No files were found in the folder on the server, so nothing can be moved to the Trash.")
        }
        let isAround: Bool
        if isUpload {
            // Each folder may have another path, through a link: the server says where that leads, if it does.
            let folders = [Self.names(server) as [String]] + [Self.names(comparison.resolvedServer)].compactMap(\.self)
            let isRoot = folders.contains([])
            guard let home = Self.names(serverHome) ?? (isRoot ? [] : nil) else {
                return loc("The server did not say which folder is the home folder, so nothing can be deleted there. Connect again, or turn deleting off.")
            }
            let homes = [home] + [Self.names(comparison.resolvedHome)].compactMap(\.self)
            isAround = homes.contains { home in folders.contains { home.starts(with: $0) } }
        } else {
            isAround = Self.isAround(Self.names(macHome), Self.names(mac))
        }
        guard isAround else { return nil }
        let folder = isUpload ? server : Self.text(mac)
        return loc("Nothing can be deleted in \(folder): it is the root folder, the home folder or a folder around it. Choose another folder, or turn deleting off.")
    }

    /// The folders on the way to `path`; none for the root.
    private static func names(_ path: String) -> [String] {
        RemotePath.names(in: LocalPathRegistry.fold(RemotePath.resolve(path, relativeTo: "/") ?? "/"))
    }

    /// nil when the path is not known.
    private static func names(_ path: String?) -> [String]? {
        path.flatMap { RemotePath.resolve($0, relativeTo: "/") }.map { names($0) as [String] }
    }

    /// Whether the folder is the home folder of the Mac or contains it. The home folder has a second path, through the
    /// volume that holds the data of the system's disk.
    private static func isAround(_ home: [String], _ folder: [String]) -> Bool {
        home.starts(with: folder) || (["system", "volumes", "data"] + home).starts(with: folder)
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

    /// The paths on the server that a run may delete, with the folders that it may leave empty.
    public var pathsToDelete: [String] {
        guard isUpload, deletes else { return [] }
        let deleted = shown.filter { $0.action == .delete && chosen.contains($0.id) }
        return (deleted.map(\.destination) + SyncRun.foldersAbove(deleted).map(\.destination))
            .map { $0.reduce(server) { RemotePath.join($0, $1) } }
    }

    private var isUpload: Bool { comparison.direction == .toServer }

    // MARK: Whether it can run

    public var canRun: Bool { !chosen.isEmpty && !isRefused }

    private var isRefused: Bool { deletes && refusal != nil }

    /// Something is deleted, so `confirmation` is to be asked first.
    public var needsConfirmation: Bool { canRun && counts.deletions > 0 }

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
        /// `last` holds for everything, so it comes at the end.
        func message(_ main: String, _ last: String? = nil) -> String {
            let folders = counts.mayEmptyFolders ? loc("Folders that this leaves empty are deleted, too.") : nil
            return [main, folders, last].compactMap(\.self).joined(separator: " ")
        }
        if isUpload {
            let title = if sent == 0 {
                loc("Delete \(deleted) files from the server?")
            } else if areFiles {
                loc("Upload \(sent) files and delete \(deleted) files from the server?")
            } else {
                loc("Upload \(sent) items and delete \(deleted) files from the server?")
            }
            return (title, sent == 0
                ? message(loc("The \(deleted) files in \(server) on “\(serverName)” are deleted for good. This cannot be undone."))
                : message(loc("After the upload, the \(deleted) files in \(server) on “\(serverName)” are deleted for good."),
                          loc("If a file cannot be uploaded, nothing is deleted.")))
        }
        let title = if sent == 0 {
            loc("Move \(deleted) files to the Trash?")
        } else if areFiles {
            loc("Download \(sent) files and move \(deleted) files to the Trash?")
        } else {
            loc("Download \(sent) items and move \(deleted) files to the Trash?")
        }
        let folder = Self.text(mac)
        return (title, sent == 0
            ? message(loc("The \(deleted) files in \(folder) are moved to the Trash. They are not in \(server) on “\(serverName)”."))
            : message(loc("After the download, the \(deleted) files in \(folder) are moved to the Trash. They are not in \(server) on “\(serverName)”."),
                      loc("If a file cannot be downloaded, nothing is moved to the Trash.")))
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
        let all = transferable.count, sent = counts.sent
        if all > 0 {
            let text = switch (sent == all, transferable.areFiles) {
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
        if counts.deletions > 0, !isRefused {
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
        guard deletes else { return lastingNotices }
        let reason = refusal.map { Notice(id: .cannotDelete, text: $0, details: []) }
        return [reason, hiddenNames].compactMap(\.self) + lastingNotices
    }

    /// These folders were read; only the names that the server may keep to itself are left alone.
    private static func hiddenNames(_ comparison: FolderComparison) -> Notice? {
        let folders = comparison.unreadable.filter { $0.kind == .hiddenNames }.map(\.name)
        guard !folders.isEmpty else { return nil }
        return Notice(id: .hiddenNames, text: loc("\(folders.count) folders on the server may hide files whose names begin with a dot, so such files are not moved to the Trash."),
                      details: folders)
    }

    private static func lastingNotices(_ comparison: FolderComparison, blocked: Int) -> [Notice] {
        var notices: [Notice] = []
        func add(_ id: Notice.ID, _ details: [String], _ text: (Int) -> String) {
            if !details.isEmpty { notices.append(Notice(id: id, text: text(details.count), details: details)) }
        }
        func unread(_ side: SyncSide) -> [String] {
            comparison.unreadable.filter { $0.side == side && $0.kind == .unread }.map { "\($0.name): \($0.message)" }
        }
        add(.unreadableOnMac, unread(.mac)) {
            loc("\($0) items on this Mac could not be read in full. Files in them may be missing from this list, and nothing in them is deleted.")
        }
        add(.unreadableOnServer, unread(.server)) {
            loc("\($0) items on the server could not be read in full. Files in them may be missing from this list, and nothing in them is deleted.")
        }
        add(.leftOut, comparison.leftOut.map { "\($0.name): \($0.message)" }) {
            loc("\($0) items are left out: links to folders, or not regular files.")
        }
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
