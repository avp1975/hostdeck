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
}
