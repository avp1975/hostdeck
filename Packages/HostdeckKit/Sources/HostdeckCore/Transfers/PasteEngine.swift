import Foundation
import Synchronization

/// Copies on the server itself, over one connection of a tab (`ServerCopy`).
public struct ServerCopier: Sendable {
    typealias Copy = @Sendable (_ source: String, _ temporary: String, _ destination: String,
                                _ replacingFile: Bool) async throws(RemoteError) -> ServerCopy.Outcome

    let copy: Copy
    let onRefused: @MainActor @Sendable () -> Void

    /// `onRefused`: the server turned out to run no commands for this account.
    public init(_ connection: RemoteConnection, onRefused: @escaping @MainActor @Sendable () -> Void) {
        self.init(copy: { (source, temporary, destination, replacingFile) async throws(RemoteError) in
            try await ServerCopy.run(source: source, temporary: temporary, destination: destination,
                                     replacingFile: replacingFile, on: connection)
        }, onRefused: onRefused)
    }

    init(copy: @escaping Copy, onRefused: @escaping @MainActor @Sendable () -> Void = {}) {
        self.copy = copy
        self.onRefused = onRefused
    }
}

/// The turns at the files of the server a paste works on (`FileWriteTurns`).
struct PasteTurns: Sendable {
    let turns: FileWriteTurns
    let server: UUID
}

/// Something a job left on the server: a paste under a name of its own in the target folder
/// (`.hostdeck-<UUID>`), an upload that was stopped under the file's own name, a rename of several items under a
/// name of its own in their folder.
struct PasteLeftover: Sendable {
    enum Kind: Sendable {
        /// A copy that is not wanted (any more). Its script may still run on the server, after a lost
        /// connection: before it is deleted, the copy gets the path `moved`, so that the script no
        /// longer finds it and cannot give what is left of it the name of the finished copy.
        case unfinished(moved: String)
        /// The old file of a replacement, set aside so that `new`, at `source` until then, could take
        /// the name `original`. Whether it did is not known.
        case setAside(original: String, new: RemoteItem, source: String)
        /// The old file of a replacement that is done.
        case replaced
        /// The beginning of a new file.
        case upload(UploadPart)
        /// The person's own item.
        case renamed(MisnamedItem)
    }

    let id = UUID()
    let path: String
    let kind: Kind
    let job: TransferJob

    static func unfinished(_ path: String, of job: TransferJob) -> PasteLeftover {
        PasteLeftover(path: path, kind: .unfinished(moved: PasteEngine.temporaryPath(nextTo: path)), job: job)
    }

    /// What a report about it is filed under.
    var name: String {
        switch kind {
        case .setAside(let original, _, _): RemotePath.lastName(original)
        case .renamed(let item): RemotePath.lastName(item.original)
        case .upload(let part): part.name
        case .unfinished, .replaced: RemotePath.lastName(path)
        }
    }

    var upload: UploadPart? {
        if case .upload(let part) = kind { part } else { nil }
    }

    var misnamed: MisnamedItem? {
        if case .renamed(let item) = kind { item } else { nil }
    }

    /// The person's own item that this is, if it is one.
    var hiddenItem: HiddenItem? {
        switch kind {
        case .renamed(let item): HiddenItem(path: path, original: item.original)
        case .setAside(let original, _, _): HiddenItem(path: path, original: original)
        case .unfinished, .replaced, .upload: nil
        }
    }

    /// What to say about the person's own item when the tab goes to another server, where it is out of reach.
    var outOfReachMessage: String? {
        switch kind {
        case .renamed(let item): item.stillMisnamedMessage
        case .setAside: loc("The replaced file “\(name)” may still be on the server as “\(RemotePath.lastName(path))”.")
        case .unfinished, .replaced, .upload: nil
        }
    }

    /// Does nothing when it is gone already. Returns what the person must know, if anything.
    @concurrent
    func clear(on fs: RemoteFileSystem) async throws(RemoteError) -> String? {
        switch kind {
        case .unfinished(let moved):
            if try await fs.itemIfThere(path) != nil {
                try await wipe(moved, on: fs)
                try await fs.rename(path, to: moved)
            }
            try await wipe(moved, on: fs)
            return nil
        case .setAside(let original, let new, let source):
            guard try await fs.itemIfThere(path) != nil else { return nil }
            guard let there = try await fs.itemIfThere(original) else {
                do throws(RemoteError) {
                    try await fs.rename(path, to: original)
                    return nil
                } catch .alreadyExists {
                    return try await keepReplaced(original, on: fs)
                }
            }
            // Only the new file itself is a reason to delete the old one.
            if Self.isSame(there, new), try await fs.itemIfThere(source) == nil {
                try await fs.remove(path)
                return nil
            }
            return try await keepReplaced(original, on: fs)
        case .replaced:
            if try await fs.itemIfThere(path) != nil { try await fs.remove(path) }
            return nil
        case .upload(let part):
            return try await part.remove(path, on: fs)
        case .renamed(let item):
            guard case .free(let name) = try await item.giveName(on: fs) else { return nil }
            return item.freeNameMessage(name)
        }
    }

    private static func isSame(_ a: RemoteItem, _ b: RemoteItem) -> Bool {
        a.kind == b.kind && a.size != nil && a.size == b.size && a.modified != nil && a.modified == b.modified
    }

    /// Deletes an unfinished copy with all it has. Folders in it may have got permissions that keep
    /// them from being emptied; links are not followed, also where the server shows them as folders.
    private func wipe(_ path: String, on fs: RemoteFileSystem) async throws(RemoteError) {
        guard let item = try await fs.itemIfThere(path) else { return }
        let tree = try await PasteWalk(fs: fs, resolves: true, opensFolders: true, isStopped: { false }).tree(of: item)
        try await tree.remove(from: path, on: fs, isStopped: { false })
    }

    private func keepReplaced(_ original: String, on fs: RemoteFileSystem) async throws(RemoteError) -> String {
        let free = try await fs.keepVisibly(path, original: original)
        return loc("The replaced file “\(name)” was kept as “\(free)”.")
    }
}

extension RemoteFileSystem {
    /// Gives the item at `path` a free name next to the one it had, and returns that.
    func keepVisibly(_ path: String, original: String) async throws(RemoteError) -> String {
        let folder = RemotePath.parent(original), name = RemotePath.lastName(original)
        var taken: Set<String> = [name.lowercased()]
        do throws(RemoteError) {
            for item in try await list(folder) { taken.insert(item.name.lowercased()) }
        } catch {
            if error == .connectionLost || error == .cancelled { throw error }
        }
        for _ in 0..<100 {
            let free = UniqueName.next(for: name) { taken.contains($0.lowercased()) }
            taken.insert(free.lowercased())
            let target = RemotePath.join(folder, free)
            guard try await itemIfThere(target) == nil else { continue }
            do throws(RemoteError) {
                try await rename(path, to: target)
                return free
            } catch .alreadyExists {}
        }
        throw .alreadyExists(path: original)
    }

    /// `stat`, or nil when nothing is there.
    func itemIfThere(_ path: String) async throws(RemoteError) -> RemoteItem? {
        do {
            return try await stat(path)
        } catch .notFound {
            return nil
        }
    }

    /// What is at `path`, or nil when nothing is. When `stat` fails for another reason, the folder's
    /// listing tells; an error means that nobody knows.
    func look(at path: String) async throws(RemoteError) -> RemoteItem? {
        do throws(RemoteError) {
            return try await itemIfThere(path)
        } catch {
            if error == .connectionLost || error == .cancelled { throw error }
        }
        let name = ExactText(RemotePath.lastName(path))
        return try await list(RemotePath.parent(path)).first { ExactText($0.name) == name }
    }
}

/// Copies or moves files and folders of one server into another of its folders.
///
/// - Nothing of the person's is deleted or replaced without a proof that its copy is complete and in
///   place, or an answer about that very file. In doubt the source stays, and the job says so.
/// - Items go one after another; one that fails does not stop the others, a lost connection does.
/// - A move renames. Where that is not possible (another disk) the item is copied, and its source is
///   deleted once the copy is complete: what was copied, item by item, never a folder with whatever
///   it has by then.
/// - A copy is made by the server itself (`copier`). Where it runs no commands, the data goes
///   through this Mac block by block, never to its disk; links cannot be made that way, so they are
///   left out and reported, and a move then keeps the whole source.
/// - Every copy is made under a temporary name in the target folder and renamed when it is complete.
/// - A taken name is asked about, except for a copy into the folder the item is in («name copy»).
///   A file can be replaced; a folder is never replaced or merged.
/// - An editor may be writing the file that is to be replaced or deleted, over a handle that goes on
///   writing to the old file wherever that is by then. So the renames that give an item its name and
///   the deletion of a moved source take their turn at the file (`turns`): one turn at a time, and
///   none while data is copied or a question is open. A replacement made by the server's own copy
///   takes none: the editors find out by the size of what is there after their write.
struct PasteEngine: Sendable {
    let items: [RemoteItem]
    let folder: String
    let move: Bool
    let copier: ServerCopier?
    let job: TransferJob
    let slots: TransferSlots
    /// One slot, held while a file is opened to be read and written (see `TransferManager`).
    let pairOpening: TransferSlots
    /// How often the size of a file that the server copies is asked for.
    let sizeInterval: Duration
    /// nil where every request may have to wait for a connection (FTP): a turn must not be held then.
    let turns: PasteTurns?
    let ask: @Sendable (ConflictQuestion) async -> ConflictAnswer?
    /// Hands over what is to be removed from the server.
    let leave: @MainActor @Sendable (PasteLeftover) -> Void

    static var intoItselfMessage: String { loc("A folder cannot be pasted into itself.") }
    static var linkMessage: String { loc("Not copied: links cannot be copied through this Mac.") }

    static var changedMessage: String { loc("The file changed while it was copied: the copy may be incomplete.") }

    static func notTheSameMessage(_ name: String) -> String {
        loc("“\(name)” stays in its old place: the copy on the server is not the same.")
    }

    static func notRemovedMessage(_ name: String) -> String {
        loc("“\(name)” was copied but could not be removed from its old place.")
    }

    /// Without the items that lie in another one of them, which takes them along.
    static func withoutNested(_ items: [RemoteItem]) -> [RemoteItem] {
        let folders = Set(items.filter { $0.kind == .directory }.map(\.id))
        guard !folders.isEmpty else { return items }
        return items.filter { item in
            var path = item.path
            while case let parent = RemotePath.parent(path), parent.utf8.count < path.utf8.count {
                if folders.contains(ExactText(parent)) { return false }
                path = parent
            }
            return true
        }
    }

    @concurrent
    func run(fs: RemoteFileSystem) async -> TransferEngine.Outcome {
        await PasteRun(self, fs: fs).run()
    }

    /// A name nobody else uses, next to `path`.
    static func temporaryPath(nextTo path: String) -> String {
        RemotePath.join(RemotePath.parent(path), ".hostdeck-\(UUID().uuidString)")
    }
}

/// The bytes of one item: what the job expects for it and what has been copied.
private final class PasteCount: Sendable {
    private let progress: TransferProgress
    private let state: Mutex<(planned: Int64, done: Int64, watching: Bool)>

    init(_ progress: TransferProgress, planned: Int64) {
        self.progress = progress
        state = Mutex((planned, 0, false))
    }

    var values: (planned: Int64, done: Int64) { state.withLock { ($0.planned, $0.done) } }

    /// A copy of `bytes` starts, from zero (also after one that was in vain).
    func start(_ bytes: Int64, watching: Bool = false) {
        state.withLock { s in
            progress.adjustTotal(bytes - s.planned)
            progress.add(Int(-s.done))
            s = (bytes, 0, watching)
        }
    }

    func add(_ bytes: Int) {
        state.withLock { s in
            s.done += Int64(bytes)
            progress.add(bytes)
        }
    }

    /// The copy on the server has this size now. Ignored once it is over.
    func watched(_ size: UInt64) {
        state.withLock { s in
            guard s.watching else { return }
            Self.advance(&s, to: min(Int64(clamping: size), s.planned), progress)
        }
    }

    func stopWatching(complete: Bool) {
        state.withLock { s in
            s.watching = false
            if complete { Self.advance(&s, to: s.planned, progress) }
        }
    }

    private static func advance(_ s: inout (planned: Int64, done: Int64, watching: Bool), to size: Int64,
                                _ progress: TransferProgress) {
        guard size > s.done else { return }
        progress.add(Int(size - s.done))
        s.done = size
    }
}

/// An item with all it has, as the file system showed it.
struct PasteTree: Sendable {
    /// Folders before what is in them; `relative` is empty for the item itself.
    fileprivate(set) var entries: [(relative: [String], item: RemoteItem)] = []
    /// A folder turned out to be a link: it is in `entries` as one, and what is behind it is not.
    fileprivate(set) var hasLinkShownAsFolder = false

    /// What can be copied through this Mac.
    var streamable: [(relative: [String], item: RemoteItem)] {
        entries.filter { $0.item.kind == .file || $0.item.kind == .directory }
    }

    var size: Int64 {
        entries.reduce(0) { $1.item.kind == .file ? $0.addingSaturated(Int64(clamping: $1.item.size ?? 0)) : $0 }
    }

    /// Whether this is still what `other`, seen earlier, was: names byte for byte, kinds, sizes and dates.
    ///
    /// Dates are whole seconds over SFTP and often minutes over FTP: a change within that time that
    /// keeps the size is not seen.
    func isUnchanged(since other: PasteTree) -> Bool {
        entries.count == other.entries.count && isFound(in: other) { now, before in
            now.kind == before.kind && now.modified == before.modified && (now.kind == .directory || now.size == before.size)
        }
    }

    /// Whether `copy` has all of this: the same names and kinds, and files of the same sizes, which
    /// must be known. A link may lead elsewhere from its new place. The copy may have more: a Mac puts
    /// `._name` files beside others on some disks.
    func isCopied(in copy: PasteTree) -> Bool {
        isFound(in: copy) { original, copy in
            switch (original.kind, copy.kind) {
            case (.file, .file): original.size != nil && original.size == copy.size
            case (.symlink, .symlink), (.directory, .directory), (.other, .other): true
            default: false
            }
        }
    }

    /// Whether `other` has something under every name of this, and all of it matches.
    private func isFound(in other: PasteTree, _ match: (RemoteItem, RemoteItem) -> Bool) -> Bool {
        let mine = byPath, others = other.byPath
        // A folder that lists a name twice is not compared.
        guard mine.count == entries.count, others.count == other.entries.count else { return false }
        return mine.allSatisfy { path, item in others[path].map { match(item, $0) } ?? false }
    }

    private var byPath: [ExactText: RemoteItem] {
        Dictionary(entries.map { (ExactText($0.relative.joined(separator: "/")), $0.item) }) { first, _ in first }
    }

    /// Deletes just these entries at `root`: first what is in the folders, then the folders from the
    /// inside out. The server refuses a folder that has got something new.
    func remove(from root: String, on fs: RemoteFileSystem, isStopped: () -> Bool) async throws(RemoteError) {
        for (relative, item) in entries where item.kind != .directory {
            if isStopped() { throw .cancelled }
            try await fs.remove(relative.reduce(root, RemotePath.join))
        }
        for (relative, item) in entries.reversed() where item.kind == .directory {
            if isStopped() { throw .cancelled }
            try await fs.removeEmptyFolder(relative.reduce(root, RemotePath.join))
        }
    }
}

/// Lists an item with all it has.
struct PasteWalk {
    let fs: RemoteFileSystem
    /// Looks where each folder really is, where the server can say: one that is elsewhere is a link
    /// that the server shows as a folder, and is not entered.
    let resolves: Bool
    /// Gives the owner access to folders that lack it, to delete what is in them.
    var opensFolders = false
    let isStopped: () -> Bool

    /// A folder that cannot be listed ends the walk with its error.
    func tree(of root: RemoteItem) async throws(RemoteError) -> PasteTree {
        var tree = PasteTree()
        let parent = resolves && root.kind == .directory ? try await realNames(of: RemotePath.parent(root.path)) : nil
        try await walk(root, relative: [], realParent: parent, into: &tree)
        return tree
    }

    private func walk(_ item: RemoteItem, relative: [String], realParent: [ExactText]?,
                      into tree: inout PasteTree) async throws(RemoteError) {
        if isStopped() { throw .cancelled }
        guard item.kind == .directory else {
            tree.entries.append((relative, item))
            return
        }
        let real = realParent.map { $0 + [ExactText(RemotePath.lastName(item.path))] }
        if let real, try await realNames(of: item.path) != real {
            var link = item
            link.kind = .symlink(target: .directory)
            tree.entries.append((relative, link))
            tree.hasLinkShownAsFolder = true
            return
        }
        if opensFolders, item.permissions.map({ $0.mode & 0o700 != 0o700 }) ?? true {
            try? await fs.chmod(item.path, Permissions(mode: (item.permissions?.mode ?? 0) | 0o700))
        }
        tree.entries.append((relative, item))
        for child in try await fs.list(item.path).sorted(by: { TransferPlanner.finderOrder($0.name, $1.name) }) {
            try await walk(child, relative: relative + [child.name], realParent: real, into: &tree)
        }
    }

    /// nil when the server cannot say.
    private func realNames(of path: String) async throws(RemoteError) -> [ExactText]? {
        do throws(RemoteError) {
            return RemotePath.names(in: try await fs.realpath(path)).map(ExactText.init)
        } catch {
            if error == .connectionLost || error == .cancelled { throw error }
            return nil
        }
    }
}

/// What became of an attempt to give an item its name.
private enum PastePut: Sendable {
    case done
    /// Something is there that was not when the name was chosen.
    case taken(RemoteItem)
    /// `renaming`: the server was asked for that very rename, and this was its answer.
    case failed(RemoteError, renaming: Bool)
}

/// Renames `path` to `target`, never over something that is there: `rename` refuses that, but not
/// every server does, and OpenSSH overlooks a broken link when it renames anything but a regular
/// file. So the target is looked at right before.
///
/// A file to be replaced is set aside first and deleted when the new one has its name. If it does
/// not get it, the old file comes back.
private struct PastePutting {
    let path: String
    let target: String
    let replacing: Bool
    let fs: RemoteFileSystem
    let engine: PasteEngine

    func run() async -> PastePut {
        var aside: PasteLeftover?
        var renaming = false
        do throws(RemoteError) {
            if let there = try await fs.look(at: target) {
                guard replacing, !there.opensAsFolder else { return .taken(there) }
                guard let new = try await fs.look(at: path) else { throw .notFound(path: path) }
                let old = PasteLeftover(path: PasteEngine.temporaryPath(nextTo: target),
                                        kind: .setAside(original: target, new: new, source: path), job: engine.job)
                aside = old  // from here on it may be there
                try await fs.rename(target, to: old.path)
                if let late = try await fs.look(at: target) {
                    await bringBack(old, after: nil)
                    return .taken(late)
                }
            }
            renaming = true
            try await fs.rename(path, to: target)
        } catch {
            if let aside { await bringBack(aside, after: error) }
            if case .alreadyExists = error, let there = try? await fs.look(at: target) { return .taken(there) }
            return .failed(error, renaming: renaming)
        }
        if let aside {
            let fs = self.fs, engine = self.engine
            // Also when the job is cancelled now.
            await Task {
                do throws(RemoteError) {
                    try await fs.remove(aside.path)
                } catch {
                    await engine.leave(PasteLeftover(path: aside.path, kind: .replaced, job: engine.job))
                }
            }.value
        }
        return .done
    }

    /// Runs to its end also when the job is cancelled.
    private func bringBack(_ aside: PasteLeftover, after error: RemoteError?) async {
        let fs = self.fs, engine = self.engine, name = RemotePath.lastName(target)
        await Task {
            do throws(RemoteError) {
                // The rename may still have worked, or may yet: that is looked at later.
                if let error, error == .connectionLost || error == .timeout { throw error }
                if let text = try await aside.clear(on: fs) { engine.job.progress.fail(name, text) }
            } catch {
                await engine.leave(aside)
            }
        }.value
    }
}

/// One job at work. Used by the job's task only.
private final class PasteRun {
    /// A complete copy under its temporary name, made through this Mac.
    private struct Staged {
        let path: String
        /// What was left out, or may not be as it should.
        let left: [(relative: [String], message: String)]
    }

    /// How far one item has come; kept while a name for it is looked for again.
    private struct Attempt {
        var decision: ConflictDecision?
        /// The person gave that answer for this very item.
        var answered = false
        /// The name was free, or its file was to be replaced, and then something else was there.
        var turnedOutTaken = false
        /// How often that happened to a "Replace".
        var lostReplacements = 0
        var renameRefused = false
        /// The source of a move, before it was copied.
        var tree: PasteTree?
        var staged: Staged?
    }

    /// So many times something new takes the name of a file that is to be replaced.
    private static let replaceTries = 3

    private let engine: PasteEngine
    private let fs: RemoteFileSystem
    private let folder: String
    private let destination: RemoteDestination
    private var copier: ServerCopier?
    private var decisionForAll: ConflictDecision?
    /// nil inside: the server could not say.
    private var realPaths: [ExactText: String?] = [:]
    private var sourceFolders: [ExactText: [ExactText: RemoteItem]?] = [:]

    private var progress: TransferProgress { engine.job.progress }
    private var isStopped: Bool { Task.isCancelled || progress.stop != nil }

    init(_ engine: PasteEngine, fs: RemoteFileSystem) {
        self.engine = engine
        self.fs = fs
        folder = RemotePath.components(engine.folder).last?.path ?? "/"
        destination = RemoteDestination(fs: fs, base: folder, topName: nil)
        copier = engine.copier
    }

    func run() async -> TransferEngine.Outcome {
        // A renamed item has no bytes to count; if it must be copied, they are added then.
        let planned = engine.items.map { item in
            engine.move || item.kind != .file ? 0 : Int64(clamping: item.size ?? 0)
        }
        progress.setPlan(totalBytes: UInt64(planned.reduce(Int64(0)) { $0.addingSaturated($1) }), fileCount: engine.items.count, skipped: [])
        progress.setIndeterminate(true)
        await engine.job.markRunning()
        do throws(RemoteError) {
            if let missing = try await destination.missingBase() { return .failed(missing.userMessage) }
        } catch {
            return error == .connectionLost ? .connectionLost : .cancelled
        }

        for (index, item) in engine.items.enumerated() {
            if isStopped { return .cancelled }
            let id = progress.fileStarted(item.name)
            let count = PasteCount(progress, planned: planned[index])
            var failure: RemoteError?
            do throws(RemoteError) {
                try await paste(item, remaining: engine.items.count - index - 1, count: count)
            } catch {
                failure = error
            }
            count.stopWatching(complete: false)
            progress.fileEnded(id, planned: count.values.planned, transferred: count.values.done)
            switch failure {
            case nil: break
            case .connectionLost?: return .connectionLost
            case .cancelled?: return .cancelled
            case let error?: progress.fail(item.name, error.userMessage)
            }
        }
        return .finished
    }

    // MARK: One item

    /// Throws what keeps this item from its place; `.cancelled` and `.connectionLost` end the job.
    private func paste(_ item: RemoteItem, remaining: Int, count: PasteCount) async throws(RemoteError) {
        let source = try await current(item)
        let isInItsFolder = try await checkPlace(of: source)
        if isInItsFolder, engine.move { return }

        var attempt = Attempt()
        let landedAt: String
        do throws(RemoteError) {
            while true {
                guard let (name, replacing) = try await chooseName(
                    for: source, isInItsFolder: isInItsFolder, remaining: remaining, attempt: &attempt)
                else {
                    if let staged = attempt.staged { await engine.leave(unfinished(staged.path)) }
                    return
                }
                if isStopped { throw .cancelled }
                let target = RemotePath.join(folder, name)
                if let there = try await land(source, at: target, replacing: replacing, attempt: &attempt, count: count) {
                    destination.found(name, there)
                    attempt.turnedOutTaken = true
                    if attempt.decision == .replace {
                        attempt.lostReplacements += 1
                        if attempt.lostReplacements == Self.replaceTries { throw .alreadyExists(path: target) }
                        // Said about another file than the one that is there now.
                        attempt.decision = nil
                        attempt.answered = false
                    }
                    continue
                }
                destination.landed(name, source)
                progress.fileTransferred()
                landedAt = target
                break
            }
        } catch {
            if let staged = attempt.staged { await engine.leave(unfinished(staged.path)) }
            throw error
        }
        for (relative, message) in attempt.staged?.left ?? [] {
            progress.fail(([source.name] + relative).joined(separator: "/"), message)
        }
        if engine.move, let tree = attempt.tree {
            try await removeSource(source, tree: tree, copy: landedAt, isWhole: attempt.staged?.left.isEmpty ?? true)
        }
    }

    /// The item as the server has it now: it may have changed since it was cut or copied.
    private func current(_ item: RemoteItem) async throws(RemoteError) -> RemoteItem {
        let parent = RemotePath.parent(item.path), name = RemotePath.lastName(item.path)
        let known: [ExactText: RemoteItem]?
        if let listed = sourceFolders[ExactText(parent)] {
            known = listed
        } else {
            known = try await contents(parent)
            sourceFolders[ExactText(parent)] = .some(known)
        }
        if let found = known?[ExactText(name)] { return found }
        return try await stat(item)
    }

    private func stat(_ item: RemoteItem) async throws(RemoteError) -> RemoteItem {
        var found = try await fs.stat(item.path)
        // Over FTP, `stat` takes a link to a file for the file.
        if case .symlink = item.kind, found.kind == .file { found.kind = item.kind }
        return found
    }

    /// By name; nil when the folder cannot be listed.
    private func contents(_ folder: String) async throws(RemoteError) -> [ExactText: RemoteItem]? {
        do throws(RemoteError) {
            return Dictionary(try await fs.list(folder).map { (ExactText($0.name), $0) }) { first, _ in first }
        } catch .connectionLost {
            throw .connectionLost
        } catch .cancelled {
            throw .cancelled
        } catch {
            return nil
        }
    }

    /// Refuses a folder that would go into itself; true when the item is in the target folder
    /// already. Compares where the paths lead, or the paths when the server cannot say.
    private func checkPlace(of source: RemoteItem) async throws(RemoteError) -> Bool {
        var parent = RemotePath.parent(source.path), target = folder
        if let realParent = try await realPath(parent), let realTarget = try await realPath(target) {
            (parent, target) = (realParent, realTarget)
        }
        func names(_ path: String) -> [ExactText] { RemotePath.names(in: path).map(ExactText.init) }
        if source.kind == .directory, names(target).starts(with: names(RemotePath.join(parent, source.name))) {
            throw .other(PasteEngine.intoItselfMessage)
        }
        return names(parent) == names(target)
    }

    private func realPath(_ path: String) async throws(RemoteError) -> String? {
        if let known = realPaths[ExactText(path)] { return known }
        var real: String?
        do throws(RemoteError) {
            real = try await fs.realpath(path)
        } catch .connectionLost {
            throw .connectionLost
        } catch .cancelled {
            throw .cancelled
        } catch {}
        realPaths[ExactText(path)] = .some(real)
        return real
    }

    /// The name `source` gets and whether it takes a file's place; nil: it is skipped.
    private func chooseName(for source: RemoteItem, isInItsFolder: Bool, remaining: Int,
                            attempt: inout Attempt) async throws(RemoteError) -> (name: String, replacing: Bool)? {
        let name = source.name
        if isInItsFolder { return (try await destination.copyName(for: name), false) }
        guard let existing = try await destination.existing(in: [], name) else { return (name, false) }

        let canReplace = source.kind != .directory && !existing.isFolder
        // "Replace" for all was not said about a file that nobody knew of.
        if attempt.decision == nil, !(attempt.turnedOutTaken && decisionForAll == .replace) { attempt.decision = decisionForAll }
        if attempt.decision == .replace, !canReplace { attempt.decision = nil }
        if attempt.decision == nil {
            let question = ConflictQuestion(
                jobID: engine.job.id, jobTitle: engine.job.title, direction: engine.job.direction, name: name,
                existingSize: existing.size, existingModified: existing.modified,
                incomingSize: source.size, incomingModified: source.modified,
                remaining: remaining, canReplace: canReplace)
            guard let answer = await TransferEngine.answer(to: question, engine.ask), !isStopped else { throw .cancelled }
            if answer.applyToAll { decisionForAll = answer.decision }
            if answer.decision == .replace, !canReplace { throw .alreadyExists(path: RemotePath.join(folder, name)) }
            attempt.decision = answer.decision
            attempt.answered = true
        }
        switch attempt.decision ?? .skip {
        case .skip:
            return nil
        case .replace where attempt.answered || !destination.hasLanded(name):
            return (name, true)
        case .keepBoth, .replace:
            return (try await destination.freeName(in: [], for: name), false)
        }
    }

    /// Gets `source` to `target`; nil when it is there. Otherwise what has turned out to be there.
    private func land(_ source: RemoteItem, at target: String, replacing: Bool, attempt: inout Attempt,
                      count: PasteCount) async throws(RemoteError) -> RemoteItem? {
        if engine.move, !attempt.renameRefused {
            switch await put(source.path, at: target, replacing: replacing) {
            case .done: return nil
            case .taken(let there): return there
            case .failed(let error, let renaming):
                guard renaming, Self.mayBeAnotherDisk(error) else { throw error }
                attempt.renameRefused = true
                if isStopped { throw .cancelled }
            }
        }
        if engine.move, attempt.tree == nil {
            progress.setIndeterminate(true)
            attempt.tree = try await tree(of: source)
        }
        if attempt.staged == nil, let copier {
            switch try await copyOnServer(source, to: target, replacing: replacing, with: copier, count: count) {
            case .done:
                return nil
            case .destinationTaken:
                guard let there = try await fs.itemIfThere(target) else { throw .alreadyExists(path: target) }
                return there
            case .failed(let message):
                throw .other(message)
            case .sourceMissing(let message):
                // Commands see another tree here: this item goes through the Mac.
                guard try await fs.itemIfThere(source.path) != nil else { throw .other(message) }
            case .noCommands:
                self.copier = nil
                await copier.onRefused()
            }
        }
        let staged: Staged
        if let ready = attempt.staged {
            staged = ready
        } else {
            staged = try await stage(source, tree: attempt.tree, for: target, count: count)
            attempt.staged = staged
            if isStopped { throw .cancelled }
        }
        switch await put(staged.path, at: target, replacing: replacing) {
        case .done: return nil
        case .taken(let there): return there
        case .failed(let error, _): throw error
        }
    }

    /// Servers give no reason of its own for a rename to another disk: SFTP reports a plain failure
    /// (a missing right has a code), FTP only a refusal. `error` must be the answer to that rename.
    private static func mayBeAnotherDisk(_ error: RemoteError) -> Bool {
        switch error {
        case .other, .serverRefused(action: .rename, _, _, _): true
        default: false
        }
    }

    // MARK: Renaming

    /// In the job's own task: a cancel stops it as long as the server was not asked to rename.
    private func put(_ path: String, at target: String, replacing: Bool) async -> PastePut {
        do throws(RemoteError) {
            return try await withTurn(at: target) { waited in
                // Somebody has just written the file: "Replace" was not said about what is there now.
                await PastePutting(path: path, target: target, replacing: replacing && !waited, fs: fs, engine: engine).run()
            }
        } catch {
            return .failed(error, renaming: false)
        }
    }

    /// Runs `body` while no editor writes at `path` or in it; `waited`: one did just before. A cancel
    /// ends the wait. `body` must not ask for another turn.
    private func withTurn<T: Sendable>(
        at path: String, _ body: (_ waited: Bool) async throws(RemoteError) -> T
    ) async throws(RemoteError) -> T {
        guard let turns = engine.turns else { return try await body(false) }
        guard let turn = await turns.turns.takeUnlessCancelled(server: turns.server, path: path) else { throw .cancelled }
        let result: Result<T, RemoteError>
        do throws(RemoteError) {
            if isStopped { throw .cancelled }
            result = .success(try await body(turn.waited))
        } catch {
            result = .failure(error)
        }
        await turns.turns.end(turn)
        return try result.get()
    }

    // MARK: Copying on the server

    private func copyOnServer(_ source: RemoteItem, to target: String, replacing: Bool, with copier: ServerCopier,
                              count: PasteCount) async throws(RemoteError) -> ServerCopy.Outcome {
        let temporary = PasteEngine.temporaryPath(nextTo: target)
        let size = source.kind == .file ? Int64(clamping: source.size ?? 0) : 0
        count.start(size, watching: true)
        progress.setIndeterminate(size == 0)
        let fs = self.fs, interval = engine.sizeInterval
        let watcher = size == 0 ? nil : Task {
            while true {
                try await Task.sleep(for: interval)
                if let size = try? await fs.stat(temporary).size { count.watched(size) }
            }
        }
        defer {
            watcher?.cancel()
            progress.setIndeterminate(true)
        }
        do throws(RemoteError) {
            let outcome = try await copier.copy(source.path, temporary, target, replacing)
            count.stopWatching(complete: outcome == .done)
            switch outcome {
            case .failed, .sourceMissing: await engine.leave(unfinished(temporary))
            case .done, .destinationTaken, .noCommands: break
            }
            return outcome
        } catch {
            count.stopWatching(complete: false)
            // After a cancel the server removes the copy; when the connection goes, it may not learn
            // of that for long.
            if error != .cancelled || progress.stop == .connectionLost { await engine.leave(unfinished(temporary)) }
            throw error
        }
    }

    private func unfinished(_ path: String) -> PasteLeftover { .unfinished(path, of: engine.job) }

    // MARK: Copying through this Mac

    /// Copies `source` (as in `tree`, if that is known) to a temporary name next to `target`, with its
    /// permissions.
    private func stage(_ source: RemoteItem, tree known: PasteTree?, for target: String, count: PasteCount) async throws(RemoteError) -> Staged {
        switch source.kind {
        case .symlink: throw .other(PasteEngine.linkMessage)
        case .other: throw .notRegularFile(source.path)
        case .file, .directory: break
        }
        progress.noteGoesThroughMac()
        progress.setIndeterminate(true)
        let tree: PasteTree
        if let known { tree = known } else { tree = try await self.tree(of: source) }
        var left: [(relative: [String], message: String)] = []
        for (relative, item) in tree.entries {
            switch item.kind {
            case .file, .directory: break
            case .symlink: left.append((relative, PasteEngine.linkMessage))
            case .other: left.append((relative, RemoteError.notRegularFile(item.path).userMessage))
            }
        }
        if left.first?.relative.isEmpty == true { throw .other(left[0].message) }
        count.start(tree.size)
        progress.setIndeterminate(tree.size == 0)
        defer { progress.setIndeterminate(true) }

        let temporary = PasteEngine.temporaryPath(nextTo: target)
        var closed: [(path: String, permissions: Permissions)] = []
        do throws(RemoteError) {
            for (relative, item) in tree.streamable {
                let path = relative.reduce(temporary, RemotePath.join)
                guard item.kind == .directory else {
                    let size = try await stream(item, to: path, count: count)
                    // A move compares the whole source again.
                    if !engine.move, let listed = item.size, listed != size, try await self.size(of: item) != size {
                        left.append((relative, PasteEngine.changedMessage))
                    }
                    continue
                }
                try await fs.mkdir(path)
                guard let mode = item.permissions.map({ $0.mode & 0o777 }) else { continue }
                // At once, so that nobody else looks in meanwhile; what the owner may not do, last.
                try await setPermissions(Permissions(mode: mode | 0o700), of: path)
                if mode | 0o700 != mode { closed.append((path, Permissions(mode: mode))) }
            }
            for (path, permissions) in closed.reversed() { try await setPermissions(permissions, of: path) }
        } catch {
            await engine.leave(unfinished(temporary))
            throw error
        }
        return Staged(path: temporary, left: left)
    }

    private func tree(of source: RemoteItem) async throws(RemoteError) -> PasteTree {
        try await PasteWalk(fs: fs, resolves: engine.move, isStopped: { self.isStopped }).tree(of: look(at: source))
    }

    /// `item` as it is now. Asked for in one way each time: a listing may have coarser dates than `stat`.
    private func look(at item: RemoteItem) async throws(RemoteError) -> RemoteItem {
        if item.kind == .file || item.kind == .directory { return try await stat(item) }
        // `stat` has no date for a link.
        guard let siblings = try await contents(RemotePath.parent(item.path)) else { return try await stat(item) }
        guard let found = siblings[ExactText(RemotePath.lastName(item.path))] else { throw .notFound(path: item.path) }
        return found
    }

    /// nil when the file is gone or the server does not say.
    private func size(of file: RemoteItem) async throws(RemoteError) -> UInt64? {
        do throws(RemoteError) {
            return try await fs.stat(file.path).size
        } catch {
            if error == .connectionLost || error == .cancelled { throw error }
            return nil
        }
    }

    /// Not every server can set permissions; the copy is no less complete without.
    private func setPermissions(_ permissions: Permissions, of path: String) async throws(RemoteError) {
        do throws(RemoteError) {
            try await fs.chmod(path, permissions)
        } catch .connectionLost {
            throw .connectionLost
        } catch .cancelled {
            throw .cancelled
        } catch {}
    }

    /// Copies one file into the new file `path`, in a transfer slot. Returns its size.
    private func stream(_ file: RemoteItem, to path: String, count: PasteCount) async throws(RemoteError) -> UInt64 {
        let fs = self.fs, slots = engine.slots, pairOpening = engine.pairOpening, job = engine.job.id
        let small = fs.opensManySmallFiles && (file.size ?? 0) <= UInt64(TransferEngine.smallFile)
        let permissions = file.permissions.map { Permissions(mode: $0.mode & 0o777) }
        guard await slots.acquire(small: small, job: job) else { throw .cancelled }
        var holdsSlot = true
        defer { if holdsSlot { slots.release(small: small) } }

        let (reader, writer) = try await slots.opening(
            small: small, job: job, retries: fs.opensManySmallFiles, holdsSlot: &holdsSlot, isStopped: { isStopped }
        ) { () async throws(RemoteError) in
            guard await pairOpening.acquire(small: false, job: job) else { throw .cancelled }
            defer { pairOpening.release(small: false) }
            return try await fs.openToCopy(file.path, to: path, permissions: permissions)
        }
        var size: UInt64 = 0
        var failure: RemoteError?
        do throws(RemoteError) {
            while true {
                if isStopped { throw .cancelled }
                let block = try await reader.read(maxLength: TransferEngine.blockSize)
                if block.isEmpty { break }
                try await writer.write(block)
                size += UInt64(block.count)
                count.add(block.count)
            }
        } catch {
            failure = error
        }
        await reader.close()
        do throws(RemoteError) {
            // Also after a failure: closes the handle. Only its success means that all is written.
            try await writer.close()
        } catch {
            if failure == nil { failure = error }
        }
        if let failure { throw failure }
        // The server's umask may have taken bits away.
        if let permissions { try await setPermissions(permissions, of: path) }
        return size
    }

    // MARK: The source of a move

    /// Deletes what has been copied: the entries of `tree`, the source before it was copied. They stay
    /// when a part was left out (`isWhole == false`), when `copy` does not have all of them, or when
    /// the source is not the same any more.
    private func removeSource(_ source: RemoteItem, tree: PasteTree, copy: String, isWhole: Bool) async throws(RemoteError) {
        let notRemoved = PasteEngine.notRemovedMessage(source.name)
        progress.setIndeterminate(true)
        do throws(RemoteError) {
            if isStopped { throw .cancelled }
            guard isWhole, !tree.hasLinkShownAsFolder else { return progress.fail(source.name, notRemoved) }
            // Commands may see another tree than the file system: "done" is no proof.
            guard try await isCopied(tree, at: copy) else {
                return progress.fail(source.name, PasteEngine.notTheSameMessage(source.name))
            }
            let isRemoved = try await withTurn(at: source.path) { _ throws(RemoteError) in
                guard try await self.tree(of: source).isUnchanged(since: tree) else { return false }
                try await tree.remove(from: source.path, on: fs, isStopped: { self.isStopped })
                return true
            }
            if !isRemoved { progress.fail(source.name, notRemoved) }
        } catch {
            var text = notRemoved + " " + error.userMessage
            switch await remains(of: source) {
            case .nothing: return
            case .unknown: break
            case .names(let names):
                let shown = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? ", …" : "")
                if !names.isEmpty { text += " " + loc("Still in the old place: \(shown)") }
            }
            progress.fail(source.name, text)
            if error == .cancelled || error == .connectionLost { throw error }
        }
    }

    private func isCopied(_ tree: PasteTree, at copy: String) async throws(RemoteError) -> Bool {
        do throws(RemoteError) {
            let there = try await PasteWalk(fs: fs, resolves: true, isStopped: { self.isStopped }).tree(of: fs.stat(copy))
            return tree.isCopied(in: there)
        } catch {
            if error == .connectionLost || error == .cancelled { throw error }
            return false
        }
    }

    private enum Remains: Sendable {
        case nothing, unknown
        /// What a folder still has; empty for a file.
        case names([String])
    }

    private func remains(of source: RemoteItem) async -> Remains {
        let fs = self.fs
        // A task of its own: this is asked after a cancel too.
        return await Task { () -> Remains in
            do throws(RemoteError) {
                guard let item = try await fs.itemIfThere(source.path) else { return .nothing }
                guard item.kind == .directory else { return .names([]) }
                return .names(try await fs.list(source.path).map(\.name).sorted(by: TransferPlanner.finderOrder))
            } catch {
                return .unknown
            }
        }.value
    }
}
