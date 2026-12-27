import Foundation
import HostdeckCore
import Synchronization

/// How a connection lists folders. A command the server refused is not tried again on that connection
/// (`FTPControl.listCommand`).
enum FTPListCommand: Sendable {
    /// `MLSD`: machine-readable facts.
    case mlsd
    /// `LIST -a`: `ls -l` with hidden files.
    case listAll
    case list
}

/// `RemoteFileSystem` over the control connections of one `FTPConnectionPool`.
///
/// Several file systems may share a pool: the editors' one leases with `.interactive` priority, ahead of transfers.
///
/// Every operation leases one connection for its commands and returns it (a recursive delete leases per step, so
/// other users of a one-connection pool, the keepalive among them, get their turn in between); a file stream holds
/// its lease until it is closed. Paths are absolute: FTP has no `realpath`, and nothing relies on the server's
/// working directory, which `CWD` moves freely.
///
/// FTP cannot resolve symlinks: `stat` reports a link to a file as the file (size and date of the target, as
/// `SIZE`/`MDTM` give them), a link to a folder as a link with a folder behind it; `realpath` resolves folders
/// (`CWD` + `PWD`) and returns other paths as they are.
final class FTPFileSystem: RemoteFileSystem {
    static var chmodUnsupported: String { loc("The server does not support changing permissions over FTP.") }

    let user: String
    let pool: FTPConnectionPool
    /// How this file system's operations wait for a connection of the pool.
    let priority: FTPLeasePriority
    private let homePath: String
    /// What this file system has learned about the server, over whichever connection.
    private let learned = Mutex((readWithLIST: false, doesNotKnowMFMT: false))

    init(pool: FTPConnectionPool, user: String, home: String, priority: FTPLeasePriority = .normal) {
        self.pool = pool
        self.user = user
        self.priority = priority
        homePath = home
    }

    func home() async throws(RemoteError) -> String {
        homePath
    }

    // MARK: Listing

    func list(_ path: String) async throws(RemoteError) -> [RemoteItem] {
        try await contents(of: path).items
    }

    func contents(of path: String) async throws(RemoteError) -> RemoteListing {
        try Self.requireAbsolute(path)
        return try await withControl { control throws(RemoteError) in try await contents(of: path, on: control) }
    }

    fileprivate func contents(of path: String, on control: any FTPControlling) async throws(RemoteError) -> RemoteListing {
        var listing: RemoteListing
        do throws(RemoteError) {
            listing = try await self.listing(path, on: control)
        } catch {
            // Not there at all (`.notFound`), or there and refused (no read permission…): the server's words.
            guard case .serverRefused = error else { throw error }
            _ = try await stat(path, on: control)
            throw error
        }
        // Only links are looked into: entering a folder through one works, a link to a file (or nowhere) fails.
        for index in listing.items.indices {
            guard case .symlink = listing.items[index].kind else { continue }
            let entered = Self.isPositive(try await control.command("CWD", listing.items[index].path))
            listing.items[index].kind = .symlink(target: entered ? .directory : .file)
        }
        // Many servers are set up not to show them, whatever the command. One that is seen shows that this one is not.
        listing.mayHideDotNames = !listing.items.contains(where: \.isHidden)
        return listing
    }

    /// Replies that say the server does not know a command (or its option), rather than refusing it for this path.
    private static let notUnderstood: Set<Int> = [500, 501, 502, 504]

    /// The folder's entries (no `.`/`..`) with the connection's listing command: `MLSD` when the server has it,
    /// else `LIST -a`, else `LIST`. A command the server does not know is not used again on this connection; any
    /// other refusal is this folder's and is thrown (`.serverRefused`), as is a folder `CWD` does not enter.
    ///
    /// Two refusals are ambiguous. `501` to `MLSD` may mean "not a folder": only when `CWD` enters the path does it
    /// mean the server does not really have `MLSD`. `450`/`550` to `LIST -a` in a folder `CWD` entered may be a
    /// server that takes `-a` for a file name: that folder is listed once more with a bare `LIST`, and `LIST -a`
    /// stays in use (most folders list fine with it, hidden files included).
    ///
    /// A list whose data connection failed may lack its end, and nothing in it or in the server's `226` tells: it is
    /// asked for once more, and then the folder cannot be listed. The connection for the commands is not lost by that.
    private func listing(_ path: String, on control: any FTPControlling) async throws(RemoteError) -> RemoteListing {
        var command: FTPListCommand
        if let remembered = await control.listCommand {
            command = remembered
        } else {
            command = await control.features.mlsd ? .mlsd : .listAll
        }
        var bareRetry = false
        var wasCutOff = false
        while true {
            var refusal: FTPReply?
            let answer: (lines: [Data], isTruncated: Bool)?
            do throws(RemoteError) {
                answer = try await Self.download(bareRetry ? .list : command, path, on: control, refusal: &refusal)
            } catch {
                guard !bareRetry, let code = refusal?.code else { throw error }
                if command == .listAll, code == 450 || code == 550 {
                    bareRetry = true
                    continue
                }
                guard command != .list, Self.notUnderstood.contains(code) else { throw error }
                if command == .mlsd, code == 501, try await !Self.isPositive(control.command("CWD", path)) {
                    throw error
                }
                command = command == .mlsd ? .listAll : .list
                await control.useListCommand(command)
                continue
            }
            guard let (lines, isTruncated) = answer else {
                if wasCutOff { throw .other(Self.cutOffListing) }
                wasCutOff = true
                continue
            }
            if command != .mlsd { learned.withLock { $0.readWithLIST = true } }
            await control.settleCodec(sample: lines)
            var listing = switch command {
            case .mlsd: FTPListing.parseMLSD(lines, folder: path, codec: control.codec)
            case .listAll, .list: FTPListing.parseLIST(lines, folder: path, codec: control.codec, now: Date())
            }
            // Not an empty folder: a listing format Hostdeck does not read.
            if listing.items.isEmpty, listing.isIncomplete { throw .other(Self.unparseableListing) }
            if isTruncated { listing.isIncomplete = true }
            return listing
        }
    }

    /// `MLSD path`; `LIST` takes its argument as a file pattern (`[`, `*`, `?`), so for it the folder is entered with
    /// `CWD` and listed without one. `refusal`: the server's reply when it refused the listing command itself (not
    /// set when `CWD` was refused). nil: the data connection failed on the way. `isTruncated`: the server says that it
    /// has more than it sent.
    private static func download(_ command: FTPListCommand, _ path: String, on control: any FTPControlling,
                                 refusal: inout FTPReply?) async throws(RemoteError) -> (lines: [Data], isTruncated: Bool)? {
        if command != .mlsd {
            let cwd = try await control.command("CWD", path)
            guard isPositive(cwd) else {
                throw .serverRefused(action: .list, path: path, reply: cwd.text.isEmpty ? unreadable : cwd.text)
            }
        }
        let channel: FTPDataChannel
        do throws(RemoteError) {
            channel = command == .mlsd
                ? try await control.openData("MLSD", path)
                : try await control.openData("LIST", command == .listAll ? "-a" : nil)
        } catch {
            guard case let .serverRefused(_, _, reply, _) = error else { throw error }
            // `lastRefusal` is this `openData`'s: it is reset when `openData` starts.
            refusal = await control.lastRefusal
            throw .serverRefused(action: .list, path: path, reply: reply)
        }
        var data = Data()
        let final: FTPReply
        do throws(RemoteError) {
            while true {
                let chunk: Data
                do throws(RemoteError) {
                    chunk = try await channel.read(maxLength: 65536)
                } catch {
                    if Task.isCancelled || error == .timeout || error == .cancelled { throw error }
                    if case .refused(let refusal) = await channel.finishAfterLoss(keepsControl: true) { throw refusal }
                    if Task.isCancelled { throw .cancelled }
                    guard await control.isOpen else { throw .connectionLost }
                    return nil
                }
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            final = try await channel.finish()
        } catch {
            await channel.abort()
            // `LIST` went without the path (the folder was entered with `CWD`): the refusal names the folder.
            if case let .serverRefused(action, _, reply, _) = error {
                throw .serverRefused(action: action, path: path, reply: reply)
            }
            throw error
        }
        // vsftpd: «226 Transfer done (but failed to open directory).» for a folder it may enter but not read.
        if data.isEmpty, command != .mlsd, saysFailed(final.text) {
            throw .serverRefused(action: .list, path: path, reply: unreadable)
        }
        // Pure-FTPd ends a list at a number of files that is set there: "226 Output truncated to 10000 matches".
        return (data.split(separator: 0x0A).map { Data($0) }, saysTruncated(final.text))
    }

    /// Pure-FTPd can be built with messages in other languages.
    private static func saysTruncated(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["trunca", "tronq", "troncat", "beschr"].contains { t.contains($0) }
    }

    private static var unreadable: String { loc("no permission to view") }
    private static var unparseableListing: String { loc("Could not parse the server's file listing.") }

    private static var cutOffListing: String {
        loc("The connection for the list of files was cut off, so the list may be incomplete.")
    }

    private static func saysFailed(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["fail", "unable", "can't", "cannot"].contains { t.contains($0) }
    }

    // MARK: Stat

    /// `.createNew` is a `stat` before `STOR`.
    var createsExclusively: Bool { false }
    /// `LIST` leaves out the seconds, or the time of day, and does not say in which time zone the rest is.
    var listsExactDates: Bool { learned.withLock { !$0.readWithLIST } }
    /// `rename` looks for the new name with the same `stat` that anybody else would use.
    var renameRefusesTaken: Bool { true }
    /// Each open file has a connection to itself.
    var filesAtOnce: Int? { get async { await pool.mostConnections } }
    /// `APPE`; how much of an upload has arrived is only known from the size.
    var onlyAppends: Bool { true }

    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        try Self.requireAbsolute(path)
        return try await withControl { control throws(RemoteError) in try await stat(path, on: control) }
    }

    /// `MLST` when the server has it, with `SIZE` for a file whose size it does not tell; else `SIZE` + `MDTM` (a file),
    /// else `CWD` (a folder), else the entry in the parent's listing; `.notFound` when none of them finds it.
    fileprivate func stat(_ path: String, on control: any FTPControlling) async throws(RemoteError) -> RemoteItem {
        let name = Self.name(path)
        if name == "/" { return RemoteItem(path: "/", name: "/", kind: .directory) }
        if await control.features.mlst {
            let reply = try await control.command("MLST", path)
            if reply.code == 550 { throw .notFound(path: path) }
            if reply.code == 250, let facts = reply.lines.first(where: { $0.lowercased().contains("type=") }),
               let item = FTPListing.parseMLSTFacts(text: facts, path: path) {
                if case .symlink = item.kind { return try await linkTarget(item, on: control) }
                guard item.kind == .file, item.size == nil, await control.features.size else { return item }
                let size = try await control.command("SIZE", path)
                var file = item
                file.size = size.code == 213 ? UInt64(size.text) : nil
                return file
            }
        }
        if let file = try await fileFacts(path, on: control) { return file }
        if try await Self.isPositive(control.command("CWD", path)) {
            return RemoteItem(path: path, name: name, kind: .directory)
        }
        // Not a file, not a folder: something else (a FIFO), a broken link, or nothing.
        let siblings: [RemoteItem]
        do throws(RemoteError) {
            siblings = try await listing(RemotePath.parent(path), on: control).items
        } catch {
            guard case .serverRefused = error else { throw error }
            throw .notFound(path: path)
        }
        guard var item = siblings.first(where: Self.isNamed(name, control.codec)) else { throw .notFound(path: path) }
        if case .symlink = item.kind { item.kind = .symlink(target: nil) }
        return item
    }

    /// `MLST` alone. A link stays a link.
    fileprivate func named(_ path: String, on control: any FTPControlling) async throws(RemoteError) -> RemoteNamedItem {
        let reply = try await control.command("MLST", path)
        if Self.notUnderstood.contains(reply.code) { return .notUnderstood }
        guard reply.code == 250, let facts = reply.lines.first(where: { $0.lowercased().contains("type=") }),
              let item = FTPListing.parseMLSTFacts(text: facts, path: path) else { return .unclear }
        return .item(item)
    }

    /// Servers also answer 550 to a question by name when they refuse to tell, and a listing may lack something. Only both
    /// together are certain: a 550 that does not speak of permission (or a server that knows no such question) and a listing
    /// of the folder that is complete and does not have the name. If the folder cannot be listed, it may be missing itself.
    func isMissing(_ path: String, parent: RemoteListing?) async throws(RemoteError) -> Bool {
        try Self.requireAbsolute(path)
        return try await withControl { control throws(RemoteError) in
            var path = path, known = parent
            while path != "/" {
                guard try await isUnknown(path, on: control) else { return false }
                let folder = RemotePath.parent(path)
                do throws(RemoteError) {
                    let listing = if let known { known } else { try await listing(folder, on: control) }
                    return Self.lacks(Self.name(path), listing, control.codec)
                } catch {
                    guard case .serverRefused = error else { throw error }
                }
                path = folder
                known = nil
            }
            return false
        }
    }

    /// The server, asked for `path` by name, does not say that something is there, nor anything else that is unclear.
    private func isUnknown(_ path: String, on control: any FTPControlling) async throws(RemoteError) -> Bool {
        if await control.features.mlst {
            let reply = try await control.command("MLST", path)
            guard Self.notUnderstood.contains(reply.code) else { return Self.mayMeanMissing(reply, path) }
        }
        let reply = try await control.command("SIZE", path)
        return Self.mayMeanMissing(reply, path) || Self.notUnderstood.contains(reply.code)
    }

    /// A 550 that does not say that the answer is refused. Many servers repeat the path or the name, which may have one
    /// of these words in it: that is left out, unless it is no more than (a part of) such a word.
    private static func mayMeanMissing(_ reply: FTPReply, _ path: String) -> Bool {
        guard reply.code == 550 else { return false }
        let refusals = ["permission", "denied", "not allowed", "access"], name = Self.name(path).lowercased()
        var text = reply.text.lowercased().replacingOccurrences(of: path.lowercased(), with: "")
        if !refusals.contains(where: { $0.contains(name) }) { text = text.replacingOccurrences(of: name, with: "") }
        return !refusals.contains { text.contains($0) }
    }

    /// Whether a folder with this listing certainly has nothing called `name`, in whatever letter case.
    private static func lacks(_ name: String, _ listing: RemoteListing, _ codec: FTPNameCodec) -> Bool {
        guard !listing.isIncomplete else { return false }
        if name.utf8.first == UInt8(ascii: "."), !listing.items.contains(where: \.isHidden) { return false }
        let isNamed = isNamed(name, codec)
        return !listing.items.contains { isNamed($0) || $0.name.lowercased() == name.lowercased() }
    }

    /// `SIZE` and `MDTM` (UTC): a regular file (or a link to one) has a size.
    private func fileFacts(_ path: String, on control: any FTPControlling) async throws(RemoteError) -> RemoteItem? {
        let size = try await control.command("SIZE", path)
        guard size.code == 213, let bytes = UInt64(size.text) else { return nil }
        let mdtm = try await control.command("MDTM", path)
        return RemoteItem(path: path, name: Self.name(path), kind: .file, size: bytes,
                          modified: mdtm.code == 213 ? FTPTime.parseMDTM(mdtm.text) : nil)
    }

    /// A link from `MLST`: a folder behind it stays a link (it is entered as a folder); a file behind it is the
    /// file; nothing behind it is a broken link.
    private func linkTarget(_ link: RemoteItem, on control: any FTPControlling) async throws(RemoteError) -> RemoteItem {
        if try await Self.isPositive(control.command("CWD", link.path)) {
            var item = link
            item.kind = .symlink(target: .directory)
            return item
        }
        if let file = try await fileFacts(link.path, on: control) { return file }
        var item = link
        item.kind = .symlink(target: nil)
        return item
    }

    /// false only when the server said so: a cancel, a timeout or a drop is thrown.
    private func exists(_ path: String, on control: any FTPControlling) async throws(RemoteError) -> Bool {
        do throws(RemoteError) {
            _ = try await stat(path, on: control)
            return true
        } catch .notFound {
            return false
        }
    }

    func realpath(_ path: String) async throws(RemoteError) -> String {
        try Self.requireAbsolute(path)
        return try await withControl { control throws(RemoteError) in
            if try await Self.isPositive(control.command("CWD", path)) {
                return try await control.currentDirectory()
            }
            return try await stat(path, on: control).path
        }
    }

    // MARK: Changes

    func mkdir(_ path: String) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        try await withControl { control throws(RemoteError) in
            let reply = try await control.command("MKD", path)
            guard !Self.isPositive(reply) else { return }
            if try await exists(path, on: control) { throw .alreadyExists(path: path) }
            throw .serverRefused(action: .mkdir, path: RemotePath.parent(path), reply: reply.text)
        }
    }

    /// Never over an existing item (as over SFTP; `RNTO` would replace a file).
    func rename(_ from: String, to: String) async throws(RemoteError) {
        try Self.requireAbsolute(from)
        try Self.requireAbsolute(to)
        try await withControl { control throws(RemoteError) in
            if try await exists(to, on: control), try await !isSameFile(from, to, on: control) {
                throw .alreadyExists(path: to)
            }
            let rnfr = try await control.command("RNFR", from)
            guard rnfr.code == 350 else {
                if try await !exists(from, on: control) { throw .notFound(path: from) }
                throw .serverRefused(action: .rename, path: from, reply: rnfr.text)
            }
            let rnto = try await control.command("RNTO", to)
            guard Self.isPositive(rnto) else { throw .serverRefused(action: .rename, path: from, reply: rnto.text) }
        }
    }

    /// `to` exists; whether it is `from` itself, on a server that ignores letter case or takes the composed and
    /// decomposed spellings of a name for one (a Mac). Only the folder's listing tells that from another file: it
    /// has the one name and not the other. Without the listing the answer is no.
    private func isSameFile(_ from: String, _ to: String, on control: any FTPControlling) async throws(RemoteError) -> Bool {
        guard from.lowercased() == to.lowercased() else { return false }
        if Self.isSameName(from, to, control.codec) { return true }
        guard Self.isSameName(RemotePath.parent(from), RemotePath.parent(to), control.codec) else { return false }
        let siblings: [RemoteItem]
        do throws(RemoteError) {
            siblings = try await listing(RemotePath.parent(from), on: control).items
        } catch {
            guard case .serverRefused = error else { throw error }
            return false
        }
        return siblings.contains(where: Self.isNamed(Self.name(from), control.codec))
            && !siblings.contains(where: Self.isNamed(Self.name(to), control.codec))
    }

    /// Whether the server gets the same bytes for both names (or paths): in a single-byte encoding the composed and
    /// decomposed spellings are one. A name the encoding cannot hold is only itself.
    private static func isSameName(_ a: String, _ b: String, _ codec: FTPNameCodec) -> Bool {
        guard ExactText(a) != ExactText(b) else { return true }
        guard let bytes = codec.encode(a) else { return false }
        return codec.encode(b) == bytes
    }

    /// Finds `name` in a listing, compared like `isSameName`.
    private static func isNamed(_ name: String, _ codec: FTPNameCodec) -> (RemoteItem) -> Bool {
        let exact = ExactText(name), bytes = codec.encode(name)
        return { ExactText($0.name) == exact || (bytes != nil && codec.encode($0.name) == bytes) }
    }

    func delete(_ item: RemoteItem) async throws(RemoteError) {
        try Self.requireAbsolute(item.path)
        guard item.kind == .directory else { return try await remove(item.path) }
        // A stale item: a path that is now a link is removed as a link, never walked into. Fails closed.
        if try await isSymlink(item.path) {
            try await remove(item.path)
        } else {
            try await deleteTree(item.path)
        }
    }

    /// Depth-first, bottom up; links (also to folders) are removed as links. The first error stops the walk and is
    /// thrown as it is (`Session` reports where it stopped, as for SFTP).
    private func deleteTree(_ path: String) async throws(RemoteError) {
        let entries = try await withControl { control throws(RemoteError) in try await listing(path, on: control).items }
        for entry in entries {
            if entry.kind == .directory {
                try await deleteTree(entry.path)
            } else {
                try await remove(entry.path)
            }
        }
        try await removeEmptyFolder(path)
    }

    func removeEmptyFolder(_ path: String) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        try await withControl { control throws(RemoteError) in try await removeEmptyFolder(path, on: control) }
    }

    fileprivate func removeEmptyFolder(_ path: String, on control: any FTPControlling) async throws(RemoteError) {
        let reply = try await control.command("RMD", path)
        guard Self.isPositive(reply) else { throw .serverRefused(action: .delete, path: path, reply: reply.text) }
    }

    /// `MLST` says it; else the type letter in the parent's listing.
    private func isSymlink(_ path: String) async throws(RemoteError) -> Bool {
        try await withControl { control throws(RemoteError) in
            if await control.features.mlst {
                let reply = try await control.command("MLST", path)
                if reply.code == 550 { throw .notFound(path: path) }
                if reply.code == 250, let facts = reply.lines.first(where: { $0.lowercased().contains("type=") }),
                   let item = FTPListing.parseMLSTFacts(text: facts, path: path) {
                    if case .symlink = item.kind { return true }
                    return false
                }
            }
            let name = Self.name(path)
            guard let entry = try await listing(RemotePath.parent(path), on: control).items.first(where: Self.isNamed(name, control.codec)) else {
                throw .notFound(path: path)
            }
            if case .symlink = entry.kind { return true }
            return false
        }
    }

    func remove(_ path: String) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        try await withControl { control throws(RemoteError) in try await remove(path, on: control) }
    }

    fileprivate func remove(_ path: String, on control: any FTPControlling) async throws(RemoteError) {
        let reply = try await control.command("DELE", path)
        guard !Self.isPositive(reply) else { return }
        if try await !exists(path, on: control) { throw .notFound(path: path) }
        throw .serverRefused(action: .delete, path: path, reply: reply.text)
    }

    func holding<T: Sendable>(
        _ body: @escaping @Sendable (any RemoteHold) async throws(RemoteError) -> T) async throws(RemoteError) -> T {
        try await withLease { lease throws(RemoteError) in try await body(FTPHeldConnection(self, lease)) }
    }

    /// `SITE CHMOD`; a server without it (`500`/`502`/`504`) says so in words.
    func chmod(_ path: String, _ p: Permissions) async throws(RemoteError) {
        try Self.requireAbsolute(path)
        try await withControl { control throws(RemoteError) in
            let reply = try await Self.siteChmod(path, p, on: control)
            switch reply.code {
            case 200..<300: return
            case 500, 502, 504: throw .other(Self.chmodUnsupported)
            default: throw .serverRefused(action: .chmod, path: path, reply: reply.text)
            }
        }
    }

    static func siteChmod(_ path: String, _ p: Permissions,
                          on control: any FTPControlling) async throws(RemoteError) -> FTPReply {
        try await control.command("SITE", "CHMOD \(p.octalString) \(path)")
    }

    /// `MFMT`, when `FEAT` names it. A server without it, or one that names it and does not know it, is remembered:
    /// later calls answer without a connection.
    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool {
        try Self.requireAbsolute(path)
        guard FTPTime.formatMFMT(date) != nil, !learned.withLock({ $0.doesNotKnowMFMT }) else { return false }
        return try await withControl { control throws(RemoteError) in try await setModified(path, date, on: control) }
    }

    fileprivate func setModified(_ path: String, _ date: Date, on control: any FTPControlling) async throws(RemoteError) -> Bool {
        guard let time = FTPTime.formatMFMT(date), !learned.withLock({ $0.doesNotKnowMFMT }) else { return false }
        guard await control.features.mfmt else {
            learned.withLock { $0.doesNotKnowMFMT = true }
            return false
        }
        let reply = try await control.command("MFMT", "\(time) \(path)")
        switch reply.code {
        // `202`: not implemented, though the reply is a positive one.
        case 202, 500, 502, 504:
            learned.withLock { $0.doesNotKnowMFMT = true }
            return false
        case 200..<300: return true
        default: throw .serverRefused(action: .write, path: path, reply: reply.text)
        }
    }

    // MARK: Files

    func openRead(_ path: String) async throws(RemoteError) -> RemoteFileReader {
        try await openRead(path, from: 0)
    }

    /// `REST` before `RETR`; a server that does not take it throws.
    func openRead(_ path: String, from offset: UInt64) async throws(RemoteError) -> RemoteFileReader {
        try Self.requireAbsolute(path)
        return try await openRead(path, from: offset, lease: pool.lease(priority: priority))
    }

    /// Takes over `lease`, also when it fails.
    private func openRead(_ path: String, from offset: UInt64, lease: FTPLease) async throws(RemoteError) -> RemoteFileReader {
        do throws(RemoteError) {
            let item = try await stat(path, on: lease.control)
            guard Self.isRegular(item) else {
                if item.kind == .symlink(target: nil) { throw .notFound(path: path) }
                throw .notRegularFile(path)
            }
            if Task.isCancelled { throw .cancelled }
            // Servers differ in what they answer to an offset at the end or past it: they are not asked.
            if offset > 0, let size = item.size, offset >= size {
                await lease.release(broken: false)
                return FTPNothingToRead(size: size)
            }
            let channel = try await lease.control.openData("RETR", path, from: offset)
            return FTPFileReader(channel: channel, lease: lease, size: item.size, path: path, from: offset)
        } catch {
            await lease.release(broken: Self.breaksOpening(error))
            throw error
        }
    }

    /// `STOR` writes over an existing file in place (its permissions and owner stay). There is no exclusive create
    /// in FTP: `.createNew` is a `stat` before `STOR`.
    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?) async throws(RemoteError) -> RemoteFileWriter {
        try Self.requireAbsolute(path)
        return try await openWrite(path, mode: mode, permissions: permissions, lease: pool.lease(priority: priority))
    }

    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?,
                   after check: @escaping @Sendable (any RemoteLooks) async throws(RemoteError) -> Void) async throws(RemoteError) -> RemoteFileWriter {
        try Self.requireAbsolute(path)
        return try await openWrite(path, mode: mode, permissions: permissions, lease: pool.lease(priority: priority), after: check)
    }

    /// Takes over `lease`, also when it fails.
    private func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?,
                           lease: FTPLease, after check: ((any RemoteLooks) async throws(RemoteError) -> Void)? = nil
    ) async throws(RemoteError) -> RemoteFileWriter {
        do throws(RemoteError) {
            var known: RemoteItem?
            if let check {
                let held = FTPHeldConnection(self, lease)
                try await check(held)
                known = held.lastAskedFor(path)
            }
            var creates = false
            do throws(RemoteError) {
                let existing = if let known { known } else { try await stat(path, on: lease.control) }
                if mode == .createNew { throw .alreadyExists(path: path) }
                guard Self.isRegular(existing) else { throw .notRegularFile(path) }
            } catch .notFound {
                creates = true
            }
            // From `STOR` on the server may create or truncate the file: a later cancel is the writer's to report.
            if Task.isCancelled { throw .cancelled }
            let channel = try await lease.control.openData("STOR", path)
            return FTPFileWriter(channel: channel, lease: lease, path: path, permissions: creates ? permissions : nil, setsDate: setsDate(path))
        } catch {
            await lease.release(broken: Self.breaksOpening(error))
            throw error
        }
    }

    /// `APPE` adds to the end of the file, wherever that is, and creates a missing one: it is sent only right after
    /// `SIZE` said that the end is at `offset`. A server may still be storing the last bytes of an upload that was
    /// cut off, and then the end moves: only the size of the finished file shows that nothing got in between.
    func openWrite(_ path: String, continuingAt offset: UInt64) async throws(RemoteError) -> RemoteFileWriter {
        try Self.requireAbsolute(path)
        let lease = try await pool.lease(priority: priority)
        do throws(RemoteError) {
            let size = try await lease.control.command("SIZE", path)
            guard size.code == 213, let bytes = UInt64(size.text) else {
                let item = try await stat(path, on: lease.control)
                if item.kind == .symlink(target: nil) { throw .notFound(path: path) }
                guard Self.isRegular(item) else { throw .notRegularFile(path) }
                throw .serverRefused(action: .write, path: path, reply: size.text)
            }
            guard bytes == offset else { throw .unexpectedSize(path) }
            if Task.isCancelled { throw .cancelled }
            let channel = try await lease.control.openData("APPE", path)
            return FTPFileWriter(channel: channel, lease: lease, path: path, permissions: nil, setsDate: setsDate(path))
        } catch {
            await lease.release(broken: Self.breaksOpening(error))
            throw error
        }
    }

    /// Both connections are had before anything is opened, so no server waits with an open transfer.
    func openToCopy(_ source: String, to copy: String,
                    permissions: Permissions?) async throws(RemoteError) -> (RemoteFileReader, RemoteFileWriter) {
        try Self.requireAbsolute(source)
        try Self.requireAbsolute(copy)
        let (first, second) = try await pool.leaseTwo()
        let reader: RemoteFileReader
        do throws(RemoteError) {
            reader = try await openRead(source, from: 0, lease: first)
        } catch {
            await second.release(broken: false)
            throw error
        }
        do throws(RemoteError) {
            return (reader, try await openWrite(copy, mode: .createNew, permissions: permissions, lease: second))
        } catch {
            await reader.close()
            throw error
        }
    }

    // MARK: Helpers

    private func setsDate(_ path: String) -> FTPFileWriter.SettingDate {
        { [self] date, control throws(RemoteError) in _ = try await setModified(path, date, on: control) }
    }

    /// Runs `body` on a leased connection; a connection that dropped is not lent again.
    private func withControl<T: Sendable>(
        _ body: (any FTPControlling) async throws(RemoteError) -> T
    ) async throws(RemoteError) -> T {
        try await withLease { lease throws(RemoteError) in try await body(lease.control) }
    }

    private func withLease<T: Sendable>(_ body: (FTPLease) async throws(RemoteError) -> T) async throws(RemoteError) -> T {
        let lease = try await pool.lease(priority: priority)
        do throws(RemoteError) {
            let value = try await body(lease)
            await lease.release(broken: false)
            return value
        } catch {
            await lease.release(broken: error == .connectionLost)
            throw error
        }
    }

    /// After these, during a transfer, the connection is not trusted with another command or transfer.
    static func breaksConnection(_ error: RemoteError) -> Bool {
        error == .connectionLost || error == .timeout || error == .cancelled
    }

    /// While a file is being opened: a cancel comes only before `RETR`, `STOR` or `APPE` was sent, and before the
    /// `REST` that goes ahead of a `RETR` (`FTPControl` does not cut commands short once the first is sent), so it
    /// leaves the connection as it was.
    private static func breaksOpening(_ error: RemoteError) -> Bool {
        error == .connectionLost || error == .timeout
    }

    static func isPositive(_ reply: FTPReply) -> Bool {
        (200..<300).contains(reply.code)
    }

    private static func isRegular(_ item: RemoteItem) -> Bool {
        item.kind == .file || item.kind == .symlink(target: .file)
    }

    private static func name(_ path: String) -> String {
        RemotePath.lastName(path)
    }

    /// A relative path would be resolved against the server's working directory, which `CWD` moves.
    static func requireAbsolute(_ path: String) throws(RemoteError) {
        guard RemotePath.isAbsolute(path) else {
            throw .other(loc("The path “\(path)” is not absolute — the operation was not performed."))
        }
    }
}

/// The file system over one connection that somebody has leased.
private final class FTPHeldConnection: RemoteHold {
    private let fs: FTPFileSystem
    private let control: any FTPControlling
    let hadToWait: Bool
    /// The answer to the last request, if that was for one item.
    private let last = Mutex<RemoteItem?>(nil)

    init(_ fs: FTPFileSystem, _ lease: FTPLease) {
        self.fs = fs
        control = lease.control
        hadToWait = lease.hadToWait
    }

    func lastAskedFor(_ path: String) -> RemoteItem? {
        last.withLock { $0 }.flatMap { ExactText($0.path) == ExactText(path) ? $0 : nil }
    }

    var nameQuestion: RemoteNameQuestion { get async { await control.features.mlst ? .exact : .none } }

    func named(_ path: String) async throws(RemoteError) -> RemoteNamedItem {
        try FTPFileSystem.requireAbsolute(path)
        last.withLock { $0 = nil }
        let answer = try await fs.named(path, on: control)
        if case .item(let item) = answer, item.kind == .file { last.withLock { $0 = item } }
        return answer
    }

    func contents(of path: String) async throws(RemoteError) -> RemoteListing {
        try FTPFileSystem.requireAbsolute(path)
        last.withLock { $0 = nil }
        return try await fs.contents(of: path, on: control)
    }

    func stat(_ path: String) async throws(RemoteError) -> RemoteItem {
        try FTPFileSystem.requireAbsolute(path)
        last.withLock { $0 = nil }
        let item = try await fs.stat(path, on: control)
        last.withLock { $0 = item }
        return item
    }

    /// `stat` tells the size and date of the file behind a link.
    func file(behind path: String) async throws(RemoteError) -> RemoteItem { try await stat(path) }

    func remove(_ path: String) async throws(RemoteError) {
        try FTPFileSystem.requireAbsolute(path)
        try await fs.remove(path, on: control)
    }

    func removeEmptyFolder(_ path: String) async throws(RemoteError) {
        try FTPFileSystem.requireAbsolute(path)
        try await fs.removeEmptyFolder(path, on: control)
    }

    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool {
        try FTPFileSystem.requireAbsolute(path)
        return try await fs.setModified(path, date, on: control)
    }
}
