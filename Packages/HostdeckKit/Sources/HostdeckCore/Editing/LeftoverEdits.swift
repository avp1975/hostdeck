import Foundation
import Observation

/// An edit of a remote file that an earlier run did not upload: the private copy is still on
/// this Mac.
public struct LeftoverEdit: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The file, or its folder when the file itself is gone (or cannot be told from others).
    public let copy: URL
    public let name: String
    /// Where the copy came from; nil: not known.
    public let record: EditRecord?
    /// The copy's modification date.
    public let edited: Date?
    /// `<session-id>/<uuid>`.
    let folder: URL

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
/// Edited copies are listed until they are uploaded or moved to the Trash. Unedited ones are
/// kept for a week, since an app may still have them open, and then removed.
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
    /// The last upload to each file: uploads to one file run one after the other.
    @ObservationIgnored private var uploads: [Target: Task<Outcome, Never>] = [:]

    private struct Target: Hashable {
        let server: UUID
        let path: String
    }

    /// How long an unedited copy is kept.
    private static let keptUnedited: TimeInterval = 7 * 24 * 60 * 60

    /// `root`: `ExternalEditing.cacheRoot`. `oldRoot`: where earlier versions kept the copies.
    /// `trash` moves a file to the Trash.
    public init(root: URL, oldRoot: URL?, local: LocalFileSystem, now: @escaping () -> Date = Date.init,
                trash: @escaping (URL) throws -> Void) {
        self.root = root
        self.oldRoot = oldRoot
        self.local = local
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
        /// changed while it was uploaded: then it is listed with the newer change.
        case done
        /// The server's file (this one) may not be the one that was edited; nothing was written.
        /// Ask, then call `upload` with `overwrite: true`.
        case conflict(RemoteItem)
        case failed(String)
    }

    /// Writes the copy over the server's file in place, on the server that `availability` gave.
    /// The copy itself stays on disk, unedited now: an app that still has it open may save into
    /// it again, and the next launch shows that. Cancelling the calling task does not cut the
    /// write off.
    public func upload(_ edit: LeftoverEdit, on fs: RemoteFileSystem, overwrite: Bool) async -> Outcome {
        guard let record = edit.record else {
            return .failed(loc("It is not known which server this file came from."))
        }
        let target = Target(server: record.serverID, path: record.targetPath)
        let previous = uploads[target]
        let task = Task { @MainActor [self] in
            _ = await previous?.value
            return await send(edit.id, on: fs, overwrite: overwrite)
        }
        uploads[target] = task
        return await task.value
    }

    private func index(_ id: LeftoverEdit.ID) -> Int? { edits.firstIndex { $0.id == id } }

    private func send(_ id: LeftoverEdit.ID, on fs: RemoteFileSystem, overwrite: Bool) async -> Outcome {
        // No longer listed: uploaded (or given up) while this call waited.
        guard let i = index(id), let record = edits[i].record else { return .done }
        let folder = edits[i].folder, path = record.targetPath
        let url = folder.appendingPathComponent(record.name, isDirectory: false)

        switch await EditCopy.hash(url, local: local) {
        case .hash(let hash):
            // Changed back meanwhile: the server has this text.
            if hash == record.hash, !record.writeStarted {
                edits.removeAll { $0.id == id }
                return .done
            }
        case .missing:
            return .failed(RemoteError.notFound(path: url.path(percentEncoded: false)).userMessage)
        case .unreadable(let message):
            return .failed(message)
        }

        // Also before overwriting: opening a file that is gone would create it.
        let current: RemoteItem
        do {
            current = try await fs.stat(path)
        } catch {
            return .failed(error.userMessage)
        }
        if !overwrite {
            // Sizes alone do not prove that the file is the same one.
            guard !record.writeStarted, record.modified != nil, current.modified != nil,
                  RemoteFileSnapshot(size: record.size, modified: record.modified).matches(current)
            else { return .conflict(current) }
        }

        let result = await EditCopy.upload(url, local: local, to: path, on: fs, wasStarted: record.writeStarted) { started in
            await updateRecord(of: id) { $0.writeStarted = started }
        }
        switch result.failure {
        case .remote(let error)?: return .failed(error.userMessage)
        case .local(let message)?: return .failed(message)
        case nil: break
        }
        let written = await EditCopy.writtenSnapshot(of: result, at: path, on: fs)
        await updateRecord(of: id) { $0.noteUploaded(result, as: written) }

        let savedAgain = switch await EditCopy.hash(url, local: local) {
        case .hash(let hash): hash != result.hash
        case .missing: false
        case .unreadable: true
        }
        if savedAgain {
            replace(id) { edit in
                LeftoverEdit(id: id, copy: url, name: edit.name, record: edit.record,
                             edited: (try? local.attributes(url))?.modified ?? edit.edited, folder: folder)
            }
        } else {
            edits.removeAll { $0.id == id }
        }
        return .done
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
        let url = EditRecord.url(forCopyFolder: edits[i].folder)
        await EditCopy.write(record, to: url, local: local)
        // Moved to the Trash while it was being written: it must not come back.
        if index(id) == nil { try? local.removeItem(url) }
    }

    // MARK: Trash

    /// Moves the copy to the Trash, after any other files an app left beside it (a backup, an
    /// autosave), then removes our folder and record. When the Trash refuses, the edit stays.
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
        if local.exists(folder) { try? local.removeItem(folder) }
        try? local.removeItem(EditRecord.url(forCopyFolder: folder))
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
            .map { root.appendingPathComponent($0, isDirectory: true) }
            .filter(isFolder)
    }

    private func isFolder(_ url: URL) -> Bool { (try? local.attributes(url))?.kind == .directory }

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

    @concurrent
    func run(_ folders: [URL], old: [URL]) async -> [LeftoverEdit] {
        var found: [LeftoverEdit] = []
        for folder in folders + old.map(moved) {
            for name in (try? local.list(folder)) ?? [] {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                if Self.isTemporary(name, "record") {
                    try? local.removeItem(url)
                } else if name.hasSuffix(".json"), UUID(uuidString: String(name.dropLast(5))) != nil {
                    let copy = folder.appendingPathComponent(String(name.dropLast(5)), isDirectory: true)
                    if !local.exists(copy) { try? local.removeItem(url) }
                } else if UUID(uuidString: name) != nil, isFolder(url) {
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
        let target = root.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
        do {
            try EditCopy.makeFolder(root, local)
            try local.moveItem(folder, to: target, replacing: false)
            return target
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
                remove(folder, recordURL)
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
                // Cut off while the file was being opened: no app has seen it.
                remove(folder, recordURL)
            }
            return nil
        }
        let copy = folder.appendingPathComponent(record.name, isDirectory: false)
        if !record.writeStarted, case .hash(let hash) = await EditCopy.hash(copy, local: local), hash == record.hash {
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
        remove(folder, recordURL)
    }

    /// The record last: a copy without one would be listed as an edit.
    private func remove(_ folder: URL, _ recordURL: URL) {
        guard (try? local.removeItem(folder)) != nil else { return }
        try? local.removeItem(recordURL)
    }
}
