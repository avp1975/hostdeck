import Foundation
import HostdeckTestSupport
import Synchronization
import Testing
@testable import HostdeckCore
@testable import HostdeckSSH

/// Right before a file is replaced or deleted, the server is asked for that file: the look at its folder may be some
/// seconds old.
@Suite("Synchronizing over SFTP (no stand)", .english, .serialized, .timeLimit(.minutes(1)))
@MainActor struct SFTPSyncTests {
    /// `body` gets the folder on the Mac and a manager; the server has the folder `/srv`.
    private func with(_ body: (MemorySFTPServer, URL, TransferManager) async throws -> Void) async throws {
        let server = MemorySFTPServer(size: 0), knownHosts = TempKnownHosts()
        defer { knownHosts.remove() }
        server.keep(folder: "/srv")
        let port = try await server.start()
        let connection = try await SSHConnection.open(
            server: Server(host: "127.0.0.1", port: port, user: "u"), credentials: Credentials(password: "p"),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        let fs = connection.makeFileSystem(), mac = FileManager.default.temporaryDirectory.appending(path: "hostdeck-sftp-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in fs }, local: RealLocalFileSystem())
        var failure: Error?
        do { try await body(server, mac, manager) } catch { failure = error }
        try? FileManager.default.removeItem(at: mac)
        await connection.close()
        await server.stop()
        if let failure { throw failure }
    }

    private let old = MemorySFTPServer.Kept(size: 3, modified: Date(timeIntervalSince1970: 1000))
    private let theirs = MemorySFTPServer.Kept(size: 6, modified: Date(timeIntervalSince1970: 3000))

    private func fill(_ names: [String], _ isDeletion: Bool, _ server: MemorySFTPServer, _ mac: URL) throws {
        for name in names {
            server["/srv/\(name)"] = old
            if !isDeletion { try Data("longer".utf8).write(to: mac.appending(path: name)) }
        }
        try Data("only here".utf8).write(to: mac.appending(path: "keep"))
    }

    private func run(_ manager: TransferManager, _ mac: URL) async throws -> TransferJob {
        let comparison = try await manager.compare(mac: mac, server: "/srv", direction: .toServer, skip: SkipRules("")) { _ in }
        // Only what the server has, too.
        let chosen = Set(comparison.entries.filter { $0.action != .add }.map(\.id))
        let job = manager.synchronize(comparison, chosen: chosen, mac: mac, server: "/srv") { _ in }
        let deadline = ContinuousClock.now + .seconds(20)
        while job.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(!job.isActive)
        return job
    }

    @Test(arguments: [false, true]) func aChangeRightAfterTheLook(isDeletion: Bool) async throws {
        try await with { server, mac, manager in
            manager.maxParallelFiles = 1
            try fill(["a", "b"], isDeletion, server, mac)
            let first = isDeletion ? "remove /srv/a" : "open /srv/a", theirs = theirs
            server.onRequest { if $0 == first { server["/srv/b"] = theirs } }
            let job = try await run(manager, mac)
            #expect(job.failures.map(\.name) == ["b"])
            #expect(job.failures.map(\.message) == ["Changed after the comparison, so it was left as it is."])
            #expect(server["/srv/b"] == theirs)
            #expect(isDeletion ? job.deletedFiles == 1 : job.transferredFiles == 1)
        }
    }

    /// Stopped in the middle of a file, which stays: over another one, or because the server does not remove it.
    /// `isTheirs`: somebody else saves the file at that moment.
    @Test(arguments: [(true, false), (false, false), (true, true)])
    func aStoppedUploadIsNotNewer(replaces: Bool, isTheirs: Bool) async throws {
        try await with { server, mac, manager in
            server.answerSetstat(.ok)
            server.refusesToRemove = true
            let url = mac.appending(path: "a"), sent = Date(timeIntervalSince1970: 1_000_000)
            try Data(repeating: MemorySFTPServer.byte, count: 40_000_000).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: sent], ofItemAtPath: url.path(percentEncoded: false))
            if replaces { server["/srv/a"] = old }
            let comparison = try await manager.compare(mac: mac, server: "/srv", direction: .toServer, skip: SkipRules("")) { _ in }
            let job = manager.synchronize(comparison, chosen: Set(comparison.entries.map(\.id)), mac: mac, server: "/srv") { _ in }
            let deadline = ContinuousClock.now + .seconds(20)
            while server["/srv/a"]?.size ?? 0 < 500_000, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            server.set(.held)
            let theirs = theirs
            if isTheirs { server.onRequest { if $0 == "stat /srv/a" { server["/srv/a"] = theirs } } }
            job.cancel()
            server.set(.flowing)
            while job.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            #expect(job.state == .cancelled)
            guard !isTheirs else {
                #expect(job.failures.map(\.message).first?.hasPrefix("The file on the server is incomplete: /srv/a. ") == true)
                #expect(server["/srv/a"] == theirs)
                return #expect(server.datesSet.isEmpty)
            }
            #expect(server["/srv/a"]!.size < 40_000_000)
            #expect(job.failures.map(\.message) == ["The file on the server was written partially: /srv/a"])
            #expect(server["/srv/a"]?.modified == sent - 86_400)
            for (direction, action) in [(SyncDirection.toServer, SyncAction.replace), (.toMac, .newerAtDestination)] {
                let next = try await manager.compare(mac: mac, server: "/srv", direction: direction, skip: SkipRules("")) { _ in }
                #expect(next.entries.map(\.action) == [action])
            }
        }
    }

    /// `/home` is a link to `/home2`: neither path of the home folder is cleared.
    @Test func theHomeFolderUnderAnotherPath() async throws {
        try await with { server, mac, manager in
            for (path, target) in [(".", "/home2/u"), ("/home/u", "/home2/u"), ("/home", "/home2"), ("/home/u/www", "/home2/u/www")] {
                server.link(path, to: target)
            }
            try Data("a".utf8).write(to: mac.appending(path: "a"))
            for (folder, canRun) in [("/home/u", false), ("/home2/u", false), ("/home", false), ("/home/u/www", true)] {
                let comparison = try await manager.compare(mac: mac, server: folder, direction: .toServer, skip: SkipRules("")) { _ in }
                var draft = SyncDraft(comparison: comparison, mac: mac, server: folder, serverName: "s", serverHome: "/home2/u")
                #expect(draft.canRun)
                draft.deletes = true
                #expect(draft.canRun == canRun, "\(folder)")
            }
        }
    }

    @Test(arguments: [false, true]) func oneQuestionForEachFile(isDeletion: Bool) async throws {
        try await with { server, mac, manager in
            try fill((0..<300).map { "f\($0)" }, isDeletion, server, mac)
            let job = try await run(manager, mac)
            #expect(job.failures.isEmpty)
            #expect((isDeletion ? job.deletedFiles : job.transferredFiles) == 300)
            let requests = server.folderRequests
            #expect(requests.count { $0.hasPrefix("stat ") } == 300)
            // The comparison is the first.
            #expect(requests.count { $0.hasPrefix("list ") } <= 4)
        }
    }
}
