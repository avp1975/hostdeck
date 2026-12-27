import Citadel
import Foundation
import HostdeckCore
import NIOCore
import Synchronization

/// `RemoteFileSystem` over the connection's Citadel `SFTPClient` (SFTP v3).
///
/// Every request leases the current client from `SFTPClientPool`, which retires it after a
/// bounded number of listings (Citadel leaks one server handle per `listDirectory`) or when its
/// channel dies, and opens a new one for the next request.
///
/// Citadel's client has no `lstat`/`readlink`, so:
/// - `list` takes the `lstat` attributes that READDIR returns and stats symlinks for their target;
/// - `stat` detects a symlink by comparing `realpath(path)` with `realpath(parent)/name`.
public final class SFTPFileSystem: RemoteFileSystem {
    public static let defaultRecycleAfter = 256

    public let user: String
    public var opensManySmallFiles: Bool { true }
    let pool: SFTPClientPool<SFTPClient>
    /// Shared by the file streams opened here.
    let flight = SFTPFlightControl()

    init(user: String, recycleAfter: Int = SFTPFileSystem.defaultRecycleAfter,
         open: @escaping @Sendable () async throws -> SFTPClient) {
        self.user = user
        self.pool = SFTPClientPool(recycleAfter: recycleAfter, open: open)
    }

    /// Runs `body` with a leased client; errors are mapped for `action` on `path`.
    func withClient<T: Sendable>(
        listing: Bool = false, action: RemoteAction, path: String,
        _ body: @Sendable (SFTPClient) async throws -> T
    ) async throws(RemoteError) -> T {
        do { return try await pool.withClient(listing: listing, body) } catch {
            throw Self.map(error, action: action, path: path, user: user)
        }
    }

    /// Opens the first client now, so that a refused SFTP subsystem surfaces at `fileSystem()`.
    func warmUp() async throws(RemoteError) {
        try await withClient(action: .list, path: ".") { _ in }
    }

    /// One cheap request on the current client (`realpath /`), for keepalive. It is not a
    /// listing, so it does not count towards the recycling budget; a dead client is replaced
    /// by the pool first, so it fails only when the server does not answer.
    func keepAlive() async throws(RemoteError) {
        _ = try await withClient(action: .list, path: "/") { try await $0.getRealPath(atPath: "/") }
    }

    public func home() async throws(RemoteError) -> String {
        try await withClient(action: .list, path: ".") { try await $0.getRealPath(atPath: ".") }
    }

    public func list(_ path: String) async throws(RemoteError) -> [RemoteItem] {
        try await contents(of: path).items
    }

    public func contents(of path: String) async throws(RemoteError) -> RemoteListing {
        try Self.requireAbsolute(path)
        let (entries, isComplete) = try await listing(path, action: .list)
        var items: [RemoteItem] = []
        items.reserveCapacity(entries.count)
        var links: [Int] = []
        for entry in entries {
            let item = Self.item(entry, in: path)
            if case .symlink = item.kind { links.append(items.count) }
            items.append(item)
        }
        if !links.isEmpty {
            for (index, target) in try await targetKinds(of: links.map { items[$0].path }) {
                items[links[index]].kind = .symlink(target: target)
            }
        }
        return RemoteListing(items: items, isIncomplete: !isComplete)
    }

    public func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        try Self.requireAbsolute(path)
        var attributes: SFTPFileAttributes?
        do {
            attributes = try await withClient(action: .list, path: path) { try await $0.getAttributes(at: path) }
        } catch {
            guard case .notFound = error else { throw error }
            attributes = nil  // may still be a broken symlink
        }
        let name = Self.lastComponent(path)
        let isLink: Bool
        do { isLink = try await isSymlink(path, action: .list) } catch {
            // realpath also fails for a path that does not exist at all.
            if attributes == nil, case .notFound = error { throw .notFound(path: path) }
            throw error
        }
        if isLink {
            return RemoteItem(path: path, name: name, kind: .symlink(target: attributes.map { Self.kind(mode: $0.permissions) }))
        }
        guard let attributes else { throw .notFound(path: path) }
        return RemoteItem(
            path: path, name: name, kind: Self.kind(mode: attributes.permissions),
            size: attributes.size, modified: attributes.accessModificationTime?.modificationTime,
            permissions: attributes.permissions.map(Self.permissions))
    }

    /// `SSH_FX_NO_SUCH_FILE` also comes for a link into a folder that is missing: only the listing shows that the link
    /// itself is there. If there is no such folder to list, that is to be asked about it.
    public func isMissing(_ path: String, parent: RemoteListing?) async throws(RemoteError) -> Bool {
        do {
            _ = try await stat(path)
            return false
        } catch .notFound {}
        guard path != "/" else { return false }
        let name = ExactText(Self.lastComponent(path)), folder = RemotePath.parent(path)
        let listing: RemoteListing
        do {
            listing = if let parent { parent } else { try await contents(of: folder) }
        } catch .notFound {
            return try await isMissing(folder, parent: nil)
        }
        return !listing.isIncomplete && !listing.items.contains { ExactText($0.name) == name }
    }

    /// A request that needs a new SFTP session waits for that. The one of the held lease stays open.
    public func holding<T: Sendable>(
        _ body: @escaping @Sendable (any RemoteHold) async throws(RemoteError) -> T) async throws(RemoteError) -> T {
        do { return try await pool.withLease { try await body(SFTPHeldClient(self, $0)) } } catch {
            throw Self.map(error, action: .list, path: "/", user: user)
        }
    }

    /// `SSH_FXP_STAT` follows links.
    public func file(behind path: String) async throws(RemoteError) -> RemoteItem {
        try Self.requireAbsolute(path)
        return Self.file(try await withClient(action: .list, path: path) { try await $0.getAttributes(at: path) }, at: path)
    }

    fileprivate static func file(_ attributes: SFTPFileAttributes, at path: String) -> RemoteItem {
        RemoteItem(path: path, name: lastComponent(path), kind: kind(mode: attributes.permissions),
                   size: attributes.size, modified: attributes.accessModificationTime?.modificationTime,
                   permissions: attributes.permissions.map(permissions))
    }

    public func realpath(_ path: String) async throws(RemoteError) -> String {
        try Self.requireAbsolute(path)
        return try await withClient(action: .list, path: path) { try await $0.getRealPath(atPath: path) }
    }

    public func mkdir(_ path: String) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        do {
            try await withClient(action: .mkdir, path: RemotePath.parent(path)) { try await $0.createDirectory(atPath: path) }
        } catch {
            if case .other = error, await exists(path) { throw .alreadyExists(path: path) }
            throw error
        }
    }

    public func rename(_ from: String, to: String) async throws(RemoteError) {
        try Self.requireAbsolute(from)
        try Self.requireAbsolute(to)
        do {
            try await withClient(action: .rename, path: from) { client in
                if Task.isCancelled { throw RemoteError.cancelled }  // while a client was opened
                try await client.rename(at: from, to: to)
            }
        } catch {
            if case .other = error, await exists(to) { throw .alreadyExists(path: to) }
            throw error
        }
    }

    public func delete(_ item: RemoteItem) async throws(RemoteError) {
        try Self.requireAbsolute(item.path)  // fail closed: never resolved against the SFTP cwd
        if item.kind == .directory {
            // Guard against a stale item: a path that is now a symlink is removed as a link.
            // Fails closed: if the check itself fails, nothing is deleted.
            if try await isSymlink(item.path, action: .delete) {
                try await remove(item.path)
            } else {
                try await deleteTree(item.path)
            }
        } else {
            try await remove(item.path)
        }
    }

    public func chmod(_ path: String, _ p: Permissions) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        var attributes = SFTPFileAttributes()
        attributes.permissions = UInt32(p.mode)
        try await withClient(action: .chmod, path: path) { [attributes] in
            try await $0.setAttributes(at: path, to: attributes)
        }
    }

    /// The protocol sets both dates of a file at once, so the date of the last access becomes the same. It has 32 bits
    /// without a sign for each: other dates cannot be set.
    public func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool {
        try Self.requireAbsolute(path)
        return try await withClient(action: .write, path: path) { try await Self.setModified(path, date, on: $0) }
    }

    static func setModified(_ path: String, _ date: Date, on client: SFTPClient) async throws -> Bool {
        guard let seconds = UInt32(exactly: date.timeIntervalSince1970.rounded(.down)) else { return false }
        let whole = Date(timeIntervalSince1970: TimeInterval(seconds))
        var attributes = SFTPFileAttributes()
        attributes.accessModificationTime = .init(accessTime: whole, modificationTime: whole)
        do {
            try await client.setAttributes(at: path, to: attributes)
            return true
        } catch let status as SFTPMessage.Status where status.errorCode == .unsupportedOperation {
            return false
        }
    }

    // MARK: Helpers

    /// Every path must be absolute: a relative one would be resolved against the SFTP session's
    /// working directory, which is not the folder the user sees.
    static func requireAbsolute(_ path: String) throws(RemoteError) {
        guard RemotePath.isAbsolute(path) else {
            throw .other(loc("The path “\(path)” is not absolute — the operation was not performed."))
        }
    }

    /// Directory entries without `.`/`..` and whatever else is no name (`RemotePath.isEntryName`). `isComplete`: there
    /// was nothing else. Counts towards the pool's recycling budget.
    private func listing(_ path: String, action: RemoteAction) async throws(RemoteError) -> (entries: [SFTPPathComponent], isComplete: Bool) {
        try await withClient(listing: true, action: action, path: path) { client in
            let listed = try await client.listDirectory(atPath: path)
                .flatMap(\.components)
                .map { entry in
                    guard Self.kind(entry) == .directory else { return entry }
                    return SFTPPathComponent(filename: String(Substring(RemotePath.folderName(entry.filename.utf8))),
                                             longname: entry.longname, attributes: entry.attributes)
                }
                .filter { $0.filename != "." && $0.filename != ".." }
            let entries = listed.filter { RemotePath.isEntryName($0.filename) }
            return (entries, entries.count == listed.count)
        }
    }

    /// Depth-first; entries come with `lstat` attributes, so symlinks (also to directories) are
    /// removed as links and never entered. The first error stops the walk and is thrown as is.
    /// Every listing goes through the pool, so the client can be recycled between directories.
    private func deleteTree(_ path: String) async throws(RemoteError) {
        for entry in try await listing(path, action: .delete).entries {
            let child = RemotePath.join(path, entry.filename)
            if Self.kind(entry) == .directory {
                try await deleteTree(child)
            } else {
                try await remove(child)
            }
        }
        try await removeEmptyFolder(path)
    }

    /// One file or symlink; a directory fails (SFTP REMOVE does not remove directories).
    public func remove(_ path: String) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        try await withClient(action: .delete, path: path) { try await $0.remove(at: path) }
    }

    public func removeEmptyFolder(_ path: String) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        try await withClient(action: .delete, path: path) { try await $0.rmdir(at: path) }
    }

    func exists(_ path: String) async -> Bool {
        (try? await withClient(action: .list, path: path) { try await $0.getAttributes(at: path) }) != nil
    }

    /// Whether the last component of an absolute path is a symlink: `realpath` resolves it, so the
    /// result differs from the resolved parent joined with the name. Any failure is thrown (mapped
    /// for `action`), never read as "not a link"; so is a relative path.
    private func isSymlink(_ path: String, action: RemoteAction) async throws(RemoteError) -> Bool {
        try Self.requireAbsolute(path)
        let name = Self.lastComponent(path)
        guard name != "/", name != ".", name != ".." else { return false }
        let parentPath = RemotePath.parent(path)
        async let resolved = withClient(action: action, path: path) { try await $0.getRealPath(atPath: path) }
        async let resolvedParent = withClient(action: action, path: parentPath) { try await $0.getRealPath(atPath: parentPath) }
        do {
            let (real, parent) = try await (resolved, resolvedParent)
            return ExactText(real) != ExactText(RemotePath.join(parent, name))
        } catch let error as RemoteError {
            throw error
        } catch {
            throw Self.map(error, action: action, path: path, user: user)
        }
    }

    /// Stat (following links) each path, a few requests in flight at a time; failure → nil target.
    private func targetKinds(of paths: [String]) async throws(RemoteError) -> [(Int, RemoteItemKind?)] {
        let pool = self.pool
        let results = await withTaskGroup(of: (Int, Result<RemoteItemKind, Error>).self) { group in
            var next = 0
            func enqueue() {
                let index = next, path = paths[index]
                next += 1
                group.addTask {
                    do {
                        let attributes = try await pool.withClient { try await $0.getAttributes(at: path) }
                        return (index, .success(Self.kind(mode: attributes.permissions)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            while next < min(paths.count, 16) { enqueue() }
            var results: [(Int, Result<RemoteItemKind, Error>)] = []
            for await result in group {
                results.append(result)
                if next < paths.count { enqueue() }
            }
            return results
        }
        var kinds: [(Int, RemoteItemKind?)] = []
        for (index, result) in results {
            switch result {
            case .success(let kind): kinds.append((index, kind))
            case .failure(let error):
                let mapped = Self.map(error, action: .list, path: paths[index], user: user)
                if mapped == .connectionLost { throw mapped }
                kinds.append((index, nil))
            }
        }
        return kinds
    }

    private static func lastComponent(_ path: String) -> String {
        RemotePath.lastName(path)
    }

    static func item(_ entry: SFTPPathComponent, in directory: String) -> RemoteItem {
        let attributes = entry.attributes
        let (owner, group) = ownerAndGroup(entry.longname)
        return RemoteItem(
            path: RemotePath.join(directory, entry.filename), name: entry.filename, kind: kind(entry),
            size: attributes.size, modified: attributes.accessModificationTime?.modificationTime,
            permissions: attributes.permissions.map(permissions), owner: owner, group: group)
    }

    static func kind(_ entry: SFTPPathComponent) -> RemoteItemKind {
        entryKind(mode: entry.attributes.permissions, longname: entry.longname)
    }

    /// Kind of a READDIR entry. A link if either the mode or an `ls -l` style `longname` says so:
    /// a server that puts `stat` (not `lstat`) attributes into READDIR still must not make the
    /// delete walk enter a linked directory. Without a mode, the `longname` type letter decides.
    static func entryKind(mode: UInt32?, longname: String) -> RemoteItemKind {
        let typeLetter = lsTypeLetter(longname)
        if typeLetter == "l" { return .symlink(target: nil) }
        if mode != nil { return kind(mode: mode) }
        switch typeLetter {
        case "d": return .directory
        case "-": return .file
        default: return .other
        }
    }

    /// The type letter of an `ls -l` mode field (`drwxr-xr-x` → `d`), nil if `longname` is not one.
    private static func lsTypeLetter(_ longname: String) -> Character? {
        guard let field = longname.split(separator: " ", maxSplits: 1).first, field.count >= 10,
              let type = field.first, "-dlcbps".contains(type),
              field.dropFirst().prefix(9).allSatisfy({ "rwxsStT-".contains($0) }) else { return nil }
        return type
    }

    static func kind(mode: UInt32?) -> RemoteItemKind {
        guard let mode else { return .other }
        switch mode & 0o170000 {
        case 0o040000: return .directory
        case 0o100000: return .file
        case 0o120000: return .symlink(target: nil)
        default: return .other
        }
    }

    static func permissions(_ mode: UInt32) -> Permissions {
        Permissions(mode: UInt16(truncatingIfNeeded: mode & 0o7777))
    }

    /// Fields 3 and 4 of an `ls -l` style line: `drwxr-xr-x  2 owner group  4096 Nov 19 17:05 name`.
    static func ownerAndGroup(_ longname: String) -> (String?, String?) {
        let fields = longname.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
        guard fields.count == 5, lsTypeLetter(longname) != nil,
              fields[1].allSatisfy(\.isNumber) else { return (nil, nil) }
        return (String(fields[2]), String(fields[3]))
    }

    static func map(_ error: Error, action: RemoteAction, path: String, user: String) -> RemoteError {
        switch error {
        case let error as RemoteError:
            return error
        case let error as SFTPOpenFailed:
            if case .connectionLost = map(error.underlying, action: action, path: path, user: user) {
                return .connectionLost
            }
            return .other(loc("The server did not open an SFTP session."))
        case let status as SFTPMessage.Status:
            switch status.errorCode {
            case .noSuchFile: return .notFound(path: path)
            case .permissionDenied: return .permissionDenied(action: action, path: path, user: user)
            case .noConnection, .connectionLost: return .connectionLost
            default:
                let detail = status.message.isEmpty ? status.errorCode.debugDescription : status.message
                return .other(loc("SFTP error (\(path)): \(detail)."))
            }
        case SFTPError.connectionClosed:
            return .connectionLost
        case ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed, ChannelError.eof, ChannelError.outputClosed:
            return .connectionLost
        case let error as IOError where [ECONNRESET, EPIPE].contains(error.errnoCode):
            return .connectionLost
        default:
            return .other(loc("SFTP error (\(path))."))
        }
    }
}

/// The file system with one client that somebody has leased. Changes go to that client at once; a look may need a new one
/// first, which is over before the change is asked for.
final class SFTPHeldClient: RemoteHold {
    private let fs: SFTPFileSystem
    private let client: SFTPClient
    let hadToWait: Bool
    /// The answer to the last request, if that was for one item.
    private let last = Mutex<(path: String, attributes: SFTPFileAttributes)?>(nil)

    init(_ fs: SFTPFileSystem, _ lease: SFTPLease) {
        self.fs = fs
        client = lease.client
        hadToWait = lease.hadToWait
    }

    func lastAskedFor(_ path: String) -> SFTPFileAttributes? {
        last.withLock { $0 }.flatMap { ExactText($0.path) == ExactText(path) ? $0.attributes : nil }
    }

    /// The library has no `SSH_FXP_LSTAT`.
    var nameQuestion: RemoteNameQuestion { get async { .followsLinks } }

    func named(_ path: String) async throws(RemoteError) -> RemoteNamedItem {
        do throws(RemoteError) {
            return .item(try await file(behind: path))
        } catch {
            if error == .cancelled || error == .connectionLost || error == .timeout { throw error }
            return .unclear
        }
    }

    func contents(of path: String) async throws(RemoteError) -> RemoteListing {
        last.withLock { $0 = nil }
        return try await fs.contents(of: path)
    }

    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        last.withLock { $0 = nil }
        return try await fs.stat(path)
    }

    func file(behind path: String) async throws(RemoteError) -> RemoteItem {
        last.withLock { $0 = nil }
        let attributes = try await asking(.list, path) { try await $0.getAttributes(at: path) }
        last.withLock { $0 = (path, attributes) }
        return SFTPFileSystem.file(attributes, at: path)
    }

    func remove(_ path: String) async throws(RemoteError) {
        try await asking(.delete, path) { try await $0.remove(at: path) }
    }

    func removeEmptyFolder(_ path: String) async throws(RemoteError) {
        try await asking(.delete, path) { try await $0.rmdir(at: path) }
    }

    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool {
        try await asking(.write, path) { try await SFTPFileSystem.setModified(path, date, on: $0) }
    }

    /// Asks the client that is held.
    private func asking<T: Sendable>(_ action: RemoteAction, _ path: String,
                                     _ work: (SFTPClient) async throws -> T) async throws(RemoteError) -> T {
        try SFTPFileSystem.requireAbsolute(path)
        do { return try await work(client) } catch {
            throw SFTPFileSystem.map(error, action: action, path: path, user: fs.user)
        }
    }
}
