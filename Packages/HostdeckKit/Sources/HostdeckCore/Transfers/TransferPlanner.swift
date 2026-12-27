import Foundation

/// The selection expanded into folders and files, in transfer order: depth-first, names in
/// Finder order (`localizedStandardCompare`), every folder before its contents.
struct TransferPlan: Sendable {
    struct Entry: Sendable {
        /// Path inside the job: the selected item's name first.
        var relative: [String]
        /// Local path (upload) or remote path (download).
        var source: String
        var isFolder: Bool
        var size: UInt64 = 0
        var modified: Date?
        /// Local POSIX permissions (upload only).
        var permissions: UInt16?
        /// What becomes of a file at the destination is settled, and nobody is asked.
        var settled: SyncTransfer?
    }

    var entries: [Entry] = []
    /// Items left out, with the reason (symlinks to folders, special files, unreadable folders).
    var skipped: [(name: String, message: String)] = []
    var totalBytes: UInt64 = 0
    var fileCount = 0

    mutating func add(_ entry: Entry) {
        entries.append(entry)
        if !entry.isFolder {
            totalBytes = totalBytes.addingSaturated(entry.size)
            fileCount += 1
        }
    }

    mutating func skip(_ relative: [String], _ message: String) {
        skipped.append((relative.joined(separator: "/"), message))
    }
}

enum TransferPlanner {
    static var folderLinkSkipped: String { loc("Skipped: link to a folder") }
    static var notRegularSkipped: String { loc("Skipped: not a regular file") }

    /// For a name that is a path or cannot be a file's (`RemotePath.isEntryName`). An error, not a rule: something is
    /// wrong with that server.
    static var noFileName: String { loc("Not saved: the server gave a name that a file on this Mac cannot have") }

    /// A message of an item left out by rule, not by an error.
    static func isRuleSkip(_ message: String) -> Bool {
        message == folderLinkSkipped || message == notRegularSkipped
    }

    /// macOS bookkeeping files that never go to a server: Finder's `.DS_Store` and AppleDouble
    /// `._*` files. Left out of uploads silently (other hidden files, e.g. `.htaccess`, are sent).
    static func isMacJunk(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._")
    }

    static func finderOrder(_ a: String, _ b: String) -> Bool {
        a.localizedStandardCompare(b) == .orderedAscending
    }

    // MARK: Upload (local side)

    /// Symlinks to files are sent as files; symlinks to folders are never followed (no loops).
    /// Stops early (with what it has) when the task is cancelled.
    static func planUpload(_ urls: [URL], local: LocalFileSystem) -> TransferPlan {
        var plan = TransferPlan()
        for url in urls.sorted(by: { finderOrder($0.lastPathComponent, $1.lastPathComponent) }) {
            if Task.isCancelled { break }
            if isMacJunk(url.lastPathComponent) { continue }
            addLocal(url, relative: [url.lastPathComponent], local: local, to: &plan)
        }
        return plan
    }

    private static func addLocal(_ url: URL, relative: [String], local: LocalFileSystem, to plan: inout TransferPlan) {
        let attributes: LocalItemAttributes
        do {
            attributes = try local.attributes(url)
        } catch {
            plan.skip(relative, error.message)
            return
        }
        let source = url.path(percentEncoded: false)
        switch attributes.kind {
        case .file, .symlink(target: .file?):
            plan.add(.init(relative: relative, source: source, isFolder: false, size: attributes.size,
                           modified: attributes.modified, permissions: attributes.permissions))
        case .directory:
            let names: [String]
            do {
                names = try local.list(url)
            } catch {
                plan.skip(relative, error.message)
                return
            }
            plan.add(.init(relative: relative, source: source, isFolder: true))
            for name in names.sorted(by: finderOrder) where !isMacJunk(name) {
                if Task.isCancelled { return }
                addLocal(url.appending(component: name, directoryHint: .notDirectory),
                         relative: relative + [name], local: local, to: &plan)
            }
        case .symlink(target: .directory?):
            plan.skip(relative, folderLinkSkipped)
        case .symlink, .other:
            plan.skip(relative, notRegularSkipped)
        }
    }

    // MARK: Download (remote side)

    /// Same rules by `RemoteItemKind`. A folder that cannot be listed is reported and left out;
    /// `.connectionLost` and `.cancelled` stop the planning (thrown).
    static func planDownload(_ items: [RemoteItem], fs: RemoteFolders) async throws(RemoteError) -> TransferPlan {
        var plan = TransferPlan()
        for item in items.sorted(by: { finderOrder($0.name, $1.name) }) {
            try await addRemote(item, relative: [item.name], fs: fs, to: &plan)
        }
        return plan
    }

    private static func addRemote(_ item: RemoteItem, relative: [String], fs: RemoteFolders,
                                  to plan: inout TransferPlan) async throws(RemoteError) {
        if Task.isCancelled { throw .cancelled }
        // Listings leave such names out. Here they would become paths on the Mac, so they are looked at once more.
        guard RemotePath.isEntryName(item.name) else { return plan.skip(relative, noFileName) }
        switch item.kind {
        case .file, .symlink(target: .file?):
            plan.add(.init(relative: relative, source: item.path, isFolder: false, size: item.size ?? 0,
                           modified: item.modified))
        case .directory:
            let children: [RemoteItem]
            do {
                children = try await fs.list(item.path)
            } catch .connectionLost {
                throw .connectionLost
            } catch .cancelled {
                throw .cancelled
            } catch {
                plan.skip(relative, error.userMessage)
                return
            }
            plan.add(.init(relative: relative, source: item.path, isFolder: true))
            for child in children.sorted(by: { finderOrder($0.name, $1.name) }) {
                try await addRemote(child, relative: relative + [child.name], fs: fs, to: &plan)
            }
        case .symlink(target: .directory?):
            plan.skip(relative, folderLinkSkipped)
        case .symlink, .other:
            plan.skip(relative, notRegularSkipped)
        }
    }
}
