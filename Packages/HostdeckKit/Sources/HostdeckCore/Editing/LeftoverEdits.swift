import Foundation
import Observation

/// An edit of a remote file that an earlier run did not upload: the private copy is still on
/// this Mac.
public struct LeftoverEdit: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The file; or its folder when only other files in it matter: the copy itself is gone, has
    /// no edits, or cannot be told from them.
    public let copy: URL
    public let name: String
    /// Where the copy came from; nil: not known.
    public let record: EditRecord?
    /// The modification date of the copy, or of the newest of those other files.
    public let edited: Date?
    /// `<session-id>/<uuid>`.
    let folder: URL

    /// `copy` is an edited file and it is known where it came from. Without this there is nothing
    /// to upload.
    public var isUploadable: Bool { record != nil && copy != folder }

    /// The server's file at the download or the last upload, for the server-change question.
    public var serverSnapshot: RemoteFileSnapshot? {
        record.map { RemoteFileSnapshot(size: $0.size, modified: $0.modified) }
    }

    /// The previous upload may have left the server's file partly written.
    public var previousWriteMayBeCutShort: Bool { record?.writeStarted ?? false }
}

/// The copies of remote files opened in other apps (`EditSession`) that are still on disk after
/// a run that ended abnormally.
///
/// Edited copies are listed until they are uploaded or moved to the Trash, and so are folders
/// with other files an app put beside a copy. Unedited copies alone in their folder are kept for
/// a week, since an app may still have them open, and then removed.
@MainActor @Observable
public final class LeftoverEdits {
    /// Newest first.
    public private(set) var edits: [LeftoverEdit] = []

    private let root: URL
    private let oldRoot: URL?
    private let local: LocalFileSystem
    private let now: () -> Date
    private let trash: (URL) throws -> Void
    @ObservationIgnored private var scanned = false
    /// Edits that have left the list because they were uploaded.
    @ObservationIgnored private var uploaded: Set<LeftoverEdit.ID> = []
    private let turns: FileWriteTurns

    /// How long an unedited copy is kept.
    private static let keptUnedited: TimeInterval = 7 * 24 * 60 * 60

    /// `root`: `ExternalEditing.cacheRoot`. `oldRoot`: where earlier versions kept the copies.
    /// `turns`: shared with everything else that writes the servers' files
    /// (`SessionManager.fileWriteTurns`). `trash` moves a file to the Trash.
    public init(root: URL, oldRoot: URL?, local: LocalFileSystem, turns: FileWriteTurns = FileWriteTurns(),
                now: @escaping () -> Date = Date.init,
                trash: @escaping (URL) throws -> Void) {
        self.root = root
        self.oldRoot = oldRoot
        self.local = local
        self.turns = turns
        self.now = now
        self.trash = trash
    }

    // MARK: Scan

    /// Fills `edits`; later calls do nothing. The folders to look at are listed before the first
    /// suspension: called before any file is opened in another app, it never sees the copies of
    /// this run.
    public func scan() async {
        guard !scanned else { return }
        scanned = true
        let scan = Scan(root: root, oldRoot: oldRoot, local: local,
                        removeBefore: now().addingTimeInterval(-Self.keptUnedited))
        let folders = scan.sessionFolders(in: root)
        let oldFolders = oldRoot.map(scan.sessionFolders(in:)) ?? []
        edits = await scan.run(folders, old: oldFolders)
    }

    // MARK: Where an edit can go

    public enum Availability: Equatable, Sendable {
        case available(Server)
        /// There is no readable record of where the copy came from.
        case unknownServer
        case serverDeleted
        /// The saved server now has another address or protocol: it may be another machine.
        case addressChanged
    }

    public func availability(_ edit: LeftoverEdit, in tree: ServerTree) -> Availability {
        guard let record = edit.record else { return .unknownServer }
        guard let server = tree.server(record.serverID) else { return .serverDeleted }
        guard server.address == record.address, server.proto == record.proto else { return .addressChanged }
        return .available(server)
    }

    // MARK: Upload

    public enum Outcome: Equatable, Sendable {
        /// What the copy held is on the server. The edit has left `edits`, unless the copy
        /// changed (or was missing, as between an app's delete and write) right after it was
        /// uploaded.
        case done
        /// The server's file (this one) may not be the one that was edited, and nothing was written; or
        /// it is not the one that was written, right after that.
        /// Ask, then call `upload` with it as `replacing`.
        case conflict(RemoteItem)
        /// The edit is no longer listed and was not uploaded: it was moved to the Trash.
        case gone
        case failed(String)
    }

    /// Writes the copy over the server's file in place, on the server that `availability` gave.
    /// The copy itself stays on disk, unedited now: an app that still has it open may save into
    /// it again, and the next launch shows that. Cancelling the calling task does not cut the
    /// write off. Another write to the same file ends first (`FileWriteTurns`).
    ///
    /// `replacing`: the item of `.conflict` the person agreed to overwrite. If the server's file
    /// has changed since, the answer is `.conflict` again.
    public func upload(_ edit: LeftoverEdit, on fs: RemoteFileSystem, replacing: RemoteItem? = nil) async -> Outcome {
        guard let record = edit.record else {
            return .failed(loc("It is not known which server this file came from."))
        }
        guard edit.isUploadable else {
            return .failed(loc("\(edit.copy.path(percentEncoded: false)) is a folder."))
        }
        return await Task { @MainActor [self] in
            let turn = await turns.take(server: record.serverID, path: record.targetPath)
            defer { turns.end(turn) }
            return await send(edit.id, on: fs, replacing: replacing)
        }.value
    }

    private func index(_ id: LeftoverEdit.ID) -> Int? { edits.firstIndex { $0.id == id } }

    private func send(_ id: LeftoverEdit.ID, on fs: RemoteFileSystem, replacing: RemoteItem?) async -> Outcome {
        guard let i = index(id), let record = edits[i].record else { return uploaded.contains(id) ? .done : .gone }
        let url = edits[i].copy, path = record.targetPath

        let hash: Data
        switch await EditCopy.hash(url, local: local) {
        case .hash(let value): hash = value
        case .missing:
            guard index(id) != nil else { return .gone }
            return .failed(RemoteError.notFound(path: url.path(percentEncoded: false)).userMessage)
        case .unreadable(let message): return .failed(message)
        }

        // Also before overwriting: opening a file that is gone would create it.
        let current: RemoteItem
        do {
            current = try await fs.stat(path)
        } catch {
            return index(id) == nil ? .gone : .failed(error.userMessage)
        }
        guard index(id) != nil else { return .gone }  // moved to the Trash meanwhile
        if let replacing {
            // With an unknown date the size decides, or the question would never end.
            guard RemoteFileSnapshot(replacing).matches(current) else { return .conflict(current) }
        } else {
            // Sizes alone do not prove that the file is the same one.
            guard !record.writeStarted, record.modified != nil, current.modified != nil,
                  RemoteFileSnapshot(size: record.size, modified: record.modified).matches(current)
            else { return .conflict(current) }
            if hash == record.hash {  // changed back meanwhile: the server has this text
                leaveUploaded(id)
                return .done
            }
        }

        let result = await EditCopy.upload(url, local: local, to: path, on: fs, wasStarted: record.writeStarted) { started in
            await updateRecord(of: id) { $0.writeStarted = started }
        }
        switch result.failure {
        case .remote(let error)?: return .failed(error.userMessage)
        case .local(let message)?: return .failed(message)
        case nil: break
        }
        let written: RemoteFileSnapshot
        switch await EditCopy.written(result, at: path, on: fs) {
        case .upload(let snapshot): written = snapshot
        // The record keeps saying that a write was started.
        case .another(let current): return .conflict(current)
        }
        await updateRecord(of: id) { $0.noteUploaded(result, as: written) }

        if case .hash(let now) = await EditCopy.hash(url, local: local), now == result.hash {
            leaveUploaded(id)
        } else {
            // Saved again during the upload, or being saved right now.
            replace(id) {
                LeftoverEdit(id: id, copy: url, name: $0.name, record: $0.record,
                             edited: (try? local.attributes(url))?.modified ?? $0.edited, folder: $0.folder)
            }
        }
        return .done
    }

    private func leaveUploaded(_ id: LeftoverEdit.ID) {
        edits.removeAll { $0.id == id }
        uploaded.insert(id)
    }

    private func replace(_ id: LeftoverEdit.ID, _ change: (LeftoverEdit) -> LeftoverEdit) {
        guard let i = index(id) else { return }
        edits[i] = change(edits[i])
    }

    /// Changes the edit's record, in the list and on disk.
    private func updateRecord(of id: LeftoverEdit.ID, _ change: (inout EditRecord) -> Void) async {
        guard let i = index(id), var record = edits[i].record else { return }
        change(&record)
        replace(id) { LeftoverEdit(id: id, copy: $0.copy, name: $0.name, record: record, edited: $0.edited, folder: $0.folder) }
        let folder = edits[i].folder, url = EditRecord.url(forCopyFolder: folder)
        await EditCopy.write(record, to: url, local: local)
        // Moved to the Trash while it was being written: it must not come back.
        if index(id) == nil, !local.exists(folder) { try? local.removeItem(url) }
    }

    // MARK: Trash

    /// Moves the copy to the Trash, after any other files an app left beside it (a backup, an
    /// autosave), then removes our folder and record. When the Trash refuses, the edit stays. A
    /// file that appears meanwhile keeps the folder: the next launch lists it.
    public func moveToTrash(_ edit: LeftoverEdit) throws(LocalFileError) {
        guard index(edit.id) != nil else { return }
        let folder = edit.folder
        do {
            for file in filesToTrash(edit) { try trash(file) }
        } catch let error as LocalFileError {
            throw error
        } catch {
            throw LocalFileError(error.localizedDescription)
        }
        edits.removeAll { $0.id == edit.id }
        Scan.removeCopyFolder(folder, unedited: nil, local)
        Scan.removeIfEmpty(folder.deletingLastPathComponent(), local)
    }

    /// The copy last: until then the edit can still be uploaded.
    private func filesToTrash(_ edit: LeftoverEdit) -> [URL] {
        guard local.exists(edit.folder) else { return [] }
        let copyName = edit.record?.name ?? edit.name
        guard let names = try? local.list(edit.folder) else { return [edit.folder] }
        let files = names.filter { !Scan.isOurs($0, copyName: copyName) }.sorted()
        return (files.filter { $0 != copyName } + files.filter { $0 == copyName })
            .map { edit.folder.appendingPathComponent($0, isDirectory: false) }
    }
}

/// Goes through the folders of earlier runs, off the main actor. Only folders named like ours
/// (`<session-id>/<uuid>`) are looked at or removed.
private struct Scan: Sendable {
    let root: URL
    let oldRoot: URL?
    let local: LocalFileSystem
    /// Unedited copies last used before this are removed.
    let removeBefore: Date

    func sessionFolders(in root: URL) -> [URL] {
        ((try? local.list(root)) ?? []).filter { UUID(uuidString: $0) != nil }
            .filter { isFolder($0, in: root) }
            .map { root.appendingPathComponent($0, isDirectory: true) }
    }

    /// A folder itself, not a link to one: a path that ends in "/" would be followed.
    private func isFolder(_ name: String, in parent: URL) -> Bool {
        (try? local.attributes(parent.appendingPathComponent(name, isDirectory: false)))?.kind == .directory
    }

    /// Files that hold nothing of the person's: our unfinished downloads and the Finder's notes.
    static func isOurs(_ name: String, copyName: String?) -> Bool {
        name != copyName && (isTemporary(name, "download") || name == finderFile)
    }

    private static let finderFile = ".DS_Store"

    private static func isTemporary(_ name: String, _ type: String) -> Bool {
        name.hasPrefix(".hostdeck-") && name.hasSuffix("." + type)
    }

    static func removeIfEmpty(_ folder: URL, _ local: LocalFileSystem) {
        guard let names = try? local.list(folder), names.allSatisfy({ $0 == finderFile }) else { return }
        try? local.removeItem(folder)
    }

    /// Removes a copy's folder and its record, unless the folder holds anything besides our own
    /// files and the copy named `unedited`. The record goes last: a copy without one would be
    /// listed as an edit.
    static func removeCopyFolder(_ folder: URL, unedited: String?, _ local: LocalFileSystem) {
        if local.exists(folder) {
            guard let names = try? local.list(folder), names.allSatisfy({ $0 == unedited || isOurs($0, copyName: nil) }),
                  (try? local.removeItem(folder)) != nil else { return }
        }
        try? local.removeItem(EditRecord.url(forCopyFolder: folder))
    }

    @concurrent
    func run(_ folders: [URL], old: [URL]) async -> [LeftoverEdit] {
        var found: [LeftoverEdit] = []
        for folder in folders + old.map(moved) {
            for name in (try? local.list(folder)) ?? [] {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                if Self.isTemporary(name, "record") {
                    try? local.removeItem(url)
                } else if name.hasSuffix(".json"), UUID(uuidString: String(name.dropLast(5))) != nil {
                    let copy = folder.appendingPathComponent(String(name.dropLast(5)), isDirectory: false)
                    if !local.exists(copy) { try? local.removeItem(url) }
                } else if UUID(uuidString: name) != nil, isFolder(name, in: folder) {
                    let copy = folder.appendingPathComponent(name, isDirectory: true)
                    if let edit = await edit(in: copy) { found.append(edit) }
                }
            }
            Self.removeIfEmpty(folder, local)
        }
        if let oldRoot { Self.removeIfEmpty(oldRoot, local) }
        return found.sorted { a, b in
            let first = a.edited ?? .distantPast, second = b.edited ?? .distantPast
            return first == second ? a.name.localizedStandardCompare(b.name) == .orderedAscending : first > second
        }
    }

    /// The folder's new place in `root`, or its old one when it cannot be moved.
    private func moved(_ folder: URL) -> URL {
        let name = folder.lastPathComponent
        do {
            try EditCopy.makeFolder(root, local)
            // Without a "/" at the end, which would follow a link.
            try local.moveItem(folder.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false),
                               to: root.appendingPathComponent(name, isDirectory: false), replacing: false)
            return root.appendingPathComponent(name, isDirectory: true)
        } catch {
            return folder
        }
    }

    /// The edit in one copy's folder; nil when there is none (a copy that is no longer needed is
    /// removed).
    private func edit(in folder: URL) async -> LeftoverEdit? {
        let recordURL = EditRecord.url(forCopyFolder: folder)
        let record = EditRecord.read(recordURL, local: local)
        guard let all = try? local.list(folder) else {
            return entry(folder, name: record?.name ?? folder.lastPathComponent, record, dateOf: [], in: folder)
        }
        let downloads = all.filter { $0 != record?.name && Self.isTemporary($0, "download") }
        for name in downloads {
            try? local.removeItem(folder.appendingPathComponent(name, isDirectory: false))
        }
        let names = all.filter { !Self.isOurs($0, copyName: record?.name) }

        guard let record else {
            if names.isEmpty {
                Self.removeCopyFolder(folder, unedited: nil, local)
                return nil
            }
            // The only file, or the only one that is not hidden, is the copy.
            let visible = names.filter { !$0.hasPrefix(".") }
            if let name = visible.count == 1 ? visible.first : names.count == 1 ? names.first : nil {
                let copy = folder.appendingPathComponent(name, isDirectory: false)
                return entry(copy, name: name, nil, dateOf: [name], in: folder)
            }
            let newest = names.max { (modified($0, in: folder) ?? .distantPast) < (modified($1, in: folder) ?? .distantPast) }
            return entry(folder, name: newest ?? folder.lastPathComponent, nil, dateOf: names, in: folder)
        }

        guard names.contains(record.name) else {
            if !names.isEmpty || record.writeStarted {
                return entry(folder, name: record.name, record, dateOf: names, in: folder)
            }
            if downloads.isEmpty {
                removeIfOld(folder, recordURL, record)
            } else {
                // The run ended during a download: the file's first opening, or a refresh of an
                // unedited copy that an app was just replacing. Nothing complete is left to keep.
                Self.removeCopyFolder(folder, unedited: nil, local)
            }
            return nil
        }
        let copy = folder.appendingPathComponent(record.name, isDirectory: false)
        if !record.writeStarted, case .hash(let hash) = await EditCopy.hash(copy, local: local), hash == record.hash {
            let others = names.filter { $0 != record.name }
            if !others.isEmpty { return entry(folder, name: record.name, record, dateOf: others, in: folder) }
            removeIfOld(folder, recordURL, record)
            return nil
        }
        return entry(copy, name: record.name, record, dateOf: [record.name], in: folder)
    }

    private func modified(_ name: String, in folder: URL) -> Date? {
        (try? local.attributes(folder.appendingPathComponent(name, isDirectory: false)))?.modified
    }

    /// `files`: the newest one's date is the edit's; the folder's when there are none.
    private func entry(_ copy: URL, name: String, _ record: EditRecord?, dateOf files: [String],
                       in folder: URL) -> LeftoverEdit {
        LeftoverEdit(id: UUID(), copy: copy, name: name, record: record,
                     edited: files.compactMap { modified($0, in: folder) }.max() ?? (try? local.attributes(folder))?.modified,
                     folder: folder)
    }

    /// An unedited copy was last used when it was opened, uploaded (its record was written) or
    /// saved, whichever came last.
    private func removeIfOld(_ folder: URL, _ recordURL: URL, _ record: EditRecord) {
        let used = [record.opened, (try? local.attributes(recordURL))?.modified, modified(record.name, in: folder)]
        guard let last = used.compactMap({ $0 }).max(), last < removeBefore else { return }
        Self.removeCopyFolder(folder, unedited: record.name, local)
    }
}
