import Foundation
import Synchronization

/// One file of a comparison on its way to the other folder.
struct SyncTransfer: Sendable {
    let run: SyncRun
    let entry: SyncEntry
    /// Another file that is transferred has the same name except for letter case.
    let hasSimilar: Bool

    /// What it replaces, as it was compared; nil for a new file.
    var replaced: ExistingItem? {
        guard entry.action != .add else { return nil }
        return switch run.direction {
        case .toServer:
            ExistingItem(isFolder: false, size: entry.server?.size, modified: entry.server?.modified, listed: entry.listed, behind: entry.behind)
        case .toMac:
            ExistingItem(isFolder: false, size: entry.mac?.size, modified: entry.mac?.modified, onMac: entry.onMac)
        }
    }

    /// Looks at the folder, together with others that need the same look, before a connection is held for the file.
    func prepare(_ fs: RemoteFileSystem, _ number: Int) async throws(RemoteError) {
        try await run.prepare(entry, SyncRun.Connection(fs: fs, number: number))
    }

    /// Right before the server is asked to open the file: throws `.alreadyExists` when what is there is not what was
    /// compared. `held`: the connection that the file is opened over.
    func look(_ held: any RemoteLooks, _ number: Int) async throws(RemoteError) {
        guard try await run.mayBeWritten(entry, run.held(held, number),
                                         hasSimilar: hasSimilar) else {
            throw .alreadyExists(path: run.path(entry.destination))
        }
    }

    /// Whether the place on the Mac is still as it was compared.
    func mayBePlaced() -> Bool { run.mayBePlaced(entry) }

    func place(_ temporary: URL, at url: URL) throws(LocalFileError) {
        let changed = LocalFileError(SyncRun.changedMessage)
        guard mayBePlaced() else { throw changed }
        do {
            try run.local.moveItem(temporary, to: url, replacing: replaced != nil)
        } catch {
            throw error.reason == .alreadyExists ? changed : error
        }
    }
}

/// What a job does of a comparison, and the looks it takes at both folders right before it changes anything: a file that
/// is not the one that was compared is neither written over nor deleted.
///
/// A folder is listed again when the last look at it is older than `freshness`, came over an earlier connection, or when
/// another upload of the app has begun or ended there since. A path counts only while each folder in it is a real one: a
/// link that has taken its place leads somewhere else.
///
/// Right before a file is replaced or deleted the server is asked for that one file as well, where it can be. Where it
/// cannot, and the connection that the change is made over had to be waited for, however shortly, only looks at the folder
/// count that were taken with the connection in hand.
final class SyncRun: Sendable {
    static var changedMessage: String { loc("Changed after the comparison, so it was left as it is.") }
    static var maybeElsewhereMessage: String { loc("It may still be in the other folder, so it was not deleted.") }
    static var nothingDeletedMessage: String { loc("Nothing was deleted, because not everything was transferred.") }
    static var notTransferredMessage: String { loc("The file was not transferred. Compare the folders again.") }

    static var maybeDeletedMessage: String { loc("The connection was lost during the deletion, so it is not known whether the file was deleted. Compare the folders again.") }

    static let freshness: Duration = .seconds(10)

    struct Connection: Sendable {
        var fs: any RemoteLooks
        var number: Int
        /// It is held for a change that follows, so nobody else's call may be waited for: that call may need this very
        /// connection.
        var isHeld = false
        /// Of the last look before it was obtained; 0 when it was there at once.
        var obtained = 0
        /// Only looks after this one count.
        var after = 0
    }

    enum Deletion: Sendable { case deleted, changed, maybeElsewhere, maybeDeleted }

    let direction: SyncDirection
    let transfers: [SyncEntry], deletions: [SyncEntry]
    let local: LocalFileSystem
    private let mac: URL, server: String
    private let sourceIsEmpty: Bool
    /// The dates of the server's listings can be compared with those that it gives for single files.
    private let hasExactDates: Bool
    /// The connection of the comparison: another server gets nothing.
    private let since: Int
    private let localPaths: LocalPathRegistry
    private let link: TransferLink
    private let uploads: UploadPaths.Watch
    /// How many uploads of the app write to a path of the server.
    private let uploadCount: @Sendable (String) -> Int
    private let trash: @Sendable (URL) throws -> Void

    private struct Look: Sendable {
        let listing: RemoteListing
        let at: ContinuousClock.Instant
        let connection: Int
        private let items: [ExactText: [RemoteItem]]
        private let folded: Set<String>

        init(_ listing: RemoteListing, at: ContinuousClock.Instant, connection: Int) {
            self.listing = listing
            self.at = at
            self.connection = connection
            items = Dictionary(grouping: listing.items) { ExactText($0.name) }
            folded = Set(listing.items.map { LocalPathRegistry.fold($0.name) })
        }

        /// More than one only when the listing cannot be right.
        subscript(name: String) -> [RemoteItem] { items[ExactText(name)] ?? [] }
        /// Something has this name, perhaps in another letter case or spelling.
        func hasSimilar(_ name: String) -> Bool { folded.contains(LocalPathRegistry.fold(name)) }
        /// The name may be there without being listed.
        func mayLack(_ name: String) -> Bool {
            listing.isIncomplete || (listing.mayHideDotNames && name.utf8.first == UInt8(ascii: "."))
        }
    }

    private typealias Answer = FirstResult<Result<Look, RemoteError>>

    private struct State {
        /// Listings of the server's folders, by path, from the moment they are asked for.
        var looks: [ExactText: (at: ContinuousClock.Instant, connection: Int, uploads: Int, serial: Int, answer: Answer)] = [:]
        /// That of the last look.
        var serial = 0
        /// Folders of the server that this job has made.
        var made: [ExactText: ContinuousClock.Instant] = [:]
        /// Folders that the server, when it is the source, does not have.
        var missing: [ExactText: (at: ContinuousClock.Instant, connection: Int, uploads: Int)] = [:]
        /// The names in folders of the Mac, folded.
        var names: [String: (at: ContinuousClock.Instant, names: Set<String>)] = [:]
    }

    private let state = Mutex(State())

    /// nil when `comparison` is not one of these two folders.
    init?(_ comparison: FolderComparison, chosen: Set<SyncEntry.ID>, mac: URL, server: String, local: LocalFileSystem,
          localPaths: LocalPathRegistry, link: TransferLink, uploads: UploadPaths.Watch, uploadCount: @escaping @Sendable (String) -> Int,
          trash: @escaping @Sendable (URL) throws -> Void) {
        guard let origin = comparison.origin, ExactText(origin.server) == ExactText(server),
              ExactText(Self.text(origin.mac)) == ExactText(Self.text(mac)) else { return nil }
        direction = comparison.direction
        let entries = comparison.entries.filter { chosen.contains($0.id) }
        transfers = entries.filter { $0.action == .add || $0.action == .replace || $0.action == .newerAtDestination }
        deletions = entries.filter { $0.action == .delete }
        sourceIsEmpty = comparison.sourceIsEmpty
        hasExactDates = !comparison.comparesSizesOnly
        since = origin.connection
        self.mac = mac
        self.server = server
        self.local = local
        self.localPaths = localPaths
        self.link = link
        self.uploads = uploads
        self.uploadCount = uploadCount
        self.trash = trash
    }

    private static func text(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    var destinationName: String { direction == .toServer ? RemotePath.lastName(server) : mac.lastPathComponent }

    func path(_ relative: [String]) -> String { relative.reduce(server) { RemotePath.join($0, $1) } }

    private func url(_ relative: [String]) -> URL {
        relative.reduce(mac) { $0.appending(component: $1, directoryHint: .notDirectory) }
    }

    /// A connection that is held for a change, right after it was obtained.
    fileprivate func held(_ fs: any RemoteLooks, _ number: Int) -> Connection {
        let obtained = fs.hadToWait ? state.withLock { $0.serial } : 0
        return Connection(fs: fs, number: number, isHeld: true, obtained: obtained, after: obtained)
    }

    private func isFresh(_ at: ContinuousClock.Instant) -> Bool { at.duration(to: link.timing.now()) <= Self.freshness }

    // MARK: What is transferred

    /// The chosen files, each after the folders above it.
    func plan() -> TransferPlan {
        var plan = TransferPlan(), folders: Set<ExactText> = []
        var similar: [String: Int] = [:]
        func key(_ entry: SyncEntry) -> String { LocalPathRegistry.fold(entry.destination.joined(separator: "/")) }
        for entry in transfers where !entry.isFolder { similar[key(entry), default: 0] += 1 }
        for entry in transfers {
            if entry.action == .add {
                for depth in 1..<(entry.destination.count + (entry.isFolder ? 1 : 0)) {
                    let folder = Array(entry.destination.prefix(depth))
                    guard folders.insert(ExactText(folder.joined(separator: "/"))).inserted else { continue }
                    plan.add(.init(relative: folder, source: "", isFolder: true))
                }
            }
            guard !entry.isFolder else { continue }
            let settled = SyncTransfer(run: self, entry: entry, hasSimilar: similar[key(entry), default: 0] > 1)
            switch direction {
            case .toServer:
                plan.add(.init(relative: entry.destination, source: url(entry.relative).path(percentEncoded: false), isFolder: false,
                               size: entry.mac?.size ?? 0, modified: entry.mac?.modified, permissions: entry.onMac?.permissions,
                               settled: settled))
            case .toMac:
                plan.add(.init(relative: entry.destination, source: path(entry.relative), isFolder: false,
                               size: entry.server?.size ?? 0, modified: entry.server?.modified, settled: settled))
            }
        }
        return plan
    }

    /// Makes the folder at the destination, unless it is there.
    func makeFolder(_ relative: [String]) async throws(RemoteError) {
        switch direction {
        case .toServer:
            try await link.repeating(since: since) { [self] fs, number async throws(RemoteError) in
                try await makeFolder(relative, fs, Connection(fs: fs, number: number))
            }
        case .toMac:
            do {
                try makeFolderOnMac(relative)
            } catch {
                throw .other(error.message)
            }
        }
    }

    private func makeFolder(_ relative: [String], _ fs: RemoteFileSystem, _ connection: Connection) async throws(RemoteError) {
        let changed = RemoteError.other(Self.changedMessage)
        let parent = Array(relative.dropLast()), path = path(relative)
        guard let name = relative.last, let look = try await folder(parent, connection) else { throw changed }
        switch try await kind(of: name, in: parent, look, connection) {
        case .directory?: return
        case nil: break
        default: throw changed
        }
        // A folder in another letter case, which the server takes for this one, was not compared with it.
        if look.hasSimilar(name) {
            guard try await isFree(path, connection) else { throw changed }
        }
        var isNew = true
        do throws(RemoteError) {
            try await fs.mkdir(path)
        } catch .alreadyExists {
            guard try await connection.fs.stat(path).kind == .directory else { throw changed }
            isNew = false
        }
        let now = link.timing.now(), count = uploads.changes(in: path)
        let empty = Answer()
        empty.resolve(.success(Look(RemoteListing(items: []), at: now, connection: connection.number)))
        state.withLock { s in
            s.made[ExactText(path)] = now
            s.serial += 1
            s.looks[ExactText(path)] = isNew ? (now, connection.number, count, s.serial, empty) : nil
        }
    }

    private func makeFolderOnMac(_ relative: [String]) throws(LocalFileError) {
        let changed = LocalFileError(Self.changedMessage), url = url(relative)
        guard areFoldersOnMac(Array(relative.dropLast())) else { throw changed }
        func isThere() throws(LocalFileError) -> Bool {
            do throws(LocalFileError) {
                guard try local.attributes(url).kind == .directory else { throw changed }
                return true
            } catch {
                guard error.reason == .notFound else { throw error }
                return false
            }
        }
        guard try !isThere() else { return }
        do throws(LocalFileError) {
            try local.createDirectory(url)
        } catch {
            guard error.reason == .alreadyExists, try isThere() else { throw error }
        }
    }

    /// Whether what is at the place of `entry` on the server is still what was compared, and no other upload of
    /// the app is about to change it. That of `entry` itself has claimed the path already.
    /// `hasSimilar`: the look must show an earlier file of this job, too.
    func mayBeWritten(_ entry: SyncEntry, _ connection: Connection, hasSimilar: Bool) async throws(RemoteError) -> Bool {
        guard let name = entry.destination.last else { return false }
        let path = path(entry.destination)
        if entry.action != .add {
            guard try await isAsCompared(entry, connection, anew: hasSimilar) else { return false }
        } else {
            var connection = connection
            // The server is asked for the name when the file is opened, and refuses one that is there.
            if await nameQuestion(connection) != .none { connection.after = 0 }
            guard let folder = try await folder(Array(entry.destination.dropLast()), connection, anew: hasSimilar),
                  folder[name].isEmpty else { return false }
            if folder.mayLack(name) || folder.hasSimilar(name) {
                guard try await isFree(path, connection) else { return false }
            }
        }
        return uploadCount(path) <= 1
    }

    func prepare(_ entry: SyncEntry, _ connection: Connection) async throws(RemoteError) {
        _ = try await folder(Array(entry.destination.dropLast()), connection)
    }

    func mayBePlaced(_ entry: SyncEntry) -> Bool {
        guard entry.action == .add else { return isAsComparedOnMac(entry) }
        guard areFoldersOnMac(Array(entry.destination.dropLast())) else { return false }
        do {
            _ = try local.attributes(url(entry.destination))
            return false
        } catch {
            return error.reason == .notFound
        }
    }

    // MARK: Looks at the server

    /// A listing of the folder; nil when it is not there, or something else is in its place or above it.
    /// `anew`: also when the last one is not old.
    private func folder(_ relative: [String], _ connection: Connection, anew: Bool = false) async throws(RemoteError) -> Look? {
        if let name = relative.last {
            let parent = Array(relative.dropLast())
            guard let look = try await folder(parent, connection),
                  try await kind(of: name, in: parent, look, connection) == .directory else { return nil }
        }
        do throws(RemoteError) {
            return try await look(path(relative), connection, anew: anew)
        } catch .notFound {
            return nil
        }
    }

    /// What `name` in the folder `parent` is; nil when there is nothing.
    private func kind(of name: String, in parent: [String], _ look: Look, _ connection: Connection) async throws(RemoteError) -> RemoteItemKind? {
        let found = look[name], path = path(parent + [name])
        guard found.isEmpty else { return found.count == 1 ? found[0].kind : .other }
        if let made = state.withLock({ $0.made[ExactText(path)] }), made >= look.at { return .directory }
        guard look.mayLack(name) else { return nil }
        do throws(RemoteError) {
            return try await connection.fs.stat(path).kind
        } catch .notFound {
            return nil
        }
    }

    /// Several files that need the same listing wait for one, unless they hold a connection.
    private func look(_ path: String, _ connection: Connection, anew: Bool) async throws(RemoteError) -> Look {
        while true {
            let key = ExactText(path), now = link.timing.now(), count = uploads.changes(in: path)
            let (answer, isMine) = state.withLock { s -> (Answer, Bool) in
                if !anew, let known = s.looks[key], known.connection == connection.number, known.serial > connection.after, known.uploads == count,
                   known.at.duration(to: now) <= Self.freshness, !connection.isHeld || known.answer.current != nil {
                    return (known.answer, false)
                }
                // Those of large trees would add up.
                if s.looks.count >= 256 { s.looks = s.looks.filter { $0.value.at.duration(to: now) <= Self.freshness } }
                let new = Answer()
                s.serial += 1
                s.looks[key] = (now, connection.number, count, s.serial, new)
                return (new, true)
            }
            guard !isMine else { return try await ask(path, connection, at: now, answer) }
            switch await answer.value() {
            case .success(let look): return look
            case .failure(let error):
                // Whoever asked was stopped, which says nothing about this file.
                guard error == .cancelled, !Task.isCancelled else { throw error }
            }
        }
    }

    private func ask(_ path: String, _ connection: Connection, at now: ContinuousClock.Instant,
                     _ answer: Answer) async throws(RemoteError) -> Look {
        let key = ExactText(path)
        do throws(RemoteError) {
            let look = Look(try await connection.fs.contents(of: path).withNamesOnly, at: now, connection: connection.number)
            answer.resolve(.success(look))
            return look
        } catch {
            state.withLock { if $0.looks[key]?.answer === answer { $0.looks[key] = nil } }
            answer.resolve(.failure(error))
            throw error
        }
    }

    private func isFree(_ path: String, _ connection: Connection) async throws(RemoteError) -> Bool {
        do throws(RemoteError) {
            _ = try await connection.fs.stat(path)
            return false
        } catch .notFound {
            return true
        }
    }

    private func nameQuestion(_ connection: Connection) async -> RemoteNameQuestion {
        hasExactDates ? await connection.fs.nameQuestion : .none
    }

    /// First as the folder is listed, then as the server says when it is asked for the file: that comes last, so that
    /// nothing is between the answer and the change. A deletion needs a listing also where that question follows links.
    private func isAsCompared(_ entry: SyncEntry, _ connection: Connection, isDeletion: Bool = false,
                              anew: Bool = false) async throws(RemoteError) -> Bool {
        guard let was = entry.listed else { return false }
        let question = await nameQuestion(connection), suffices = question == .exact || (question == .followsLinks && !isDeletion)
        var first = connection
        if suffices { first.after = 0 }
        guard try await isListed(entry, was, first, anew) else { return false }
        let path = path(entry.destination)
        guard was.kind == .file, was.size != nil else {
            guard let behind = entry.behind else { return false }
            do throws(RemoteError) {
                return Self.isSame(try await connection.fs.file(behind: path), behind)
            } catch .notFound {
                return false
            }
        }
        if question != .none {
            switch try await connection.fs.named(path) {
            case .unclear: return false
            case .item(let now):
                guard now.kind == .file else { return false }
                if let isSame = Self.isSameFile(now, listed: was) { return isSame }
            case .notUnderstood: break
            }
        }
        // It did not help, so the look has to be as new as without it.
        guard suffices, connection.obtained > 0 else { return true }
        return try await isListed(entry, was, connection, anew)
    }

    /// Dates are compared as they are listed: those of single files may be more exact.
    private func isListed(_ entry: SyncEntry, _ was: RemoteItem, _ connection: Connection, _ anew: Bool) async throws(RemoteError) -> Bool {
        guard let folder = try await folder(Array(entry.destination.dropLast()), connection, anew: anew) else { return false }
        let found = folder[was.name]
        return found.count == 1 && Self.isSame(found[0], was)
    }

    /// nil: one of them says too little. A listing and the answer about one file may give the same date with and without
    /// the fraction of a second, which is left out or rounded.
    private static func isSameFile(_ now: RemoteItem, listed was: RemoteItem) -> Bool? {
        guard let size = now.size, let wasSize = was.size, let date = now.modified, let wasDate = was.modified else { return nil }
        guard size == wasSize else { return false }
        let a = date.timeIntervalSince1970, b = wasDate.timeIntervalSince1970
        return a.rounded(.down) == b.rounded(.down) || a == b.rounded() || b == a.rounded()
    }

    private static func isSame(_ now: RemoteItem, _ was: RemoteItem) -> Bool {
        now.kind == was.kind && now.size == was.size && now.modified == was.modified
    }

    // MARK: Looks at the Mac

    private func areFoldersOnMac(_ relative: [String]) -> Bool {
        var url = mac
        for name in relative {
            url.append(component: name, directoryHint: .notDirectory)
            guard (try? local.attributes(url))?.kind == .directory else { return false }
        }
        return true
    }

    private func isAsComparedOnMac(_ entry: SyncEntry) -> Bool {
        guard let was = entry.onMac, areFoldersOnMac(Array(entry.destination.dropLast())),
              let now = try? local.attributes(url(entry.destination)) else { return false }
        return now.kind == was.kind && now.size == was.size && now.modified == was.modified
    }

    // MARK: Whether the source has it after all

    /// false only when it is certain that the source does not have `relative`: a listing may have been cut short, a disk
    /// may have been ejected. Then nothing is deleted for its sake.
    private func sourceMayHave(_ relative: [String], _ fs: RemoteFileSystem, _ connection: Connection) async throws(RemoteError) -> Bool {
        for depth in relative.indices {
            let at = Array(relative.prefix(depth)), name = relative[depth], path = path(at + [name])
            let isLast = depth == relative.count - 1
            let count = uploads.changes(below: path)
            if let missing = state.withLock({ $0.missing[ExactText(path)] }), missing.connection == connection.number,
               missing.uploads == count, isFresh(missing.at) {
                return false
            }
            guard let look = try await folder(at, connection), depth > 0 || !look.listing.items.isEmpty else { return true }
            let found = look[name]
            if found.count == 1, found[0].kind == .directory, !isLast { continue }
            guard !look.hasSimilar(name), !look.mayLack(name),
                  try await fs.isMissing(path, parent: look.listing) else { return true }
            // The answer had to wait for a connection, and the listing is old by now.
            if !isFresh(look.at) { return try await !fs.isMissing(path, parent: nil) }
            // Everything in a missing folder is missing.
            if !isLast { state.withLock { $0.missing[ExactText(path)] = (look.at, look.connection, count) } }
            return false
        }
        return true
    }

    private func sourceOnMacMayHave(_ relative: [String]) -> Bool {
        var url = mac
        for (depth, name) in relative.enumerated() {
            guard let names = names(in: url), depth > 0 || !names.isEmpty else { return true }
            url.append(component: name, directoryHint: .notDirectory)
            do throws(LocalFileError) {
                guard try local.attributes(url).kind == .directory, depth < relative.count - 1 else { return true }
            } catch {
                return error.reason != .notFound || names.contains(LocalPathRegistry.fold(name))
            }
        }
        return true
    }

    /// nil when the folder cannot be read, or is not there.
    private func names(in folder: URL) -> Set<String>? {
        let key = folder.path(percentEncoded: false), now = link.timing.now()
        guard let kind = (try? local.attributes(folder))?.kind, kind == .directory || kind == .symlink(target: .directory) else { return nil }
        if let known = state.withLock({ $0.names[key] }), isFresh(known.at) { return known.names }
        guard let names = try? local.list(folder) else { return nil }
        let folded = Set(names.map(LocalPathRegistry.fold))
        state.withLock { s in
            if s.names.count >= 256 { s.names = s.names.filter { isFresh($0.value.at) } }
            s.names[key] = (now, folded)
        }
        return folded
    }

    // MARK: Deleting

    /// Deletes one file at the destination, if it is the one that was compared and the source does not have it. A
    /// deletion that has begun is waited for also when the job is stopped.
    func delete(_ entry: SyncEntry) async throws(RemoteError) -> Deletion {
        guard !sourceIsEmpty else { return .maybeElsewhere }
        switch direction {
        case .toServer:
            let asked = Asked()
            return try await link.repeating(since: since) { [self] fs, number async throws(RemoteError) in
                try await prepare(entry, Connection(fs: fs, number: number))
                return try await fs.holding { [self] held throws(RemoteError) in
                    try await deleteOnServer(entry, held, self.held(held, number), asked)
                }
            }
        case .toMac:
            guard try await !serverMayHave(entry.relative) else { return .maybeElsewhere }
            if Task.isCancelled { throw .cancelled }
            let url = url(entry.destination)
            guard entry.onMac?.kind == .file, isAsComparedOnMac(entry), !localPaths.isHeld(url) else { return .changed }
            do {
                try trash(url)
            } catch {
                throw .other((error as? LocalFileError)?.message ?? error.localizedDescription)
            }
            return .deleted
        }
    }

    /// Whether the server was asked to delete a file: the answer may get lost with the connection.
    private final class Asked: Sendable {
        private let state = Mutex(false)
        var isSet: Bool { state.withLock { $0 } }
        func set() { state.withLock { $0 = true } }
    }

    private func deleteOnServer(_ entry: SyncEntry, _ held: any RemoteHold, _ connection: Connection, _ asked: Asked) async throws(RemoteError) -> Deletion {
        guard entry.listed?.kind == .file, let name = entry.destination.last else { return .changed }
        if asked.isSet {
            // A look from before that still shows the file.
            guard let folder = try await folder(Array(entry.destination.dropLast()), connection, anew: true) else { return .changed }
            // A listing that may lack the name does not show that the file is gone.
            if folder[name].isEmpty { return folder.mayLack(name) ? .maybeDeleted : .deleted }
        }
        let path = path(entry.destination), isElsewhere = sourceOnMacMayHave(entry.relative)
        guard try await isAsCompared(entry, connection, isDeletion: true), uploadCount(path) == 0 else { return .changed }
        guard !isElsewhere else { return .maybeElsewhere }
        if Task.isCancelled { throw .cancelled }
        let wasAsked = asked.isSet
        asked.set()
        do throws(RemoteError) {
            try await Self.uninterrupted { () async throws(RemoteError) in try await held.remove(path) }
            return .deleted
        } catch .notFound {
            return wasAsked ? .deleted : .changed
        }
    }

    private static func uninterrupted(_ work: @escaping @Sendable () async throws(RemoteError) -> Void) async throws(RemoteError) {
        try await Task { () -> Result<Void, RemoteError> in
            do throws(RemoteError) { return .success(try await work()) } catch { return .failure(error) }
        }.value.get()
    }

    /// Only the connection can fail here: any other answer that is not clear means that the server may have it.
    private func serverMayHave(_ relative: [String]) async throws(RemoteError) -> Bool {
        do throws(RemoteError) {
            return try await link.repeating(since: since) { [self] fs, number async throws(RemoteError) in
                try await sourceMayHave(relative, fs, Connection(fs: fs, number: number))
            }
        } catch {
            if error == .cancelled || error == .connectionLost { throw error }
            return true
        }
    }

    /// The folders above `deleted` that the deletions may have left empty, the deepest first.
    static func foldersAbove(_ deleted: [SyncEntry]) -> [(relative: [String], destination: [String])] {
        var seen: Set<ExactText> = [], folders: [(relative: [String], destination: [String])] = []
        for entry in deleted {
            for depth in stride(from: entry.destination.count - 1, to: 0, by: -1) {
                let folder = Array(entry.destination.prefix(depth))
                guard seen.insert(ExactText(folder.joined(separator: "/"))).inserted else { break }
                folders.append((Array(entry.relative.prefix(depth)), folder))
            }
        }
        return folders.enumerated().sorted {
            ($1.element.destination.count, $0.offset) < ($0.element.destination.count, $1.offset)
        }.map(\.element)
    }

    /// Removes a folder at the destination that is empty and that the source does not have. One that stays is no failure.
    func removeIfEmpty(_ relative: [String], _ destination: [String]) async throws(RemoteError) {
        do throws(RemoteError) {
            switch direction {
            case .toServer:
                try await link.repeating(since: since) { [self] fs, number async throws(RemoteError) in
                    try await fs.holding { [self] held throws(RemoteError) in
                        let connection = self.held(held, number)
                        guard let look = try await folder(destination, connection, anew: true), look.listing.items.isEmpty,
                              !look.listing.isIncomplete, !sourceOnMacMayHave(relative) else { return }
                        if Task.isCancelled { throw .cancelled }
                        let path = path(destination)
                        try await Self.uninterrupted { () async throws(RemoteError) in try await held.removeEmptyFolder(path) }
                    }
                }
            case .toMac:
                guard try await !serverMayHave(relative), areFoldersOnMac(destination) else { return }
                if Task.isCancelled { throw .cancelled }
                try? local.removeEmptyFolder(url(destination))
            }
        } catch {
            if error == .cancelled || error == .connectionLost { throw error }
        }
    }
}
