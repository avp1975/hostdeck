import Foundation
import HostdeckSSH
import Testing
@testable import HostdeckCore

/// `TransferManager.paste` against the stand. Every test works in its own folders in /config/rw and
/// in /dev/shm, which is another disk, and removes them.
@Suite("Paste on the server (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
@MainActor final class PasteStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()
    private let q = RemotePath.shellQuote

    deinit { knownHosts.remove() }

    private struct Place {
        let manager: TransferManager
        let connection: SSHConnection
        let helper: SSHConnection
        let base: String
        /// A folder on another disk.
        let other: String
    }

    private func connect() async throws -> SSHConnection {
        try await SSHConnection.open(server: stand.server(), credentials: Credentials(password: stand.password),
                                     knownHosts: knownHosts.store, decide: { _, _ in true })
    }

    private func makeManager(_ connection: SSHConnection) -> TransferManager {
        TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                        local: RealLocalFileSystem())
    }

    @discardableResult
    private func sh(_ connection: SSHConnection, _ command: String) async throws -> String {
        let result = try await connection.runCommand(AttributeScript.wrapped(command, sudo: .none), input: [], timeout: .seconds(60))
        #expect(result.exitStatus == 0, "\(command): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
    }

    private func withPlace(_ body: (Place) async throws -> Void) async throws {
        let helper = try await connect(), connection = try await connect()
        let name = "paste-\(UUID().uuidString)"
        let place = Place(manager: makeManager(connection), connection: connection, helper: helper,
                          base: "/config/rw/\(name)", other: "/dev/shm/\(name)")
        var failure: Error?
        do {
            try await sh(helper, "mkdir -p \(place.base)/src \(place.base)/dst \(place.other)")
            try await body(place)
        } catch {
            failure = error
        }
        _ = try? await sh(helper, "chmod -R u+rwx \(place.base) \(place.other); rm -rf -- \(place.base) \(place.other)")
        await connection.close()
        await helper.close()
        if let failure { throw failure }
    }

    private func copier(_ connection: any RemoteConnection) -> ServerCopier { ServerCopier(connection) {} }

    /// An account that gets the SFTP server whatever it asks to run. (The stand's own SFTP-only
    /// account does run commands.)
    private func refusingCopier(_ place: Place) -> ServerCopier {
        copier(RewrittenCommands(place.connection) { _ in "/usr/lib/ssh/sftp-server" })
    }

    private func items(_ place: Place, _ folder: String, _ names: String...) async throws -> [RemoteItem] {
        let listed = try await place.connection.transferFileSystem().list(folder)
        return try names.map { name in try #require(listed.first { ExactText($0.name) == ExactText(name) }, "\(name)") }
    }

    private func names(_ place: Place, _ folder: String) async throws -> [String] {
        try await sh(place.helper, "ls -A \(q(folder))").split(separator: "\n").map(String.init).sorted()
    }

    private func done(_ job: TransferJob) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(60)
        while job.isActive {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("it did not happen in 20 s")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private let listing = "find . -exec stat -c '%n %A %Y %N' {} + | sort"

    @Test func copiesAndMoves() async throws {
        try await withPlace { place in
            let odd = ["-rf", " it's $(touch pwned) ", "caf\u{e9}", "cafe\u{301}", "new\nline"]
            try await sh(place.helper, """
                cd \(place.base)/src; mkdir -p site/ro; echo 1 > site/a; echo 2 > site/ro/b; ln -s a site/link; ln -s site dir
                chmod 640 site/a; chmod 555 site/ro; ln -s nowhere ../dst/dir
                """)
            for name in odd { try await sh(place.helper, "cd \(place.base)/src; printf %s \(q(name)) > ./\(q(name))") }
            let source = place.base + "/src", target = place.base + "/dst"

            let copy = place.manager.paste(try await items(place, source, "site"), to: target, move: false, via: copier(place.connection))
            #expect(await done(copy))
            #expect(copy.state == .finished && copy.failures.isEmpty && !copy.goesThroughMac, "\(copy.failures)")
            let copied = try await sh(place.helper, "cd \(target)/site; \(listing)")
            let original = try await sh(place.helper, "cd \(source)/site; \(listing)")
            #expect(copied == original)

            // Moved by name, byte for byte; the two spellings stay two files.
            let selected = try await place.connection.transferFileSystem().list(source).filter { $0.name != "site" && $0.name != "dir" }
            #expect(selected.count == odd.count)
            let move = place.manager.paste(selected, to: target, move: true, via: copier(place.connection))
            #expect(await done(move))
            #expect(move.failures.isEmpty, "\(move.failures)")
            for name in odd { #expect(try await sh(place.helper, "cat -- \(q(target + "/" + name))") == name) }
            #expect(try await names(place, source) == ["dir", "site"])

            // A broken link in the way is something that is there.
            var asked: [ConflictQuestion] = []
            place.manager.askConflict = { asked.append($0); return (.keepBoth, false) }
            let link = place.manager.paste(try await items(place, source, "dir"), to: target, move: true, via: copier(place.connection))
            #expect(await done(link))
            #expect(link.failures.isEmpty && asked.count == 1, "\(link.failures)")
            #expect(try await sh(place.helper, "cd \(target); readlink dir; readlink 'dir 2'") == "nowhere\nsite\n")
        }
    }

    @Test func intoItselfAndIntoItsFolder() async throws {
        try await withPlace { place in
            let source = place.base + "/src"
            try await sh(place.helper, "cd \(source); mkdir -p site/in; echo 1 > site/a; ln -s \(source)/site/in ../way; ln -s \(source) ../here")
            let site = try await items(place, source, "site")
            for target in [source + "/site", source + "/site/in", place.base + "/way", source + "/site/in/../in"] {
                for move in [true, false] {
                    let job = place.manager.paste(site, to: target, move: move, via: copier(place.connection))
                    #expect(await done(job))
                    #expect(job.errors.map(\.message) == ["A folder cannot be pasted into itself."], "\(target)")
                }
            }
            #expect(try await sh(place.helper, "cd \(source); find . | sort") == ".\n./site\n./site/a\n./site/in\n")
            for (target, name) in [(source, "site copy"), (place.base + "/here", "site copy 2")] {
                let job = place.manager.paste(site, to: target, move: false, via: copier(place.connection))
                #expect(await done(job))
                #expect(job.failures.isEmpty)
                #expect(try await names(place, source).contains(name))
                let nothing = place.manager.paste(site, to: target, move: true, via: copier(place.connection))
                #expect(await done(nothing))
                #expect(nothing.failures.isEmpty)
            }
            #expect(try await names(place, source) == ["site", "site copy", "site copy 2"])
        }
    }

    /// A real move to another disk, with the server's commands and without.
    @Test(arguments: [false, true]) func movesToAnotherDisk(throughMac: Bool) async throws {
        try await withPlace { place in
            let source = place.base + "/src"
            #expect(try await sh(place.helper, "stat -c %d \(source) \(place.other) | sort -u | wc -l").contains("2"))
            try await sh(place.helper, """
                cd \(source); mkdir -p site/deep; head -c 3000000 /dev/urandom > site/deep/big; echo 1 > site/a; chmod 600 site/a
                mkdir -p stuck/ro; echo 1 > stuck/a; echo 2 > stuck/ro/b; chmod 555 stuck/ro; echo old > \(place.other)/file; echo new > file
                """)
            let sums = "find . -type f -exec md5sum {} + | sort; stat -c %a a"
            let before = try await sh(place.helper, "cd \(source)/site; \(sums)")
            place.manager.askConflict = { _ in (.replace, false) }
            let copier = throughMac ? refusingCopier(place) : copier(place.connection)
            let job = place.manager.paste(try await items(place, source, "site", "file"), to: place.other, move: true, via: copier)
            #expect(await done(job))
            #expect(job.failures.isEmpty && job.goesThroughMac == throughMac, "\(job.failures)")
            #expect(try await sh(place.helper, "cd \(place.other)/site; \(sums)") == before)
            #expect(try await sh(place.helper, "cat \(place.other)/file") == "new\n")
            #expect(try await names(place, source) == ["stuck"])

            // What is in a closed folder cannot be deleted.
            let stuck = place.manager.paste(try await items(place, source, "stuck"), to: place.other, move: true, via: copier)
            #expect(await done(stuck))
            let message = try #require(stuck.errors.first?.message)
            #expect(stuck.errors.count == 1 && message.hasPrefix("“stuck” was copied but could not be removed from its old place. "))
            #expect(message.contains("Still in the old place: ") && message.contains("ro"), "\(message)")
            #expect(try await sh(place.helper, "cd \(place.other)/stuck; cat a ro/b; stat -c %a ro") == "1\n2\n555\n")
            #expect(try await names(place, place.other) == ["file", "site", "stuck"])
        }
    }

    @Test func accountWithoutCommands() async throws {
        try await withPlace { place in
            let source = place.base + "/src", target = place.base + "/dst"
            try await sh(place.helper, """
                cd \(source); mkdir -p site/ro site/empty; head -c 700000 /dev/urandom > site/big; echo 2 > site/ro/b; chmod 664 site/big
                chmod 550 site/ro; ln -s big site/link; ln -s ro site/dirlink; mkfifo site/pipe; mkdir plain; echo 3 > plain/c
                """)
            let copier = refusingCopier(place)
            let job = place.manager.paste(try await items(place, source, "plain", "site"), to: target, move: false, via: copier)
            #expect(await done(job))
            #expect(job.goesThroughMac && job.verdict == .partial)
            #expect(job.errors.map(\.name).sorted() == ["site/dirlink", "site/link", "site/pipe"], "\(job.failures)")
            #expect(job.doneBytes == job.totalBytes && job.totalBytes == 700_004)
            #expect(try await sh(place.helper, "cd \(target); find . | sort; stat -c %a site/big site/ro; cmp site/big \(source)/site/big")
                    == ".\n./plain\n./plain/c\n./site\n./site/big\n./site/empty\n./site/ro\n./site/ro/b\n664\n550\n")

            // With links in it the source of a move stays whole.
            let move = place.manager.paste(try await items(place, source, "plain", "site"), to: place.other, move: true, via: copier)
            #expect(await done(move))
            #expect(move.errors.last?.message == "“site” was copied but could not be removed from its old place.")
            #expect(try await names(place, source) == ["site"])
            #expect(try await names(place, source + "/site") == ["big", "dirlink", "empty", "link", "pipe", "ro"])
        }
    }

    @Test func errorsLeaveNothing() async throws {
        try await withPlace { place in
            let source = place.base + "/src", target = place.base + "/dst"
            try await sh(place.helper, "cd \(source); mkdir -p site/ro; echo 1 > site/ro/a; echo 2 > site/z; echo 3 > ok; chmod 555 site/ro; chmod 000 site/z")
            for copier in [copier(place.connection), refusingCopier(place)] {
                let job = place.manager.paste(try await items(place, source, "ok", "site"), to: target, move: false, via: copier)
                #expect(await done(job))
                #expect(job.state == .finished && job.errors.map(\.name) == ["site"])
                try await eventually { try await self.names(place, target) == ["ok"] }
                try await sh(place.helper, "rm \(target)/ok")
            }
        }
    }

    @Test(arguments: [false, true]) func cancelLeavesNothing(throughMac: Bool) async throws {
        try await withPlace { place in
            let source = place.base + "/src"
            try await sh(place.helper, "cd \(source); head -c 600000000 /dev/zero > big")
            let copier = throughMac ? refusingCopier(place) : copier(place.connection)
            let big = try await items(place, source, "big")
            let job = place.manager.paste(big, to: place.other, move: true, via: copier)
            try await eventually { try await self.names(place, place.other).contains { $0.hasPrefix(".hostdeck-") } }
            job.cancel()
            #expect(await done(job))
            #expect(job.state == .cancelled)
            try await eventually { try await self.names(place, place.other).isEmpty }
            #expect(try await names(place, source) == ["big"])
        }
    }

    @Test func lostConnection() async throws {
        try await withPlace { place in
            let source = place.base + "/src", target = place.base + "/dst"
            try await sh(place.helper, "cd \(source); head -c 600000000 /dev/zero > big")
            let first = try await connect()
            let connections = Recorder<SSHConnection>()
            connections.append(first)
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in
                try await connections.all[connections.count - 1].transferFileSystem()
            }, local: RealLocalFileSystem())
            let job = manager.paste(try await items(place, source, "big"), to: target, move: false, via: nil)
            try await eventually { job.doneBytes > 0 }
            await first.close()
            #expect(await done(job))
            #expect(job.state == .failed("Connection lost"))
            #expect(try await names(place, target).count == 1)
            #expect(manager.leftovers.count == 1)
            let second = try await connect()
            connections.append(second)
            manager.connectionRestored()
            try await eventually { manager.leftovers.isEmpty }
            #expect(try await names(place, target).isEmpty)
            await second.close()
        }
    }

    /// The connection goes while the server copies a folder, and is back before the script has noticed:
    /// what is cleared away must not leave the rest to be given the copy's name.
    @Test func lostWhileTheServerCopiesAFolder() async throws {
        try await withPlace { place in
            let source = place.base + "/src", target = place.base + "/dst"
            // Very many small files: big ones may be cloned at once by the server's file system.
            try await sh(place.helper, """
                cd \(source); mkdir -p big/0; (cd big/0; seq 1 2000 | xargs touch)
                for i in $(seq 1 60); do cp -Rl big/0 big/$i; done
                """)
            let second = try await connect()
            let connections = Recorder<SSHConnection>()
            connections.append(place.connection)
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in
                try await connections.all[connections.count - 1].transferFileSystem()
            }, local: RealLocalFileSystem())
            let job = manager.paste(try await items(place, source, "big"), to: target, move: false, via: copier(place.connection))
            try await eventually { try await self.names(place, target).count == 1 }
            try await Task.sleep(for: .milliseconds(300))
            await place.connection.close()
            manager.connectionLost()
            #expect(await done(job))
            #expect(job.state == .failed("Connection lost"))
            connections.append(second)
            manager.connectionRestored()
            var seen: Set<String> = []
            let end = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < end {
                seen.formUnion(try await names(place, target))
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!seen.contains("big"), "\(seen)")
            try await eventually { manager.leftovers.isEmpty }
            #expect(try await names(place, target).isEmpty)
            #expect(try await names(place, source) == ["big"])
            await second.close()
        }
    }
}
