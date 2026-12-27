import Foundation

/// Everything in one of the two folders, read before anything is compared. Links to folders are not entered.
struct FolderScan: Sendable {
    enum Kind: Sendable {
        case file(SyncFile)
        /// Its place in `folders`.
        case folder(Int)
        /// Never sent: a link to a folder, or something that is not a file. With the reason.
        case leftOut(String)
        /// It is there, but nobody knows what it is, or it is being written: nothing is done about this name.
        case unreadable
    }

    struct Item: Sendable {
        var name: String
        var kind: Kind
        var onMac: LocalItemAttributes?
        /// On the server: the item in the listing, and, when that is a link or has no size, what the server says of the
        /// file itself.
        var listed: RemoteItem?
        var behind: RemoteItem?

        var file: SyncFile? { if case let .file(file) = kind { file } else { nil } }

        var isFileOrFolder: Bool {
            switch kind {
            case .file, .folder: true
            case .leftOut, .unreadable: false
            }
        }

        var isLink: Bool {
            if case .symlink = onMac?.kind { return true }
            if case .symlink = listed?.kind { return true }
            return false
        }
    }

    struct Folder: Sendable {
        var relative: [String]
        /// Without what is skipped; nil when the folder could not be read.
        var items: [Item]?
        /// There is nothing in it, not even something skipped.
        var isEmpty = false
        /// There is more in it than `items` and what is skipped, and nobody knows what.
        var isIncomplete = false
        /// Names that begin with a dot may be in it all the same.
        var mayHideDotNames = false
    }

    /// The most folders of a server that are listed at the same time.
    static let atOnce = 8

    /// The folder itself comes first.
    private(set) var folders = [Folder(relative: [])]
    private(set) var unreadable: [(name: String, message: String)] = []
    /// The name of the folder itself.
    private let name: String

    private init(name: String) {
        self.name = name
    }

    var leftOut: [(name: String, message: String)] {
        folders.flatMap { folder in
            (folder.items ?? []).compactMap { item in
                guard case let .leftOut(reason) = item.kind else { return nil }
                return ((folder.relative + [item.name]).joined(separator: "/"), reason)
            }
        }
    }

    var files: some Sequence<SyncFile> {
        folders.lazy.flatMap { $0.items ?? [] }.compactMap(\.file)
    }

    private static func isSkipped(_ name: String, _ skip: SkipRules) -> Bool {
        TransferPlanner.isMacJunk(name) || skip.skips(name)
    }

    /// Takes over what a folder has. Returns the items that are folders themselves, in the order of their new places.
    private mutating func fill(_ index: Int, _ found: Found) -> [Item] {
        let relative = folders[index].relative
        var items = found.items, inner: [Item] = []
        for at in items.indices {
            guard case .folder = items[at].kind else { continue }
            items[at].kind = .folder(folders.count)
            folders.append(Folder(relative: relative + [items[at].name]))
            inner.append(items[at])
        }
        folders[index].items = items
        folders[index].isEmpty = found.isEmpty
        folders[index].isIncomplete = found.isIncomplete
        folders[index].mayHideDotNames = found.mayHideDotNames
        if found.isIncomplete {
            note(relative, loc("The server did not list this folder completely, or in a way Hostdeck does not understand, so nothing is deleted here."))
        }
        for (name, message) in found.unreadable { note(relative + [name], message) }
        return inner
    }

    private mutating func note(_ relative: [String], _ message: String) {
        unreadable.append((title(relative), message))
    }

    /// How a folder or file is named in messages.
    func title(_ relative: [String]) -> String { relative.isEmpty ? name : relative.joined(separator: "/") }

    /// One folder; the places of the folders in it are not known yet.
    private struct Found: Sendable {
        var items: [Item] = []
        var isEmpty: Bool
        var isIncomplete = false
        var mayHideDotNames = false
        var unreadable: [(name: String, message: String)] = []
    }

    // MARK: The Mac

    /// `onFolder` is called after each folder that was read. Throws when `root` itself cannot be.
    static func mac(_ root: URL, skip: SkipRules, local: LocalFileSystem, localPaths: LocalPathRegistry? = nil,
                    onFolder: () -> Void) throws(RemoteError) -> FolderScan {
        var scan = FolderScan(name: root.lastPathComponent), urls = [root], index = 0
        while index < urls.count {
            if Task.isCancelled { throw .cancelled }
            let url = urls[index], names: [String]
            defer { index += 1 }
            do {
                names = try local.list(url)
            } catch {
                guard index > 0 else { throw .other(error.message) }
                scan.note(scan.folders[index].relative, error.message)
                continue
            }
            var found = Found(isEmpty: names.isEmpty)
            for name in names where !isSkipped(name, skip) {
                if Task.isCancelled { throw .cancelled }
                look(at: name, in: url, local, localPaths, &found)
            }
            onFolder()
            urls += scan.fill(index, found).map { url.appending(component: $0.name, directoryHint: .notDirectory) }
        }
        return scan
    }

    private static func look(at name: String, in folder: URL, _ local: LocalFileSystem, _ localPaths: LocalPathRegistry?,
                             _ found: inout Found) {
        var item = Item(name: name, kind: .unreadable)
        let url = folder.appending(component: name, directoryHint: .notDirectory)
        // A download of the app has not finished it: soon it will be gone, and it is no file of the person's.
        if localPaths?.isTemporary(url) == true { return found.items.append(item) }
        do throws(LocalFileError) {
            let attributes = try local.attributes(url)
            item.onMac = attributes
            item.kind = switch attributes.kind {
            case .file, .symlink(target: .file?): .file(SyncFile(size: attributes.size, modified: attributes.modified))
            case .directory: .folder(0)
            case .symlink(target: .directory?): .leftOut(TransferPlanner.folderLinkSkipped)
            case .symlink, .other: .leftOut(TransferPlanner.notRegularSkipped)
            }
        } catch {
            found.unreadable.append((name, error.message))
        }
        found.items.append(item)
    }

    // MARK: The server

    /// `atOnce`: how many folders may be listed at the same time. Throws when `root` itself cannot be read, and when
    /// the connection is lost.
    static func server(_ root: String, skip: SkipRules, fs: RemoteFolders, atOnce: Int,
                       onFolder: @Sendable () -> Void) async throws(RemoteError) -> FolderScan {
        let result = await withTaskGroup(of: (Int, Result<Found, RemoteError>).self) { group -> Result<FolderScan, RemoteError> in
            var scan = FolderScan(name: RemotePath.lastName(root)), paths = [root], started = 0, running = 0
            while true {
                while started < paths.count, running < atOnce {
                    let (index, path) = (started, paths[started])
                    group.addTask {
                        do throws(RemoteError) {
                            return (index, .success(try await read(path, skip: skip, fs: fs)))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                    started += 1
                    running += 1
                }
                guard let (index, answer) = await group.next() else { return .success(scan) }
                running -= 1
                var failure = Task.isCancelled ? RemoteError.cancelled : nil
                switch answer {
                case let .success(found):
                    onFolder()
                    paths += scan.fill(index, found).compactMap(\.listed?.path)
                case let .failure(error):
                    if index == 0 || error == .connectionLost || error == .cancelled { failure = failure ?? error }
                    scan.note(scan.folders[index].relative, error.userMessage)
                }
                if let failure {
                    group.cancelAll()
                    return .failure(failure)
                }
            }
        }
        return try result.get()
    }

    private static func read(_ path: String, skip: SkipRules, fs: RemoteFolders) async throws(RemoteError) -> Found {
        if Task.isCancelled { throw .cancelled }
        let listing = try await fs.contents(of: path).withNamesOnly
        var found = Found(isEmpty: listing.items.isEmpty && !listing.isIncomplete, isIncomplete: listing.isIncomplete,
                          mayHideDotNames: listing.mayHideDotNames)
        for listed in listing.items where !isSkipped(listed.name, skip) {
            var item = Item(name: listed.name, kind: .unreadable, listed: listed)
            do throws(RemoteError) {
                // The listing shows the size and the date of a link itself.
                if listed.kind == .symlink(target: .file) || (listed.kind == .file && listed.size == nil) {
                    item.behind = try await fs.file(behind: listed.path)
                }
                item.kind = try kind(of: listed, behind: item.behind)
            } catch {
                if error == .connectionLost || error == .cancelled { throw error }
                found.unreadable.append((listed.name, error.userMessage))
            }
            found.items.append(item)
        }
        return found
    }

    private static func kind(of listed: RemoteItem, behind: RemoteItem?) throws(RemoteError) -> Kind {
        let item = behind ?? listed
        switch item.kind {
        case .file, .symlink(target: .file?):
            guard let size = item.size else { throw .other(loc("The server does not say how large the file is.")) }
            return .file(SyncFile(size: size, modified: item.modified))
        case .directory where behind == nil: return .folder(0)
        case .directory, .symlink(target: .directory?): return .leftOut(TransferPlanner.folderLinkSkipped)
        case .symlink, .other: return .leftOut(TransferPlanner.notRegularSkipped)
        }
    }
}
