import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct SessionAttributesTests {
    // MARK: Helpers

    private static func file(_ path: String, _ mode: UInt16?) -> RemoteItem {
        RemoteItem(path: path, name: (path as NSString).lastPathComponent, kind: .file, size: 1,
                   permissions: mode.map { Permissions(mode: $0) }, owner: "u", group: "u")
    }

    private static func dir(_ path: String, _ mode: UInt16?) -> RemoteItem {
        RemoteItem(path: path, name: (path as NSString).lastPathComponent, kind: .directory,
                   permissions: mode.map { Permissions(mode: $0) }, owner: "u", group: "u")
    }

    private static func link(_ path: String) -> RemoteItem {
        RemoteItem(path: path, name: (path as NSString).lastPathComponent, kind: .symlink(target: .directory),
                   permissions: Permissions(mode: 0o777))
    }

    /// What a command that ran answers: the marker first, then `stdout`.
    nonisolated private static func ran(_ status: Int = 0, stderr: String = "") -> Result<CommandResult, RemoteError> {
        .success(CommandResult(exitStatus: status, stdout: Array((Session.commandRanMarker + "\n").utf8),
                               stderr: Array(stderr.utf8)))
    }

    private func connected(_ factory: FakeConnectionFactory, _ items: [RemoteItem],
                           server: Server = keyServer(initialPath: "/d"),
                           password: String? = nil) async throws -> Session {
        factory.fileSystem.setListing("/d", items)
        let manager = makeManager(factory)
        await manager.connect(server, forceNew: false, initialPassword: password)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        factory.fileSystem.clearCalls()
        return session
    }

    private func mode(_ factory: FakeConnectionFactory, _ path: String) -> UInt16? {
        factory.fileSystem.listing(RemotePath.parent(path))?.first { $0.path == path }?.permissions?.mode
    }

    private func groupWrite(_ items: [RemoteItem]) -> PermissionsEdit {
        var edit = PermissionsEdit(originals: items.map(\.permissions))
        edit.set(.group, .write, on: true)
        return edit
    }

    private func item(_ session: Session, _ path: String) throws -> RemoteItem {
        try #require(session.items.first { $0.path == path })
    }

    // MARK: Permissions

    @Test func onlyTouchedBitsPerItem() async throws {
        let factory = FakeConnectionFactory()
        let items = [Self.file("/d/a", 0o644), Self.file("/d/b", 0o4700), Self.dir("/d/c", 0o2755),
                     Self.file("/d/e", 0o664)]
        let session = try await connected(factory, items)
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(permissions: groupWrite(session.items)), progress: { _ in })
        #expect(outcome == .done)
        #expect(mode(factory, "/d/a") == 0o664)
        #expect(mode(factory, "/d/b") == 0o4720)
        #expect(mode(factory, "/d/c") == 0o2775)
        // Already as asked: nothing sent for it.
        #expect(factory.fileSystem.calls(.chmod) == ["chmod /d/a", "chmod /d/b", "chmod /d/c"])
        // The listing is refreshed at the end.
        #expect(try item(session, "/d/a").permissions?.mode == 0o664)
        // No owner or group asked: no command.
        #expect(factory.lastConnection?.commandRuns.isEmpty == true)
    }

    @Test func recursiveWalkSkipsLinks() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        let session = try await connected(factory, [Self.dir("/d/top", 0o700), Self.link("/d/ln")])
        fs.setListing("/d/top", [Self.file("/d/top/f", 0o600), Self.dir("/d/top/sub", 0o700), Self.link("/d/top/out")])
        fs.setListing("/d/top/sub", [Self.file("/d/top/sub/g", 0o600)])
        // What the links lead to: never listed or changed.
        fs.setListing("/d/top/out", [Self.file("/d/top/out/x", 0o600)])
        fs.setListing("/d/ln", [Self.file("/d/ln/y", 0o600)])
        var edit = PermissionsEdit(originals: session.items.map(\.permissions))
        edit.setOctalText("750")
        let change = AttributeChange(permissions: edit, recursive: true, innerFileMode: Permissions(mode: 0o640),
                                     innerFolderMode: Permissions(mode: 0o750))
        let outcome = try await session.changeAttributes(session.items, change, progress: { _ in })

        // The selected link is reported, not changed.
        guard case .partial(let failures) = outcome else {
            Issue.record("expected .partial, got \(outcome)")
            return
        }
        #expect(failures.map(\.path) == ["/d/ln"])
        #expect(mode(factory, "/d/top") == 0o750)
        #expect(mode(factory, "/d/top/f") == 0o640)
        #expect(mode(factory, "/d/top/sub") == 0o750)
        #expect(mode(factory, "/d/top/sub/g") == 0o640)
        #expect(mode(factory, "/d/ln") == 0o777)
        #expect(mode(factory, "/d/top/out") == 0o777)
        #expect(mode(factory, "/d/top/out/x") == 0o600)
        #expect(mode(factory, "/d/ln/y") == 0o600)
        let touched = fs.calls(.chmod) + fs.calls(.list)
        #expect(!touched.contains { $0.contains("/d/ln") || $0.contains("/d/top/out") }, "\(touched)")
    }

    /// A folder is listed with the mode it has while it is walked: a new mode that takes the
    /// owner's read or search away (Folders: 644) is set after the folder's contents, one that
    /// gives them (Folders: 755 over 600) before.
    @Test func folderModesNeverLockTheWalkOut() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.refusesClosedFolders = true
        let session = try await connected(factory, [Self.dir("/d/top", 0o755), Self.dir("/d/shut", 0o600)])
        fs.setListing("/d/top", [Self.dir("/d/top/sub", 0o755), Self.file("/d/top/f", 0o644)])
        fs.setListing("/d/top/sub", [Self.dir("/d/top/sub/deep", 0o755)])
        fs.setListing("/d/top/sub/deep", [Self.file("/d/top/sub/deep/g", 0o644)])
        fs.setListing("/d/shut", [Self.dir("/d/shut/in", 0o600)])
        fs.setListing("/d/shut/in", [Self.file("/d/shut/in/h", 0o600)])

        // Folders: 644, the selected folder too (typed octal value).
        var closing = PermissionsEdit(originals: [Permissions(mode: 0o755)])
        closing.setOctalText("644")
        let closed = try await session.changeAttributes(
            [try item(session, "/d/top")],
            AttributeChange(permissions: closing, recursive: true, innerFolderMode: Permissions(mode: 0o644)),
            progress: { _ in })
        #expect(closed == .done)
        #expect(mode(factory, "/d/top") == 0o644)
        #expect(mode(factory, "/d/top/sub") == 0o644)
        #expect(mode(factory, "/d/top/sub/deep") == 0o644)
        #expect(mode(factory, "/d/top/f") == 0o644)
        // Each folder after its contents.
        #expect(fs.calls(.chmod) == ["chmod /d/top/sub/deep", "chmod /d/top/sub", "chmod /d/top"])

        // Folders: 755 over folders that are closed now: each opens before it is listed.
        var opening = PermissionsEdit(originals: [Permissions(mode: 0o600)])
        opening.setOctalText("755")
        fs.clearCalls()
        let opened = try await session.changeAttributes(
            [try item(session, "/d/shut")],
            AttributeChange(permissions: opening, recursive: true, innerFileMode: Permissions(mode: 0o644),
                            innerFolderMode: Permissions(mode: 0o755)),
            progress: { _ in })
        #expect(opened == .done)
        #expect(mode(factory, "/d/shut") == 0o755)
        #expect(mode(factory, "/d/shut/in") == 0o755)
        #expect(mode(factory, "/d/shut/in/h") == 0o644)
        #expect(fs.calls(.chmod) == ["chmod /d/shut", "chmod /d/shut/in", "chmod /d/shut/in/h"])
    }

    @Test func recursionWithoutInnerModesDoesNotWalk() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.dir("/d/top", 0o755)])
        factory.fileSystem.setListing("/d/top", [Self.file("/d/top/f", 0o600)])
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(permissions: groupWrite(session.items), recursive: true), progress: { _ in })
        #expect(outcome == .done)
        #expect(mode(factory, "/d/top") == 0o775)
        #expect(mode(factory, "/d/top/f") == 0o600)
        #expect(factory.fileSystem.calls(.list) == ["list /d"])  // the refresh only
    }

    @Test func unknownPermissionsNeedAnOctalValue() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", nil), Self.file("/d/b", 0o600)])
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(permissions: groupWrite(session.items)), progress: { _ in })
        guard case .partial(let failures) = outcome else {
            Issue.record("expected .partial, got \(outcome)")
            return
        }
        #expect(failures.map(\.path) == ["/d/a"])
        #expect(failures.first?.reason == .other(loc("The current permissions are unknown, so only a full octal value can be applied.")))
        #expect(mode(factory, "/d/b") == 0o620)

        // A typed octal value is applied whatever the old permissions were.
        var octal = PermissionsEdit(originals: session.items.map(\.permissions))
        octal.setOctalText("640")
        let applied = try await session.changeAttributes(
            [try item(session, "/d/a")], AttributeChange(permissions: octal), progress: { _ in })
        #expect(applied == .done)
        #expect(mode(factory, "/d/a") == 0o640)
    }

    @Test func permissionDeniedAsksForSudo() async throws {
        let factory = FakeConnectionFactory()
        let items = [Self.file("/d/a", 0o644), Self.file("/d/b", 0o644), Self.file("/d/c", 0o644)]
        let session = try await connected(factory, items)
        factory.fileSystem.setError(.chmod, "/d/b", .permissionDenied(action: .chmod, path: "/d/b", user: "tester"))
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(permissions: groupWrite(session.items)), progress: { _ in })
        #expect(outcome == .needsSudo)
        // Stopped there: the rest is left for the run with sudo.
        #expect(factory.fileSystem.calls(.chmod) == ["chmod /d/a", "chmod /d/b"])
    }

    @Test func listingDeniedInTheWalkAsksForSudo() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.dir("/d/top", 0o755)])
        factory.fileSystem.setListing("/d/top", [])
        factory.fileSystem.setError(.list, "/d/top", .permissionDenied(action: .list, path: "/d/top", user: "tester"))
        let change = AttributeChange(recursive: true, innerFileMode: Permissions(mode: 0o644))
        #expect(try await session.changeAttributes(session.items, change, progress: { _ in }) == .needsSudo)
    }

    @Test func ownerCommandRefusedAsksForSudoBeforeAnyChmod() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        factory.lastConnection?.commandHandler = { _ in
            Self.ran(1, stderr: "chgrp: changing group of '/d/a': Operation not permitted\n")
        }
        let change = AttributeChange(permissions: groupWrite(session.items), group: "staff")
        #expect(try await session.changeAttributes(session.items, change, progress: { _ in }) == .needsSudo)
        #expect(factory.fileSystem.calls(.chmod).isEmpty)
        // Permission denied (an unreadable folder in `chgrp -R`) asks for sudo too.
        factory.lastConnection?.commandHandler = { _ in
            Self.ran(1, stderr: "chgrp: cannot read directory '/d/a/x': Permission denied\n")
        }
        #expect(try await session.changeAttributes(session.items, change, progress: { _ in }) == .needsSudo)
        #expect(session.canChangeOwner)
    }

    @Test func otherFailureIsPartial() async throws {
        let factory = FakeConnectionFactory()
        let items = [Self.file("/d/a", 0o644), Self.file("/d/b", 0o644), Self.file("/d/c", 0o644)]
        let session = try await connected(factory, items)
        factory.fileSystem.setError(.chmod, "/d/b", .notFound(path: "/d/b"))
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(permissions: groupWrite(session.items)), progress: { _ in })
        #expect(outcome == .partial([AttributeFailure(path: "/d/b", reason: .notFound(path: "/d/b"))]))
        // The others are still changed.
        #expect(mode(factory, "/d/a") == 0o664)
        #expect(mode(factory, "/d/c") == 0o664)
    }

    @Test func failedOwnerCommandIsPartialForItsItemsAndPermissionsGoOn() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644), Self.file("/d/b", 0o644)])
        // A login shell's startup file that cannot read something does not ask for sudo.
        factory.lastConnection?.commandHandler = { _ in
            Self.ran(1, stderr: "sh: /home/u/.profile: Permission denied\nchgrp: invalid group: 'nosuch'\n")
        }
        let change = AttributeChange(permissions: groupWrite(session.items), group: "nosuch")
        let outcome = try await session.changeAttributes(session.items, change, progress: { _ in })
        guard case .partial(let failures) = outcome else {
            Issue.record("expected .partial, got \(outcome)")
            return
        }
        #expect(failures.map(\.path) == ["/d/a", "/d/b"])
        #expect(failures.allSatisfy { $0.reason.userMessage.contains("chgrp: invalid group: 'nosuch'") })
        #expect(mode(factory, "/d/a") == 0o664)
        #expect(mode(factory, "/d/b") == 0o664)

        // A command that ended without a status (255) is a plain failure as well.
        factory.lastConnection?.commandHandler = { _ in Self.ran(255) }
        let closed = try await session.changeAttributes(session.items, AttributeChange(group: "staff"), progress: { _ in })
        #expect(closed == .partial(["/d/a", "/d/b"].map {
            AttributeFailure(path: $0, reason: .other(loc("The owner or group was not changed (exit status \("255")).")))
        }))
    }

    // MARK: Owner and group

    @Test func ownerCommandRunsBeforePermissions() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.dir("/d/top", 0o2755), Self.file("/d/a", 0o4755)])
        factory.fileSystem.setListing("/d/top", [Self.file("/d/top/f", 0o600)])
        let chmodsBefore = Mutex<[Int]>([])
        let fs = factory.fileSystem
        factory.lastConnection?.commandHandler = { _ in
            chmodsBefore.withLock { $0.append(fs.calls(.chmod).count) }
            return Self.ran()
        }
        #expect(session.canChangeOwner)
        var edit = PermissionsEdit(originals: session.items.map(\.permissions))
        edit.set(.others, .read, on: false)
        let change = AttributeChange(permissions: edit, owner: "www-data", group: "web", recursive: true,
                                     innerFileMode: Permissions(mode: 0o644))
        #expect(try await session.changeAttributes(session.items, change, progress: { _ in }) == .done)

        // chown clears setuid/setgid on Linux: the owner command first, the exact modes after it.
        #expect(chmodsBefore.withLock { $0 } == [0])
        #expect(mode(factory, "/d/top") == 0o2751)
        #expect(mode(factory, "/d/a") == 0o4751)
        #expect(mode(factory, "/d/top/f") == 0o644)
        let run = try #require(factory.lastConnection?.commandRuns.first)
        let script = try #require(run.script)
        #expect(script.hasPrefix("LC_ALL=C; export LC_ALL; "))
        #expect(script.contains("chown -R -- www-data:web '/d/top' 2>&3 || rc=1"))
        #expect(script.contains("chown -- www-data:web '/d/a' 2>&3 || rc=1"))
        // Permissions go over SFTP, never in the command.
        #expect(!script.contains("chmod"))
        #expect(run.input.isEmpty)
        #expect(run.timeout == Session.recursiveOwnerCommandTimeout)
    }

    @Test func emptyOwnerAndGroupChangeNothing() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        factory.lastConnection?.commandHandler = { _ in Self.ran() }
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(owner: "", group: ""), progress: { _ in })
        #expect(outcome == .done)
        #expect(factory.lastConnection?.commandRuns.isEmpty == true)
    }

    @Test func invalidNamesChangeNothing() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        factory.lastConnection?.commandHandler = { _ in Self.ran() }
        for change in [AttributeChange(permissions: groupWrite(session.items), owner: "bad name"),
                       AttributeChange(permissions: groupWrite(session.items), group: "x;rm")] {
            await #expect(throws: RemoteError.other(loc("Invalid user or group name."))) {
                try await session.changeAttributes(session.items, change, progress: { _ in })
            }
        }
        #expect(factory.lastConnection?.commandRuns.isEmpty == true)
        #expect(factory.fileSystem.calls(.chmod).isEmpty)
    }

    @Test func refusedCommandTurnsOwnerOff() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in .failure(.commandRefused) }
        #expect(session.canChangeOwner)
        let change = AttributeChange(permissions: groupWrite(session.items), group: "staff")
        await #expect(throws: RemoteError.commandRefused) {
            try await session.changeAttributes(session.items, change, progress: { _ in })
        }
        #expect(!session.canChangeOwner)
        #expect(factory.fileSystem.calls(.chmod).isEmpty)
        // Not asked again in this tab.
        await #expect(throws: RemoteError.other(loc("This account cannot run commands on the server, so the owner and group cannot be changed."))) {
            try await session.changeAttributes(session.items, change, progress: { _ in })
        }
        #expect(connection.commandRuns.count == 1)
    }

    @Test func commandThatNeverRanTurnsOwnerOff() async throws {
        // An SFTP-only account (ForceCommand internal-sftp) runs its forced command instead,
        // which ends with status 0 and without the marker.
        for answer: Result<CommandResult, RemoteError> in [
            .success(CommandResult(exitStatus: 0, stdout: [], stderr: [])),
            .success(CommandResult(exitStatus: 1, stdout: [], stderr: Array("This account is currently not available.\n".utf8))),
            .failure(.shellUnavailable(reason: "no commands")),
        ] {
            let factory = FakeConnectionFactory()
            let session = try await connected(factory, [Self.file("/d/a", 0o644)])
            factory.lastConnection?.commandHandler = { _ in answer }
            await #expect(throws: RemoteError.self) {
                try await session.changeAttributes(session.items, AttributeChange(group: "staff"), progress: { _ in })
            }
            #expect(!session.canChangeOwner)
        }
    }

    @Test func timeoutSaysTheCommandMayStillRun() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        factory.lastConnection?.commandHandler = { _ in .failure(.timeout) }
        let change = AttributeChange(permissions: groupWrite(session.items), group: "staff")
        await #expect(throws: RemoteError.other(loc("The server did not finish changing the owner and group in time. The command may still be running on the server."))) {
            try await session.changeAttributes(session.items, change, progress: { _ in })
        }
        #expect(factory.fileSystem.calls(.chmod).isEmpty)
        #expect(session.canChangeOwner)
        #expect(factory.lastConnection?.commandRuns.first?.timeout == Session.ownerCommandTimeout)
    }

    @Test func bigSelectionsAreSplitIntoSeveralCommands() async throws {
        let factory = FakeConnectionFactory()
        let many = (0..<450).map { Self.file("/d/f\($0)", 0o644) }
        let session = try await connected(factory, many)
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in Self.ran() }
        #expect(try await session.changeAttributes(session.items, AttributeChange(group: "staff"), progress: { _ in }) == .done)
        let counts = connection.commandRuns.map { ($0.script ?? "").components(separatedBy: "chgrp -- staff").count - 1 }
        #expect(counts == [200, 200, 50])

        // Long paths: no command carries more than 64 KiB of them.
        let long = String(repeating: "x", count: 10_000)
        let longItems = (0..<10).map { Self.file("/d/\(long)\($0)", 0o644) }
        factory.fileSystem.setListing("/d", longItems)
        try await session.refresh()
        let before = connection.commandRuns.count
        #expect(try await session.changeAttributes(session.items, AttributeChange(group: "staff"), progress: { _ in }) == .done)
        let runs = connection.commandRuns.dropFirst(before)
        #expect(runs.count == 2)
        #expect(runs.allSatisfy { $0.command.utf8.count < 128 * 1024 })
    }

    @Test func progressCountsItems() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.dir("/d/top", 0o755), Self.file("/d/a", 0o644)])
        factory.fileSystem.setListing("/d/top", [Self.file("/d/top/f", 0o600), Self.file("/d/top/g", 0o600)])
        let seen = Mutex<[Int]>([])
        let change = AttributeChange(permissions: groupWrite(session.items), recursive: true,
                                     innerFileMode: Permissions(mode: 0o644))
        _ = try await session.changeAttributes(session.items, change) { n in seen.withLock { $0.append(n) } }
        #expect(seen.withLock { $0 } == [1, 2, 3, 4])

        // Owner and group only: each command reports the items it covered.
        factory.lastConnection?.commandHandler = { _ in Self.ran() }
        let ownerSeen = Mutex<[Int]>([])
        _ = try await session.changeAttributes(session.items, AttributeChange(group: "staff")) { n in
            ownerSeen.withLock { $0.append(n) }
        }
        #expect(ownerSeen.withLock { $0 } == [2])
    }

    // MARK: FTP

    @Test func ftpChangesPermissionsRecursivelyButNeverOwner() async throws {
        let factory = FakeConnectionFactory()
        let server = Server(name: "f", proto: .ftp, host: "f.example", port: 21, user: "u", auth: .password,
                            initialPath: "/d")
        let session = try await connected(factory, [Self.dir("/d/top", 0o755)], server: server, password: "pw")
        factory.fileSystem.setListing("/d/top", [Self.file("/d/top/f", 0o600)])
        #expect(!session.canChangeOwner)
        await #expect(throws: RemoteError.other(loc("The owner and group cannot be changed over FTP."))) {
            try await session.changeAttributes(session.items, AttributeChange(group: "staff"), progress: { _ in })
        }
        #expect(factory.fileSystem.calls(.chmod).isEmpty)

        let change = AttributeChange(permissions: groupWrite(session.items), recursive: true,
                                     innerFileMode: Permissions(mode: 0o644))
        #expect(try await session.changeAttributes(session.items, change, progress: { _ in }) == .done)
        #expect(mode(factory, "/d/top") == 0o775)
        #expect(mode(factory, "/d/top/f") == 0o644)
        #expect(factory.lastConnection?.commandRuns.isEmpty == true)

        // No sudo over FTP: a refusal is reported, not turned into a question.
        let denied = RemoteError.permissionDenied(action: .chmod, path: "/d/top", user: "u")
        factory.fileSystem.setError(.chmod, "/d/top", denied)
        var othersWrite = PermissionsEdit(originals: session.items.map(\.permissions))
        othersWrite.set(.others, .write, on: true)
        let outcome = try await session.changeAttributes(
            session.items, AttributeChange(permissions: othersWrite), progress: { _ in })
        #expect(outcome == .partial([AttributeFailure(path: "/d/top", reason: denied)]))
    }

    // MARK: Sudo

    /// A password with characters a shell would act on; it may appear only in a command's input.
    private static let sudoPassword = "Pa55 w'rd$(id)"

    /// What a sudo command answers: the login side's marker; the script's own marker as well
    /// when sudo ran it.
    nonisolated private static func sudoAnswer(ran: Bool, _ status: Int = 0, stderr: String = "")
        -> Result<CommandResult, RemoteError> {
        let out = Session.commandRanMarker + "\n" + (ran ? Session.sudoRanMarker + "\n" : "")
        return .success(CommandResult(exitStatus: status, stdout: Array(out.utf8), stderr: Array(stderr.utf8)))
    }

    /// The script sudo runs (unquoted from `sudo … sh -c '…'`); nil when the command has no sudo.
    private static func sudoScript(_ run: FakeCommandRun) -> String? {
        guard let outer = run.script, let start = outer.range(of: "-- sh -c '") else { return nil }
        return String(outer[start.upperBound...].dropLast()).replacingOccurrences(of: #"'\''"#, with: "'")
    }

    private static let lecture = """

        We trust you have received the usual lecture from the local System
        Administrator. It usually boils down to these three things:

            #1) Respect the privacy of others.
            #2) Think before you type.
            #3) With great power comes great responsibility.

        For security reasons, the password you type will not be visible.


        """

    @Test func sudoRunsTheWholeChangeAsOneServerCommand() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(
            factory, [Self.dir("/d/top", 0o2755), Self.file("/d/a", 0o4755), Self.link("/d/ln")])
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true) }
        var edit = PermissionsEdit(originals: session.items.map(\.permissions))
        edit.set(.others, .read, on: false)
        let change = AttributeChange(permissions: edit, owner: "www-data", group: "web", recursive: true,
                                     innerFileMode: Permissions(mode: 0o640), innerFolderMode: Permissions(mode: 0o750))
        #expect(!session.hasSudoPassword)
        let outcome = try await session.changeAttributesWithSudo(session.items, change, password: Self.sudoPassword)
        // The rest is done; the selected link is reported as left unchanged.
        #expect(outcome == .partial([AttributeFailure(
            path: "/d/ln", reason: .other(loc("Symbolic links are left unchanged (changing one would change the item it points to).")))]))
        #expect(session.hasSudoPassword)

        // With a password there is no probe: one command, the password on its input only.
        let run = try #require(connection.commandRuns.first)
        #expect(connection.commandRuns.count == 1)
        #expect(run.input == Array((Self.sudoPassword + "\n").utf8))
        #expect(run.timeout == Session.recursiveOwnerCommandTimeout)
        let outer = try #require(run.script)
        #expect(outer.hasPrefix("LC_ALL=C; export LC_ALL; "))
        #expect(outer.contains("sudo -S -p '' -- sh -c "))
        let script = try #require(Self.sudoScript(run))
        #expect(script.hasPrefix("LC_ALL=C; export LC_ALL; printf '%s\\n' \(Session.sudoRanMarker)\n"))
        for line in [
            "chown -R -- www-data:web '/d/top' 2>&3 || rc=1",
            "chmod -- 02751 '/d/top' 2>&3 || rc=1",
            "find -P -- '/d/top' -mindepth 1 ! -type l -type f -exec chmod -- 640 {} + 2>&3 || rc=1",
            "find -P -- '/d/top' -mindepth 1 ! -type l -type d -exec chmod -- 00750 {} + 2>&3 || rc=1",
            "chown -- www-data:web '/d/a' 2>&3 || rc=1",
            "chmod -- 4751 '/d/a' 2>&3 || rc=1",
        ] {
            #expect(script.contains(line), "\(line)")
        }
        // The link is left alone; nothing goes over SFTP.
        #expect(!script.contains("/d/ln"))
        #expect(factory.fileSystem.calls(.chmod).isEmpty)
        // The listing is refreshed at the end.
        #expect(factory.fileSystem.calls(.list) == ["list /d"])
    }

    @Test func withoutAPasswordSudoIsProbedFirst() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        let connection = try #require(factory.lastConnection)
        let change = AttributeChange(group: "web")

        // sudo wants a password: only the probe ran, nothing changed.
        connection.commandHandler = { _ in Self.sudoAnswer(ran: false, 1, stderr: "sudo: a password is required\n") }
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: nil) == .passwordRequired)
        let probe = try #require(connection.commandRuns.first)
        #expect(connection.commandRuns.count == 1)
        #expect(probe.script?.contains("sudo -n -- sh -c ") == true)
        #expect(Self.sudoScript(probe)?.contains("chgrp") == false)
        #expect(probe.input.isEmpty)
        #expect(!session.hasSudoPassword)

        // NOPASSWD: the probe passes, the change runs with `sudo -n`, nothing on its input.
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true) }
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: nil) == .done)
        let runs = connection.commandRuns.dropFirst()
        #expect(runs.count == 2)
        #expect(runs.allSatisfy { $0.input.isEmpty && $0.script?.contains("sudo -n -- sh -c ") == true })
        #expect(runs.last.flatMap(Self.sudoScript)?.contains("chgrp -- web '/d/a' 2>&3 || rc=1") == true)
        #expect(!session.hasSudoPassword)
    }

    @Test func rememberedPasswordIsUsedAndForgottenWhenRejected() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        let connection = try #require(factory.lastConnection)
        let change = AttributeChange(owner: "www-data")
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true) }
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: Self.sudoPassword) == .done)

        // The next run uses it without a probe.
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: nil) == .done)
        #expect(connection.commandRuns.count == 2)
        #expect(connection.commandRuns.last?.input == Array((Self.sudoPassword + "\n").utf8))

        // Changed on the server since: forgotten, and asked for again (not "wrong": it was not typed now).
        connection.commandHandler = { _ in
            Self.sudoAnswer(ran: false, 1, stderr: "Sorry, try again.\n\nsudo: no password was provided\nsudo: 1 incorrect password attempt\n")
        }
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: nil) == .passwordRequired)
        #expect(!session.hasSudoPassword)
    }

    @Test func classifiesSudoMessages() async throws {
        let notFound = "chown: cannot access '/d/Sorry, try again.': No such file or directory"
        let cases: [(answer: Result<CommandResult, RemoteError>, outcome: SudoOutcome, remembered: Bool)] = [
            (Self.sudoAnswer(ran: true), .done, true),
            (Self.sudoAnswer(ran: false, 1, stderr: "Sorry, try again.\n\nsudo: no password was provided\nsudo: 1 incorrect password attempt\n"),
             .wrongPassword, false),
            (Self.sudoAnswer(ran: false, 1, stderr: "Sorry, try again.\nSorry, try again.\nsudo: 3 incorrect password attempts\n"),
             .wrongPassword, false),
            (Self.sudoAnswer(ran: false, 1, stderr: Self.lecture + "u is not in the sudoers file.\nThis incident has been reported to the administrator.\n"),
             .notPermitted, false),
            (Self.sudoAnswer(ran: false, 1, stderr: "u is not in the sudoers file.  This incident will be reported.\n"),
             .notPermitted, false),
            (Self.sudoAnswer(ran: false, 1, stderr: "Sorry, user u is not allowed to execute '/bin/sh -c x' as root on h.\n"),
             .notPermitted, false),
            (Self.sudoAnswer(ran: false, 1, stderr: "sudo: sorry, you must have a tty to run sudo\n"), .needsTerminal, false),
            (Self.sudoAnswer(ran: false, 1, stderr: "sudo: a terminal is required to read the password; either use the -S option to read from standard input or configure an askpass helper\n"),
             .needsTerminal, false),
            // A login shell's startup noise comes first; sudo's own line decides.
            (Self.sudoAnswer(ran: false, 1, stderr: "sh: /home/u/.profile: Permission denied\nsudo: a password is required\n"),
             .passwordRequired, false),
            (Self.sudoAnswer(ran: false, 127, stderr: "sh: 1: sudo: not found\n"), .failed("sh: 1: sudo: not found"), false),
            // Closed without a status: a plain failure.
            (Self.sudoAnswer(ran: false, 255), .failed(loc("The command ended with exit status \("255").")), false),
            // sudo ran the script (the password was right): the tools' first error, past the lecture.
            (Self.sudoAnswer(ran: true, 1, stderr: Self.lecture + "chown: invalid user: 'nosuch'\nchown: invalid user: 'nosuch'\n"),
             .failed("chown: invalid user: 'nosuch'"), true),
            // sudo's own warnings (a host name it cannot resolve) come before the tools' lines,
            // which tell what went wrong.
            (Self.sudoAnswer(ran: true, 1, stderr: "sudo: unable to resolve host h: Name or service not known\nchown: invalid user: 'nosuch'\n"),
             .failed("chown: invalid user: 'nosuch'"), true),
            (Self.sudoAnswer(ran: true, 1, stderr: "sudo: unable to resolve host h: Name or service not known\n"),
             .failed("sudo: unable to resolve host h: Name or service not known"), true),
            // A path that reads like a sudo message is still the tool's.
            (Self.sudoAnswer(ran: true, 1, stderr: notFound + "\n"), .failed(notFound), true),
            // Should the password ever show up in the error output, it is masked.
            (Self.sudoAnswer(ran: true, 1, stderr: "chown: invalid user: '\(Self.sudoPassword)'\n"),
             .failed("chown: invalid user: '•••'"), true),
            // The command never ran (an SFTP-only account), or the server refused it.
            (.success(CommandResult(exitStatus: 0, stdout: [], stderr: [])), .noShell, false),
            (.success(CommandResult(exitStatus: 1, stdout: [], stderr: Array("This account is currently not available.\n".utf8))),
             .noShell, false),
            (.failure(.commandRefused), .noShell, false),
            (.failure(.shellUnavailable(reason: "no commands")), .noShell, false),
        ]
        for (answer, expected, remembered) in cases {
            let factory = FakeConnectionFactory()
            let session = try await connected(factory, [Self.file("/d/a", 0o644)])
            factory.lastConnection?.commandHandler = { _ in answer }
            let outcome = try await session.changeAttributesWithSudo(
                session.items, AttributeChange(owner: "nosuch"), password: Self.sudoPassword)
            #expect(outcome == expected, "\(answer)")
            #expect(session.hasSudoPassword == remembered, "\(answer)")
            #expect(!"\(outcome)".contains(Self.sudoPassword))
            if expected == .noShell { #expect(!session.canChangeOwner) }
        }
    }

    @Test func sudoReportsTheItemsItLeftUnchanged() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(
            factory, [Self.link("/d/ln"), Self.file("/d/u", nil), Self.file("/d/a", 0o644)])
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true) }
        let items = try ["/d/ln", "/d/u", "/d/a"].map { try item(session, $0) }
        let change = AttributeChange(permissions: groupWrite(items), owner: "www-data")
        let outcome = try await session.changeAttributesWithSudo(items, change, password: nil)
        // The link is left alone; of /d/u only the owner changes (its permissions are unknown).
        #expect(outcome == .partial([
            AttributeFailure(path: "/d/ln", reason: .other(loc("Symbolic links are left unchanged (changing one would change the item it points to)."))),
            AttributeFailure(path: "/d/u", reason: .other(loc("The current permissions are unknown, so only a full octal value can be applied."))),
        ]))
        let script = try #require(connection.commandRuns.last.flatMap(Self.sudoScript))
        #expect(script.contains("chown -- www-data '/d/u' 2>&3 || rc=1"))
        #expect(!script.contains("chmod -- 664 '/d/u'") && !script.contains("chmod -- 0664 '/d/u'"))
        #expect(script.contains("chmod -- 664 '/d/a' 2>&3 || rc=1"))
        #expect(!script.contains("/d/ln"))

        // Nothing left to do: the report, without any command.
        let before = connection.commandRuns.count
        let unchanged = try ["/d/ln", "/d/u"].map { try item(session, $0) }
        let none = try await session.changeAttributesWithSudo(
            unchanged, AttributeChange(permissions: groupWrite(unchanged)), password: Self.sudoPassword)
        #expect(none == .partial([
            AttributeFailure(path: "/d/ln", reason: .other(loc("Symbolic links are left unchanged (changing one would change the item it points to)."))),
            AttributeFailure(path: "/d/u", reason: .other(loc("The current permissions are unknown, so only a full octal value can be applied."))),
        ]))
        #expect(connection.commandRuns.count == before)
        #expect(!session.hasSudoPassword)

        // A failed command stays a failure.
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true, 1, stderr: "chown: invalid user: 'www-data'\n") }
        let failed = try await session.changeAttributesWithSudo(items, change, password: nil)
        #expect(failed == .failed("chown: invalid user: 'www-data'"))
    }

    @Test func sudoTimeoutSaysTheCommandMayStillRun() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory, [Self.file("/d/a", 0o644)])
        factory.lastConnection?.commandHandler = { _ in .failure(.timeout) }
        await #expect(throws: RemoteError.other(loc("The server did not finish the change in time. The command may still be running on the server."))) {
            try await session.changeAttributesWithSudo(session.items, AttributeChange(owner: "www-data"), password: Self.sudoPassword)
        }
        #expect(!session.hasSudoPassword)
        #expect(factory.lastConnection?.commandRuns.first?.timeout == Session.ownerCommandTimeout)
    }

    @Test func sudoAfterARefusedCommandOrOverFTPIsNoShell() async throws {
        let factory = FakeConnectionFactory()
        let server = Server(name: "f", proto: .ftp, host: "f.example", port: 21, user: "u", auth: .password, initialPath: "/d")
        let ftp = try await connected(factory, [Self.file("/d/a", 0o644)], server: server, password: "pw")
        #expect(try await ftp.changeAttributesWithSudo(ftp.items, AttributeChange(owner: "x"), password: nil) == .noShell)
        #expect(factory.lastConnection?.commandRuns.isEmpty == true)
    }

    @Test func passwordNeverInCommandText() async throws {
        let factory = FakeConnectionFactory()
        // Enough items for several commands, with quotes in their names.
        let many = (0..<450).map { Self.file("/d/it's \($0)", 0o644) }
        let session = try await connected(factory, many)
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true) }
        var edit = PermissionsEdit(originals: session.items.map(\.permissions))
        edit.set(.group, .write, on: true)
        let change = AttributeChange(permissions: edit, owner: "www-data")
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: Self.sudoPassword) == .done)
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: nil) == .done)
        let runs = connection.commandRuns
        #expect(runs.count >= 4)
        for run in runs {
            #expect(!run.command.contains(Self.sudoPassword))
            #expect(run.script?.contains(Self.sudoPassword) == false)
            // Nor a part of it, nor its shell-quoted form.
            for fragment in ["Pa55 w", RemotePath.shellQuote(Self.sudoPassword)] {
                #expect(!run.command.contains(fragment))
                #expect(run.script?.contains(fragment) == false)
                #expect(Self.sudoScript(run)?.contains(fragment) == false)
            }
            #expect(run.input == Array((Self.sudoPassword + "\n").utf8))
        }
        // Every item is in exactly one command.
        let covered = runs.prefix(runs.count / 2).compactMap(Self.sudoScript).map {
            $0.components(separatedBy: "chown -- www-data ").count - 1
        }
        #expect(covered.reduce(0, +) == 450)
    }

    @Test func bigSudoCommandsStayUnderTheArgumentLimit() async throws {
        let factory = FakeConnectionFactory()
        // Long names full of quotes: each grows when the script is quoted again for sudo.
        let long = String(repeating: "'x", count: 300)
        let items = (0..<60).map { Self.dir("/d/\(long)\($0)", 0o755) }
        let session = try await connected(factory, items)
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in Self.sudoAnswer(ran: true) }
        var edit = PermissionsEdit(originals: session.items.map(\.permissions))
        edit.set(.group, .write, on: true)
        let change = AttributeChange(permissions: edit, owner: "www-data", recursive: true,
                                     innerFileMode: Permissions(mode: 0o644), innerFolderMode: Permissions(mode: 0o755))
        #expect(try await session.changeAttributesWithSudo(session.items, change, password: nil) == .done)
        let runs = connection.commandRuns.dropFirst()  // after the probe
        #expect(runs.count > 1)
        #expect(runs.allSatisfy { $0.command.utf8.count <= Session.sudoCommandBytes }, "\(runs.map { $0.command.utf8.count })")
        // Sized from the command as sent: full batches come close to the limit.
        #expect(runs.dropLast().allSatisfy { $0.command.utf8.count > Session.sudoCommandBytes - 16 * 1024 },
                "\(runs.map { $0.command.utf8.count })")
        let chowns = runs.compactMap(Self.sudoScript).map { $0.components(separatedBy: "chown -R -- www-data ").count - 1 }
        #expect(chowns.reduce(0, +) == 60)
    }

    @Test func passwordForgottenOnConnectionLoss() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/d", [Self.file("/d/a", 0o644)])
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(50))
        await manager.connect(keyServer(initialPath: "/d"), forceNew: false)
        let session = try #require(manager.sessions.first)
        let change = AttributeChange(owner: "www-data")
        func remember() async throws {
            factory.lastConnection?.commandHandler = { _ in Self.sudoAnswer(ran: true) }
            #expect(try await session.changeAttributesWithSudo(session.items, change, password: Self.sudoPassword) == .done)
            #expect(session.hasSudoPassword)
        }

        // A drop: forgotten at once, before the automatic reconnect, and not back after it.
        try await remember()
        try #require(factory.lastConnection).simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        #expect(!session.hasSudoPassword)
        #expect(await waitUntil { session.state == .connected && factory.connectCount == 2 })
        #expect(!session.hasSudoPassword)

        // A drop followed by a manual reconnect.
        try await remember()
        try #require(factory.lastConnection).simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(!session.hasSudoPassword)

        // The connection drops while the command runs: its success is not remembered.
        let connection = try #require(factory.lastConnection)
        connection.commandHandler = { _ in
            connection.simulateDisconnect()
            return Self.sudoAnswer(ran: true)
        }
        _ = try? await session.changeAttributesWithSudo(session.items, change, password: Self.sudoPassword)
        #expect(await waitUntil { session.state != .connected })
        #expect(!session.hasSudoPassword)
        #expect(await waitUntil { session.state == .connected })

        // Closing the tab.
        try await remember()
        await manager.close(session.id)
        #expect(!session.hasSudoPassword)
    }
}
