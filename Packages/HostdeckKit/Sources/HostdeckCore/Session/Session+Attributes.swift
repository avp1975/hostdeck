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
                var mode: Permissions?
                if let edit = run.edit {
                    if item.permissions == nil, edit.octal == nil {
                        run.failures.append(AttributeFailure(path: item.path, reason: .other(Self.unknownPermissionsMessage)))
                    } else {
                        let old = item.permissions ?? Permissions(mode: 0)
                        let new = edit.applied(to: old)
                        if item.permissions == nil || new != old { mode = new }
                    }
                }
                let walks = run.walks && item.kind == .directory
                // A folder is walked with the mode it has then (see `AttributeRun.walk`).
                let modeAfterWalk = walks && mode.map(AttributeRun.closesFolder) == true
                if let mode, !modeAfterWalk {
                    guard try await run.setMode(item.path, mode) else { return .needsSudo }
                }
                if walks {
                    guard try await run.walk(item.path) else { return .needsSudo }
                }
                if let mode, modeAfterWalk {
                    guard try await run.setMode(item.path, mode) else { return .needsSudo }
                }
                run.countOne()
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
        let command = AttributeScript.wrapped(AttributeScript.script(for: change, items: items), sudo: .none,
                                              marker: Self.commandRanMarker)
        let result: CommandResult
        do {
            result = try await connection.runCommand(command, input: [], timeout: timeout)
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

/// How `Session.changeAttributesWithSudo` ended. Apart from `.done`, `.partial` (and `.failed`
/// after sudo ran the change), nothing was changed.
public enum SudoOutcome: Sendable, Equatable {
    case done
    /// The rest was done (or there was nothing else to do), but these items were left unchanged,
    /// in part or entirely: selected symbolic links, and items whose permissions are unknown
    /// when only some bits are edited (their owner and group still change).
    case partial([AttributeFailure])
    /// sudo wants a password: none was given, or the remembered one no longer works (it was
    /// forgotten).
    case passwordRequired
    /// sudo did not accept the password given.
    case wrongPassword
    /// The user may not use sudo for this ("not in the sudoers file", "not allowed to execute").
    case notPermitted
    /// The account cannot run commands on the server (an SFTP-only login), or the tab is FTP.
    case noShell
    /// sudo insists on a terminal (`requiretty`).
    case needsTerminal
    /// Anything else: the first telling line of the error output (never the password).
    case failed(String)
}

extension Session {
    /// Printed first by the script that sudo runs: present when sudo accepted and ran it.
    nonisolated static let sudoRanMarker = "hostdeck-sudo-ran"
    /// The most one sudo command (as sent, base64 and all) may take: well below Linux's limit
    /// for one argument (128 KiB). Each path occurs several times in the script, which is
    /// quoted once more for sudo.
    nonisolated static let sudoCommandBytes = 96 * 1024

    static var sudoTimeoutMessage: String {
        loc("The server did not finish the change in time. The command may still be running on the server.")
    }

    /// A sudo password is remembered for this connection (forgotten at any disconnect).
    public var hasSudoPassword: Bool { sudoPassword != nil }

    /// Runs the whole change (permissions, owner, group, recursion) with sudo, as server
    /// commands (one per batch of items), then refreshes the listing. Setting a mode or an
    /// owner is idempotent, so what an earlier attempt applied is simply applied again.
    ///
    /// - With `password`, or one remembered for this connection: `sudo -S`, the password written
    ///   to the command's input (never its text). Once sudo accepts a given password it is
    ///   remembered until the connection goes; a remembered password that sudo rejects is
    ///   forgotten and the outcome is `.passwordRequired`.
    /// - Otherwise sudo is first tried without a password (`sudo -n`): `.passwordRequired` when
    ///   it wants one, else the change runs with `sudo -n`.
    /// - Symbolic links are never changed or followed; a selected link, and the permissions of an
    ///   item whose permissions are unknown under a bit edit, are reported in `.partial` (without
    ///   any command when nothing else is left). An invalid owner or group name throws before
    ///   anything runs; FTP and an account that cannot run commands give `.noShell`.
    /// - Throws `.cancelled` (between commands), `.connectionLost`, and a command that did not end
    ///   in time (it may still be running on the server).
    public func changeAttributesWithSudo(_ items: [RemoteItem], _ change: AttributeChange,
                                         password: String?) async throws(RemoteError) -> SudoOutcome {
        var change = change
        change.owner = change.owner.flatMap { $0.isEmpty ? nil : $0 }
        change.group = change.group.flatMap { $0.isEmpty ? nil : $0 }
        guard [change.owner, change.group].compactMap({ $0 }).allSatisfy(OwnerName.isValid) else {
            throw .other(Self.invalidOwnerNameMessage)
        }
        _ = try connectedFileSystem()
        guard canChangeOwner else { return .noShell }
        guard let connection else { throw .connectionLost }
        let skipped = Self.leftUnchanged(items, change)
        let targets = items.filter { !AttributeScript.lines(for: change, item: $0).isEmpty }
        guard !targets.isEmpty else { return skipped.isEmpty ? .done : .partial(skipped) }

        let outcome: SudoOutcome
        do {
            outcome = try await applyWithSudo(targets, change, password: password, connection: connection)
        } catch {
            try? await refresh()
            throw error
        }
        try? await refresh()
        return outcome == .done && !skipped.isEmpty ? .partial(skipped) : outcome
    }

    /// The items of `items` that the sudo script leaves (in part) unchanged, and why: the same
    /// reasons as `changeAttributes` gives.
    private static func leftUnchanged(_ items: [RemoteItem], _ change: AttributeChange) -> [AttributeFailure] {
        let edit = change.permissions.flatMap { $0.isChanged ? $0 : nil }
        return items.compactMap { item in
            if case .symlink = item.kind {
                return AttributeFailure(path: item.path, reason: .other(linkLeftUnchangedMessage))
            }
            if let edit, edit.octal == nil, item.permissions == nil {
                return AttributeFailure(path: item.path, reason: .other(unknownPermissionsMessage))
            }
            return nil
        }
    }

    private func applyWithSudo(_ targets: [RemoteItem], _ change: AttributeChange, password: String?,
                               connection: RemoteConnection) async throws(RemoteError) -> SudoOutcome {
        let id = connectionID
        let timeout = change.recursive && targets.contains { $0.kind == .directory }
            ? Self.recursiveOwnerCommandTimeout : Self.ownerCommandTimeout
        let secret = password ?? sudoPassword
        let usesRemembered = password == nil && secret != nil
        let mode: SudoMode
        if secret != nil {
            mode = .withPassword
        } else {
            let probe = try await runSudoCommand("", mode: .noPassword, password: nil, connection: connection,
                                                 timeout: Self.ownerCommandTimeout)
            guard probe.outcome == .done else { return probe.outcome }
            mode = .noPassword
        }

        for (index, chunk) in Self.sudoChunks(targets, change, mode: mode).enumerated() {
            if index > 0, Task.isCancelled { throw .cancelled }
            let step = try await runSudoCommand(AttributeScript.script(for: change, items: chunk), mode: mode,
                                                password: secret, connection: connection, timeout: timeout)
            // Accepted by sudo: remembered, but only for the connection it was given on.
            if step.ran, mode == .withPassword, connectionID == id { sudoPassword = secret }
            switch step.outcome {
            case .done:
                continue
            case .wrongPassword, .passwordRequired:
                sudoPassword = nil
                return usesRemembered ? .passwordRequired : step.outcome
            default:
                return step.outcome
            }
        }
        return .done
    }

    /// Runs `script` with sudo; `ran` tells whether sudo ran it (the password, if any, was right).
    private func runSudoCommand(_ script: String, mode: SudoMode, password: String?, connection: RemoteConnection,
                                timeout: Duration) async throws(RemoteError) -> (ran: Bool, outcome: SudoOutcome) {
        let command = AttributeScript.wrapped("printf '%s\\n' \(Self.sudoRanMarker)\n" + script, sudo: mode,
                                              marker: Self.commandRanMarker)
        let input = password.map { Array(($0 + "\n").utf8) } ?? []
        let result: CommandResult
        do {
            result = try await connection.runCommand(command, input: input, timeout: timeout)
        } catch {
            switch error {
            case .timeout:
                throw .other(Self.sudoTimeoutMessage)
            case .shellUnavailable:
                commandsRefused = true
                return (false, .noShell)
            default:
                guard error == .commandRefused else { throw error }
                commandsRefused = true
                return (false, .noShell)
            }
        }
        let output = String(decoding: result.stdout, as: UTF8.self)
        // Without the outer marker the command never ran (an SFTP-only account's forced command).
        guard output.contains(Self.commandRanMarker) else {
            commandsRefused = true
            return (false, .noShell)
        }
        let ran = output.contains(Self.sudoRanMarker)
        if ran, result.exitStatus == 0 { return (true, .done) }
        let errors = String(decoding: result.stderr, as: UTF8.self)
        let failure = Self.sudoFailureLine(errors, password: password)
            ?? loc("The command ended with exit status \(String(result.exitStatus)).")
        // sudo ran the script: the failure is the tools'; whatever their messages say.
        if ran { return (true, .failed(failure)) }
        return (false, Self.sudoRefusal(errors) ?? .failed(failure))
    }

    /// What sudo's own messages (C locale) say, when it did not run the script.
    static func sudoRefusal(_ errors: String) -> SudoOutcome? {
        let lines = errors.split(whereSeparator: \.isNewline)
        func says(_ phrases: String...) -> Bool { lines.contains { line in phrases.contains { line.contains($0) } } }
        if says("is not in the sudoers", "not allowed to execute", "may not run sudo") { return .notPermitted }
        if says("a terminal is required", "must have a tty") { return .needsTerminal }
        if says("incorrect password", "Sorry, try again") { return .wrongPassword }
        if says("a password is required") { return .passwordRequired }
        return nil
    }

    /// The lines sudo prints the first time it asks a user for a password.
    private static let sudoLecture = [
        "We trust you have received the usual lecture", "It usually boils down to these three things",
        "Respect the privacy of others", "Think before you type", "With great power comes great responsibility",
        "the password you type will not be visible",
    ]

    /// The first telling line of a failed sudo command's error output: a tool's line first (sudo
    /// may warn before running the script, say about a host name it cannot resolve), then sudo's
    /// own, else the first line that is not sudo's lecture. Bounded; the password (only ever on
    /// the input) is masked should it appear.
    static func sudoFailureLine(_ errors: String, password: String?) -> String? {
        let lines = errors.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in !line.isEmpty && !sudoLecture.contains { line.contains($0) } }
        let tool = lines.first { line in ["chown:", "chgrp:", "chmod:", "find:"].contains { line.hasPrefix($0) } }
        let sudo = lines.first { $0.hasPrefix("sudo:") }
        guard var line = tool ?? sudo ?? lines.first else { return nil }
        if let password, !password.isEmpty { line = line.replacingOccurrences(of: password, with: "•••") }
        return line.count > 300 ? String(line.prefix(300)) + "…" : line
    }

    /// `items` in order, in batches of at most `ownerCommandItemLimit` items whose sudo command
    /// (`AttributeScript.wrapped` with `mode`) stays within `sudoCommandBytes`. An item whose
    /// command alone is bigger still gets a batch of its own.
    static func sudoChunks(_ items: [RemoteItem], _ change: AttributeChange, mode: SudoMode) -> [[RemoteItem]] {
        let markerLine = "printf '%s\\n' \(sudoRanMarker)\n"
        let emptyBody = AttributeScript.body(markerLine + AttributeScript.script(for: change, items: []), sudo: mode,
                                             marker: commandRanMarker).utf8.count
        // An item adds its lines to the script; inside `sh -c '…'` every `'` takes 4 bytes.
        func cost(_ item: RemoteItem) -> Int {
            AttributeScript.lines(for: change, item: item).reduce(0) { total, line in
                let quotes = mode == .none ? 0 : line.utf8.count { $0 == UInt8(ascii: "'") }
                return total + line.utf8.count + 1 + 3 * quotes
            }
        }
        var chunks: [[RemoteItem]] = []
        var current: [RemoteItem] = []
        var body = emptyBody
        for item in items {
            let size = cost(item)
            if !current.isEmpty, current.count >= ownerCommandItemLimit
                || AttributeScript.wrappedBytes(bodyBytes: body + size) > sudoCommandBytes {
                chunks.append(current)
                current = []
                body = emptyBody
            }
            current.append(item)
            body += size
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

    /// Whether `mode` takes the owner's read or search permission from a folder: its contents
    /// could no longer be listed, so it is set only after them.
    static func closesFolder(_ mode: Permissions) -> Bool {
        mode.mode & 0o500 != 0o500
    }

    /// The contents of `folder`, depth first, without following links: files get
    /// `innerFileMode`, folders `innerFolderMode`. A folder's mode is set before its contents are
    /// listed (it may be what lets the owner in), unless it takes the owner's read or search
    /// permission away (`closesFolder`): then after them. false when the server refused for lack
    /// of permission and sudo may help.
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
                let mode = change.innerFolderMode.flatMap { entry.permissions != $0 ? $0 : nil }
                let modeAfterWalk = mode.map(Self.closesFolder) == true
                if let mode, !modeAfterWalk {
                    guard try await setMode(entry.path, mode) else { return false }
                }
                guard try await walk(entry.path) else { return false }
                if let mode, modeAfterWalk {
                    guard try await setMode(entry.path, mode) else { return false }
                }
                countOne()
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
