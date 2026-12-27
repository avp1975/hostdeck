import Foundation
import HostdeckTestSupport
import Testing
@testable import HostdeckCore
@testable import HostdeckSSH

/// Folders are made alike over SFTP; works in a folder of its own in /config/rw.
@Suite("Synchronizing over SFTP (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
@MainActor final class SyncStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func withFolder(_ body: (SSHConnection, SFTPFileSystem, String, URL) async throws -> Void) async throws {
        let connection = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        let base = "/config/rw/hostdeck-\(UUID().uuidString)"
        let temp = FileManager.default.temporaryDirectory.appending(path: "hostdeck-it-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        var failure: Error?
        do {
            let fs = try #require(try await connection.transferFileSystem() as? SFTPFileSystem)
            try await fs.mkdir(base)
            try await body(connection, fs, base, temp)
        } catch {
            failure = error
        }
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(base))")
        await connection.close()
        if let failure { throw failure }
    }

    @Test func bothWays() async throws {
        try await withFolder { connection, fs, base, temp in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            try await checkSync(manager, fs, dir: base, temp: temp)
        }
    }

    @Test func stoppedInTheMiddleOfAFile() async throws {
        try await withFolder { connection, fs, base, temp in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            try await checkStoppedSync(manager, fs, dir: base, temp: temp)
        }
    }

    /// A look that wears the SFTP session out does not make the change after it wait for a new session.
    @Test func whatIsHeldStaysOpen() async throws {
        try await withFolder { connection, _, base, _ in
            func lists(_ looks: any RemoteLooks) async throws(RemoteError) -> [String] { try await looks.contents(of: base).items.map(\.name) }
            let first = connection.makeFileSystem(recycleAfter: 1)
            let writer = try await first.openWrite("\(base)/f", mode: .createNew, permissions: nil) { held throws(RemoteError) in
                _ = try await held.contents(of: base)
            }
            #expect(await first.pool.recycled == 0)
            try await writer.write(Data("x".utf8))
            try await writer.close(dated: Date(timeIntervalSince1970: 1_700_000_000))
            #expect(await first.pool.recycled == 0)
            #expect(try await first.stat("\(base)/f").modified == Date(timeIntervalSince1970: 1_700_000_000))
            try await first.mkdir("\(base)/sub")
            // What the look forbids does not happen.
            for (name, mode) in [("f", WriteMode.overwrite), ("new", .createNew)] {
                await #expect(throws: RemoteError.alreadyExists(path: name)) {
                    _ = try await first.openWrite("\(base)/\(name)", mode: mode, permissions: nil) { _ throws(RemoteError) in
                        throw .alreadyExists(path: name)
                    }
                }
            }
            #expect(try await first.stat("\(base)/f").size == 1)
            #expect(try await lists(first).sorted() == ["f", "sub"])

            let second = connection.makeFileSystem(recycleAfter: 1)
            try await second.holding { held throws(RemoteError) in
                _ = try await held.contents(of: base)
                try await held.remove("\(base)/f")
                try await held.removeEmptyFolder("\(base)/sub")
            }
            #expect(await second.pool.recycled == 0)
            #expect(try await lists(second).isEmpty)
            #expect(await second.pool.recycled == 1)
        }
    }

    /// A link to the home folder is not cleared either, and neither is one to the folder above it.
    @Test func aLinkToTheHomeFolder() async throws {
        try await withFolder { connection, fs, base, temp in
            _ = try await connection.client.executeCommand("cd \(base) && ln -s \"$HOME\" home && ln -s / root && mkdir www && ln -s www link")
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            try Data("a".utf8).write(to: temp.appending(path: "a"))
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            // The names of what is large in there, and in the root folder.
            let skip = SkipRules("fixtures, rw, ftp, proc, sys, dev, usr, lib, etc, var, config")
            for (name, canRun) in [("home", false), ("root", false), ("link", true)] {
                let folder = "\(base)/\(name)"
                let comparison = try await manager.compare(mac: temp, server: folder, direction: .toServer, skip: skip) { _ in }
                var draft = SyncDraft(comparison: comparison, mac: temp, server: folder, serverName: "s", serverHome: try await fs.home())
                #expect(draft.canRun)
                draft.deletes = true
                #expect(draft.canRun == canRun, "\(name)")
            }
        }
    }

    /// Only a clear answer counts; a link that leads nowhere is there.
    @Test func whatIsMissing() async throws {
        try await withFolder { connection, fs, base, _ in
            _ = try await connection.client.executeCommand("cd \(base) && mkdir sub && touch file && ln -s nowhere broken && ln -s gone/x far && mkdir -m 0 shut")
            for (name, expected) in [("nothing", true), ("sub/nothing", true), ("no/folder", true), ("file", false), ("sub", false), ("broken", false),
                                     // The folder that the link leads into is missing, too.
                                     ("far", false), ("far/x", false)] {
                #expect(try await fs.isMissing("\(base)/\(name)", parent: nil) == expected, "\(name)")
            }
            #expect(try await !fs.isMissing("\(base)/x", parent: RemoteListing(items: [RemoteItem(path: "\(base)/x", name: "x", kind: .file)])))
            await #expect(throws: RemoteError.self) { _ = try await fs.isMissing("\(base)/shut/x", parent: nil) }
        }
    }
}
