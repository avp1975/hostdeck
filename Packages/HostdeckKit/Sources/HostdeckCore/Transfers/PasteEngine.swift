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

/// Something a paste left in the target folder under a name of its own (`.hostdeck-<UUID>`).
struct PasteLeftover: Sendable {
    enum Kind: Sendable {
        /// A copy that is not wanted (any more). `closedFolders`: folders in it, outer ones first,
        /// that have got permissions which keep them from being emptied.
        case unfinished(closedFolders: [String])
        /// The old file of a replacement, set aside while the new one takes the name `original`.
        case setAside(original: String)
    }

    let id = UUID()
    let path: String
    let kind: Kind

    /// Does nothing when it is gone already.
    @concurrent
    func clear(on fs: RemoteFileSystem) async throws(RemoteError) {
        guard let item = try await fs.itemIfThere(path) else { return }
        switch kind {
        case .unfinished(let closedFolders):
            for folder in closedFolders { try? await fs.chmod(folder, Permissions(mode: 0o700)) }
            try await fs.delete(item)
        case .setAside(let original):
            if try await fs.itemIfThere(original) == nil {
                try await fs.rename(path, to: original)
            } else {
                try await fs.remove(path)
            }
        }
    }
}

extension RemoteFileSystem {
    /// `stat`, or nil when nothing is there.
    fileprivate func itemIfThere(_ path: String) async throws(RemoteError) -> RemoteItem? {
        do {
            return try await stat(path)
        } catch .notFound {
            return nil
        }
    }
}

/// Copies or moves files and folders of one server into another of its folders.
///
/// - Items go one after another; one that fails does not stop the others, a lost connection does.
/// - A move renames. Where that is not possible (another disk) the item is copied, and its source is
///   deleted once the copy is complete.
/// - A copy is made by the server itself (`copier`). Where it runs no commands, the data goes
///   through this Mac block by block, never to its disk; links cannot be made that way, so they are
///   left out and reported, and a move then keeps the whole source.
/// - Every copy is made under a temporary name in the target folder and renamed when it is complete.
/// - A taken name is asked about, except for a copy into the folder the item is in («name copy»).
///   A file can be replaced; a folder is never replaced or merged.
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
    let ask: @Sendable (ConflictQuestion) async -> ConflictAnswer?
    /// Hands over what is to be removed from the server.
    let leave: @MainActor @Sendable (PasteLeftover) -> Void

    static var intoItselfMessage: String { loc("A folder cannot be pasted into itself.") }
    static var linkMessage: String { loc("Not copied: links cannot be copied through this Mac.") }

    static func notRemovedMessage(_ name: String) -> String {
        loc("“\(name)” was copied but could not be removed from its old place.")
    }

    @concurrent
    func run(fs: RemoteFileSystem) async -> TransferEngine.Outcome {
        await PasteRun(self, fs: fs).run()
    }

    /// A name nobody else uses, next to `path`.
    fileprivate static func temporaryPath(nextTo path: String) -> String {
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

/// A folder with all it has, or a single file, as it was listed.
private struct PasteTree {
    /// Folders before what is in them; `relative` is empty for the pasted item itself.
    var entries: [(relative: [String], item: RemoteItem)] = []
    /// Links and special files, which cannot be copied through the Mac.
    var left: [(relative: [String], message: String)] = []

    var size: Int64 {
        entries.reduce(0) { $1.item.kind == .file ? $0 + Int64(clamping: $1.item.size ?? 0) : $0 }
    }

    /// Whether the same names are there, and the files have the same sizes and dates.
    func isSame(as other: PasteTree) -> Bool {
        left.count == other.left.count && entries.count == other.entries.count
            && zip(entries, other.entries).allSatisfy { a, b in
                a.relative.map(ExactText.init) == b.relative.map(ExactText.init) && a.item.kind == b.item.kind
                    && (a.item.kind != .file || (a.item.size == b.item.size && a.item.modified == b.item.modified))
            }
    }
}

/// What became of an attempt to give an item its name.
private enum PastePut: Sendable {
    case done
    /// Something is there that was not when the name was chosen.
    case taken(RemoteItem)
    case failed(RemoteError)
}

/// Renames `path` (of `kind`) to `target`.
///
/// Never over something that is there: `rename` refuses that. An SFTP server overlooks a broken link
/// when it renames anything but a regular file, so that is looked for right before. A file to be
/// replaced is set aside first and removed when the new one has its name.
private struct PastePutting: Sendable {
    let path: String
    let kind: RemoteItemKind
    let target: String
    let replacing: Bool
    let fs: RemoteFileSystem
    let leave: @MainActor @Sendable (PasteLeftover) -> Void

    func run() async -> PastePut {
        var aside: PasteLeftover?
        do throws(RemoteError) {
            if replacing || kind != .file, let there = try await fs.itemIfThere(target) {
                guard replacing, !there.opensAsFolder else { return .taken(there) }
                aside = try await setAside()
            }
            try await fs.rename(path, to: target)
        } catch {
            if let aside { await bringBack(aside, after: error) }
            if case .alreadyExists = error, let there = try? await fs.itemIfThere(target) { return .taken(there) }
            return .failed(error)
        }
        if let aside {
            do { try await fs.remove(aside.path) } catch { await leave(aside) }
        }
        return .done
    }

    private func setAside() async throws(RemoteError) -> PasteLeftover {
        let old = PasteLeftover(path: PasteEngine.temporaryPath(nextTo: target), kind: .setAside(original: target))
        do throws(RemoteError) {
            try await fs.rename(target, to: old.path)
        } catch {
            if error == .connectionLost || error == .timeout { await leave(old) }  // it may have worked
            throw error
        }
        return old
    }

    private func bringBack(_ aside: PasteLeftover, after error: RemoteError) async {
        do throws(RemoteError) {
            if error == .connectionLost { throw error }
            try await fs.rename(aside.path, to: target)
        } catch {
            await leave(aside)
        }
    }
}

/// One job at work. Used by the job's task only.
private final class PasteRun {
    /// A complete copy under its temporary name.
    private struct Staged {
        let path: String
        let tree: PasteTree
        let closedFolders: [String]
        /// As many bytes were read of each file as its listing says it has.
        let hasListedSizes: Bool

        var leftover: PasteLeftover { PasteLeftover(path: path, kind: .unfinished(closedFolders: closedFolders)) }
    }

    /// How far one item has come; kept while a name for it is looked for again.
    private struct Attempt {
        var decision: ConflictDecision?
        /// The person gave that answer for this very item.
        var answered = false
        var renameRefused = false
        var staged: Staged?
    }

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
        progress.setPlan(totalBytes: UInt64(planned.reduce(0, +)), fileCount: engine.items.count, skipped: [])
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
        do throws(RemoteError) {
            while true {
                guard let (name, replacing) = try await chooseName(
                    for: source, isInItsFolder: isInItsFolder, remaining: remaining, attempt: &attempt)
                else {
                    if let staged = attempt.staged { await engine.leave(staged.leftover) }
                    return
                }
                if isStopped { throw .cancelled }
                let target = RemotePath.join(folder, name)
                if let there = try await land(source, at: target, replacing: replacing, attempt: &attempt, count: count) {
                    destination.found(there)
                    continue
                }
                destination.landed(name, source)
                progress.fileTransferred()
                break
            }
        } catch {
            if let staged = attempt.staged { await engine.leave(staged.leftover) }
            throw error
        }
        for (relative, message) in attempt.staged?.tree.left ?? [] {
            progress.fail(([source.name] + relative).joined(separator: "/"), message)
        }
        if engine.move, attempt.renameRefused {
            try await removeSource(source, streamed: attempt.staged)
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
        if attempt.decision == nil { attempt.decision = decisionForAll }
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
        case .replace where attempt.answered || !destination.isOwn(in: [], name):
            return (name, true)
        case .keepBoth, .replace:
            return (try await destination.freeName(in: [], for: name), false)
        }
    }

    /// Gets `source` to `target`; nil when it is there. Otherwise what has turned out to be there.
    private func land(_ source: RemoteItem, at target: String, replacing: Bool, attempt: inout Attempt,
                      count: PasteCount) async throws(RemoteError) -> RemoteItem? {
        if engine.move, !attempt.renameRefused {
            switch await put(source.path, kind: source.kind, at: target, replacing: replacing) {
            case .done: return nil
            case .taken(let there): return there
            case .failed(let error):
                guard Self.mayBeAnotherDisk(error) else { throw error }
                attempt.renameRefused = true
                if isStopped { throw .cancelled }
            }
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
            case .noCommands:
                self.copier = nil
                await copier.onRefused()
            }
        }
        let staged: Staged
        if let ready = attempt.staged {
            staged = ready
        } else {
            staged = try await stage(source, for: target, count: count)
            attempt.staged = staged
            if isStopped { throw .cancelled }
        }
        switch await put(staged.path, kind: source.kind, at: target, replacing: replacing) {
        case .done: return nil
        case .taken(let there): return there
        case .failed(let error): throw error
        }
    }

    /// Servers give no reason of its own for a rename to another disk: SFTP reports a plain failure
    /// (a missing right has a code), FTP only a refusal.
    private static func mayBeAnotherDisk(_ error: RemoteError) -> Bool {
        switch error {
        case .other, .serverRefused(action: .rename, _, _): true
        default: false
        }
    }

    // MARK: Renaming

    /// Runs to its end once begun, also when the job is cancelled.
    private func put(_ path: String, kind: RemoteItemKind, at target: String, replacing: Bool) async -> PastePut {
        let putting = PastePutting(path: path, kind: kind, target: target, replacing: replacing, fs: fs, leave: engine.leave)
        return await Task { await putting.run() }.value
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
            if case .failed = outcome { await engine.leave(Self.unfinished(temporary)) }
            return outcome
        } catch {
            count.stopWatching(complete: false)
            // After a cancel the server removes the copy; when the connection goes, it may not learn
            // of that for long.
            if error != .cancelled || progress.stop == .connectionLost { await engine.leave(Self.unfinished(temporary)) }
            throw error
        }
    }

    private static func unfinished(_ path: String, closedFolders: [String] = []) -> PasteLeftover {
        PasteLeftover(path: path, kind: .unfinished(closedFolders: closedFolders))
    }

    // MARK: Copying through this Mac

    /// Copies `source` to a temporary name next to `target`, with its permissions.
    private func stage(_ source: RemoteItem, for target: String, count: PasteCount) async throws(RemoteError) -> Staged {
        switch source.kind {
        case .symlink: throw .other(PasteEngine.linkMessage)
        case .other: throw .notRegularFile(source.path)
        case .file, .directory: break
        }
        progress.noteGoesThroughMac()
        progress.setIndeterminate(true)
        let tree = try await walk(source)
        count.start(tree.size)
        progress.setIndeterminate(tree.size == 0)
        defer { progress.setIndeterminate(true) }

        let temporary = PasteEngine.temporaryPath(nextTo: target)
        var closed: [(path: String, permissions: Permissions)] = []
        var hasListedSizes = true
        do throws(RemoteError) {
            for (relative, item) in tree.entries {
                let path = relative.reduce(temporary, RemotePath.join)
                guard item.kind == .directory else {
                    let size = try await stream(item, to: path, count: count)
                    if let listed = item.size, listed != size { hasListedSizes = false }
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
            await engine.leave(Self.unfinished(temporary, closedFolders: closed.map(\.path)))
            throw error
        }
        return Staged(path: temporary, tree: tree, closedFolders: closed.map(\.path), hasListedSizes: hasListedSizes)
    }

    private func walk(_ source: RemoteItem) async throws(RemoteError) -> PasteTree {
        var tree = PasteTree()
        try await walk(source, relative: [], into: &tree)
        return tree
    }

    /// A folder that cannot be listed ends the walk: the copy would lack what is in it.
    private func walk(_ item: RemoteItem, relative: [String], into tree: inout PasteTree) async throws(RemoteError) {
        if isStopped { throw .cancelled }
        switch item.kind {
        case .symlink:
            tree.left.append((relative, PasteEngine.linkMessage))
        case .other:
            tree.left.append((relative, RemoteError.notRegularFile(item.path).userMessage))
        case .file:
            tree.entries.append((relative, item))
        case .directory:
            tree.entries.append((relative, item))
            for child in try await fs.list(item.path).sorted(by: { TransferPlanner.finderOrder($0.name, $1.name) }) {
                try await walk(child, relative: relative + [child.name], into: &tree)
            }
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

    /// Deletes what has been copied. `streamed`: the copy, if it went through this Mac. If the source
    /// is not the same any more, or a part was left out, it stays: the copy does not have all of it.
    private func removeSource(_ source: RemoteItem, streamed: Staged?) async throws(RemoteError) {
        let notRemoved = PasteEngine.notRemovedMessage(source.name)
        do throws(RemoteError) {
            if isStopped { throw .cancelled }
            if let streamed {
                guard streamed.tree.left.isEmpty, streamed.hasListedSizes,
                      try await isUnchanged(source, since: streamed.tree) else {
                    progress.fail(source.name, notRemoved)
                    return
                }
            }
            try await fs.delete(source)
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

    private func isUnchanged(_ source: RemoteItem, since tree: PasteTree) async throws(RemoteError) -> Bool {
        let siblings = try await contents(RemotePath.parent(source.path))
        let now: RemoteItem
        if let siblings {
            guard let listed = siblings[ExactText(source.name)] else { throw .notFound(path: source.path) }
            now = listed
        } else {
            now = try await stat(source)
        }
        return try await walk(now).isSame(as: tree)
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
