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

    /// Only a clear answer counts; a link that leads nowhere is there.
    @Test func whatIsMissing() async throws {
        try await withFolder { connection, fs, base, _ in
            _ = try await connection.client.executeCommand("cd \(base) && mkdir sub && touch file && ln -s nowhere broken && mkdir -m 0 shut")
            for (name, expected) in [("nothing", true), ("sub/nothing", true), ("no/folder", true), ("file", false), ("sub", false), ("broken", false)] {
                #expect(try await fs.isMissing("\(base)/\(name)", parent: nil) == expected, "\(name)")
            }
            #expect(try await !fs.isMissing("\(base)/x", parent: RemoteListing(items: [RemoteItem(path: "\(base)/x", name: "x", kind: .file)])))
            await #expect(throws: RemoteError.self) { _ = try await fs.isMissing("\(base)/shut/x", parent: nil) }
        }
    }
}
