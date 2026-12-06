import Foundation

/// An item whose attributes were not (or not all) changed, and why.
public struct AttributeFailure: Sendable, Equatable {
    public var path: String
    public var reason: RemoteError

    public init(path: String, reason: RemoteError) {
        self.path = path
        self.reason = reason
    }
}

/// How `Session.changeAttributes` ended.
public enum AttributeOutcome: Sendable, Equatable {
    case done
    /// The server refused for lack of permission (`.permissionDenied`, or "Operation not
    /// permitted" / "Permission denied" from the owner command). The operation stopped there;
    /// what was applied before is applied again harmlessly by a run with sudo (setting a mode or
    /// an owner is idempotent).
    case needsSudo
    /// Everything was tried; these items were left unchanged (in part or entirely).
    case partial([AttributeFailure])
}

extension Session {
    /// Printed first by every owner command: a command that ends without it never ran (an
    /// SFTP-only account runs its forced command instead, which may even end with status 0).
    nonisolated static let commandRanMarker = "hostdeck-attributes-ran"
    /// One owner command covers at most this many items and this many bytes of quoted paths,
    /// so that it stays well below Linux's limit for one argument (128 KiB) once base64-encoded.
    nonisolated static let ownerCommandItemLimit = 200
    nonisolated static let ownerCommandPathBytes = 64 * 1024
    nonisolated static let ownerCommandTimeout: Duration = .seconds(120)
    /// `chown -R` over a big tree can take long.
    nonisolated static let recursiveOwnerCommandTimeout: Duration = .seconds(1800)

    static var invalidOwnerNameMessage: String { loc("Invalid user or group name.") }
    static var ownerOverFTPMessage: String { loc("The owner and group cannot be changed over FTP.") }
    static var noCommandsMessage: String {
        loc("This account cannot run commands on the server, so the owner and group cannot be changed.")
    }
    static var linkLeftUnchangedMessage: String {
        loc("Symbolic links are left unchanged (changing one would change the item it points to).")
    }
    static var unknownPermissionsMessage: String {
        loc("The current permissions are unknown, so only a full octal value can be applied.")
    }
    static var ownerTimeoutMessage: String {
        loc("The server did not finish changing the owner and group in time. The command may still be running on the server.")
    }

    /// SFTP tab whose account can run commands on the server (false for FTP, and once the
    /// server refused a command in this tab).
    public var canChangeOwner: Bool { server.proto.supportsTerminal && !commandsRefused }

    /// Changes permissions, owner and group of `items` (in any folder) as the signed-in user,
    /// then refreshes the listing.
    ///
    /// - Owner and group (nil or empty: unchanged) go first, by a server command per batch of
    ///   items (`chown`/`chgrp`, `-R` for folders when `recursive`): chown clears setuid/setgid,
    ///   so the exact modes are set after it. An invalid name, FTP or an account that cannot run
    ///   commands is an error before anything is changed.
    /// - Permissions are set over SFTP (`SITE CHMOD` over FTP), item by item, to
    ///   `permissions.applied(to:)` of each item's own mode; an item already as asked is not sent.
    ///   With `recursive`, folders are walked over the file system for `innerFileMode` /
    ///   `innerFolderMode` (no walk when both are nil); symbolic links are never followed or
    ///   changed, and a selected link is reported as unchanged.
    /// - `progress` gets the number of items done so far: selected items and, in a walk, the
    ///   items inside. Without permission work, each owner command reports the items it covered.
    /// - A permission refusal ends the operation with `.needsSudo` (over FTP, or when the account
    ///   cannot run commands, it is an ordinary failure). Other failures of single items give
    ///   `.partial`; the rest is still done.
    /// - Throws `.cancelled` and `.connectionLost` as they come (what was done stays done), a
    ///   refused owner command (`RemoteError.commandRefused` or `.shellUnavailable`; owner and
    ///   group are then off in this tab), and an owner command that did not end in time (it may
    ///   still be running on the server).
    public func changeAttributes(_ items: [RemoteItem], _ change: AttributeChange,
                                 progress: @escaping @Sendable (Int) -> Void) async throws(RemoteError) -> AttributeOutcome {
        let fs = try connectedFileSystem()
        let owner = change.owner.flatMap { $0.isEmpty ? nil : $0 }
        let group = change.group.flatMap { $0.isEmpty ? nil : $0 }
        let changesOwner = owner != nil || group != nil
        if changesOwner {
            guard [owner, group].compactMap({ $0 }).allSatisfy(OwnerName.isValid) else {
                throw .other(Self.invalidOwnerNameMessage)
            }
            guard server.proto.supportsTerminal else { throw .other(Self.ownerOverFTPMessage) }
            guard !commandsRefused else { throw .other(Self.noCommandsMessage) }
        }
        guard let connection else { throw .connectionLost }

        var run = AttributeRun(fs: fs, change: change, progress: progress)
        run.sudoPossible = canChangeOwner
        run.edit = change.permissions.flatMap { $0.isChanged ? $0 : nil }
        run.walks = change.recursive && (change.innerFileMode != nil || change.innerFolderMode != nil)
        guard changesOwner || run.edit != nil || run.walks else { return .done }

        // Links: chmod and chown would change what they point to.
        var targets: [RemoteItem] = []
        for item in items {
            if case .symlink = item.kind {
                run.failures.append(AttributeFailure(path: item.path, reason: .other(Self.linkLeftUnchangedMessage)))
            } else {
                targets.append(item)
            }
        }

        let outcome: AttributeOutcome
        do {
            outcome = try await applyAttributes(
                targets, owner: owner, group: group, connection: connection, run: &run)
        } catch {
            try? await refresh()
            throw error
        }
        try? await refresh()
        return outcome
    }

    private func applyAttributes(_ targets: [RemoteItem], owner: String?, group: String?, connection: RemoteConnection,
                                 run: inout AttributeRun) async throws(RemoteError) -> AttributeOutcome {
        let permissionWork = run.edit != nil || run.walks
        if owner != nil || group != nil {
            let ownerChange = AttributeChange(owner: owner, group: group, recursive: run.change.recursive)
            let timeout = run.change.recursive && targets.contains { $0.kind == .directory }
                ? Self.recursiveOwnerCommandTimeout : Self.ownerCommandTimeout
            let chunks = Self.ownerChunks(targets)
            commands: for (index, chunk) in chunks.enumerated() {
                if index > 0, Task.isCancelled { throw .cancelled }
                switch try await runOwnerCommand(ownerChange, chunk, connection: connection, timeout: timeout) {
                case .done:
                    break
                case .needsSudo:
                    return .needsSudo
                case .failed(let reason):
                    run.failures += chunk.map { AttributeFailure(path: $0.path, reason: reason) }
                case .refused(let error):
                    commandsRefused = true
                    // Nothing changed yet: the refusal is the answer. Later (unlikely): the
                    // items not covered are reported, and permissions still go on.
                    guard index > 0 else { throw error }
                    run.failures += chunks[index...].joined().map { AttributeFailure(path: $0.path, reason: error) }
                    run.sudoPossible = false
                    break commands
                }
                if !permissionWork {
                    run.done += chunk.count
                    run.progress(run.done)
                }
            }
        }

        if permissionWork {
            for item in targets {
                if Task.isCancelled { throw .cancelled }
                if let edit = run.edit {
                    if item.permissions == nil, edit.octal == nil {
                        run.failures.append(AttributeFailure(path: item.path, reason: .other(Self.unknownPermissionsMessage)))
                    } else {
                        let old = item.permissions ?? Permissions(mode: 0)
                        let new = edit.applied(to: old)
                        if item.permissions == nil || new != old {
                            guard try await run.setMode(item.path, new) else { return .needsSudo }
                        }
                    }
                }
                run.countOne()
                if run.walks, item.kind == .directory {
                    guard try await run.walk(item.path) else { return .needsSudo }
                }
            }
        }
        return run.failures.isEmpty ? .done : .partial(run.failures)
    }

    private enum OwnerCommandResult {
        case done, needsSudo
        case failed(RemoteError)
        case refused(RemoteError)
    }

    private func runOwnerCommand(_ change: AttributeChange, _ items: [RemoteItem], connection: RemoteConnection,
                                 timeout: Duration) async throws(RemoteError) -> OwnerCommandResult {
        let script = "printf '%s\\n' \(Self.commandRanMarker)\n" + AttributeScript.script(for: change, items: items)
        let result: CommandResult
        do {
            result = try await connection.runCommand(AttributeScript.wrapped(script, sudo: .none), input: [],
                                                     timeout: timeout)
        } catch {
            switch error {
            case .timeout: throw .other(Self.ownerTimeoutMessage)
            case .shellUnavailable: return .refused(error)
            default:
                if error == .commandRefused { return .refused(error) }
                throw error
            }
        }
        guard String(decoding: result.stdout, as: UTF8.self).contains(Self.commandRanMarker) else {
            return .refused(.commandRefused)
        }
        guard result.exitStatus != 0 else { return .done }
        // The command runs with LC_ALL=C, so the messages are the C locale's. Only the tools'
        // own lines count (a login shell's startup files may write to standard error too).
        let errors = String(decoding: result.stderr, as: UTF8.self)
        let refusedForLackOfPermission = errors.split(whereSeparator: \.isNewline).contains { line in
            (line.hasPrefix("chown:") || line.hasPrefix("chgrp:"))
                && (line.contains("Operation not permitted") || line.contains("Permission denied"))
        }
        if refusedForLackOfPermission { return .needsSudo }
        if let detail = Self.commandDetail(errors) {
            return .failed(.other(loc("The owner or group was not changed: \(detail)")))
        }
        return .failed(.other(loc("The owner or group was not changed (exit status \(String(result.exitStatus))).")))
    }

    /// The first lines of a command's error output, bounded; nil when it wrote none.
    private static func commandDetail(_ text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let joined = lines.prefix(5).joined(separator: "\n")
        return joined.count > 600 ? String(joined.prefix(600)) + "…" : joined
    }

    /// `items` in order, in batches within `ownerCommandItemLimit` and `ownerCommandPathBytes`.
    static func ownerChunks(_ items: [RemoteItem]) -> [[RemoteItem]] {
        var chunks: [[RemoteItem]] = []
        var current: [RemoteItem] = []
        var bytes = 0
        for item in items {
            let size = RemotePath.shellQuote(item.path).utf8.count
            if !current.isEmpty, current.count >= ownerCommandItemLimit || bytes + size > ownerCommandPathBytes {
                chunks.append(current)
                current = []
                bytes = 0
            }
            current.append(item)
            bytes += size
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}

/// The permission work of one `changeAttributes` call: what to apply, what failed, how far it got.
@MainActor
private struct AttributeRun {
    let fs: RemoteFileSystem
    let change: AttributeChange
    let progress: @Sendable (Int) -> Void
    var edit: PermissionsEdit?
    var walks = false
    /// A permission refusal can be retried with sudo (else it is an ordinary failure).
    var sudoPossible = false
    var failures: [AttributeFailure] = []
    var done = 0

    init(fs: RemoteFileSystem, change: AttributeChange, progress: @escaping @Sendable (Int) -> Void) {
        self.fs = fs
        self.change = change
        self.progress = progress
    }

    mutating func countOne() {
        done += 1
        progress(done)
    }

    /// Sets `path` to exactly `mode`; false when the server refused for lack of permission
    /// and sudo may help.
    mutating func setMode(_ path: String, _ mode: Permissions) async throws(RemoteError) -> Bool {
        do {
            try await fs.chmod(path, mode)
            return true
        } catch {
            return try note(error, at: path)
        }
    }

    /// The contents of `folder`, depth first, without following links: files get
    /// `innerFileMode`, folders `innerFolderMode` (before their own contents are listed).
    /// false when the server refused for lack of permission and sudo may help.
    mutating func walk(_ folder: String) async throws(RemoteError) -> Bool {
        let entries: [RemoteItem]
        do {
            entries = try await fs.list(folder)
        } catch {
            return try note(error, at: folder)
        }
        for entry in entries {
            if Task.isCancelled { throw .cancelled }
            switch entry.kind {
            case .file:
                if let mode = change.innerFileMode, entry.permissions != mode {
                    guard try await setMode(entry.path, mode) else { return false }
                }
                countOne()
            case .directory:
                if let mode = change.innerFolderMode, entry.permissions != mode {
                    guard try await setMode(entry.path, mode) else { return false }
                }
                countOne()
                guard try await walk(entry.path) else { return false }
            case .symlink, .other:
                countOne()
            }
        }
        return true
    }

    /// Records a failure at `path`; false for a permission refusal that sudo may fix.
    /// Cancellation and a lost connection end the whole operation.
    private mutating func note(_ error: RemoteError, at path: String) throws(RemoteError) -> Bool {
        switch error {
        case .cancelled, .connectionLost: throw error
        case .permissionDenied where sudoPossible: return false
        default:
            failures.append(AttributeFailure(path: path, reason: error))
            return true
        }
    }
}
