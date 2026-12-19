import Citadel
import Foundation
import HostdeckCore
import NIOCore
import Testing
@testable import HostdeckSSH

/// `SFTPFileSystem` against the stand. Fixtures in /config/fixtures are read-only;
/// every mutating test works in its own /config/rw/hostdeck-<UUID> and removes it.
@Suite("SFTPFileSystem", .english, .enabled(if: itEnabled), .serialized)
final class SFTPFileSystemTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func connect() async throws -> (SSHConnection, SFTPFileSystem) {
        let connection = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        do {
            let fs = try await connection.fileSystem()
            return (connection, try #require(fs as? SFTPFileSystem))
        } catch {
            await connection.close()
            throw error
        }
    }

    private func sh(_ connection: SSHConnection, _ command: String) async throws {
        _ = try await connection.client.executeCommand(command)
    }

    /// Runs `body` with a fresh scratch folder and always removes it afterwards.
    private func withScratch(_ body: (SSHConnection, SFTPFileSystem, String) async throws -> Void) async throws {
        let (connection, fs) = try await connect()
        let base = "/config/rw/hostdeck-\(UUID().uuidString)"
        var failure: Error?
        do {
            try await fs.mkdir(base)
            try await body(connection, fs, base)
        } catch {
            failure = error
        }
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(base))")
        await connection.close()
        if let failure { throw failure }
    }

    @Test func listFixturesWithTrickyNames() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let items = try await fs.list("/config/fixtures")
        let byName = Dictionary(items.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        for name in ["my file.txt", "it's.txt", "\u{41E}\u{442}\u{447}\u{451}\u{442}.txt", "-rf", "line\nbreak.txt", ".hidden"] {
            #expect(byName[name] != nil, "missing \(name.debugDescription)")
        }
        #expect(!items.contains { $0.name == "." || $0.name == ".." })
        #expect(byName[".hidden"]?.isHidden == true)
        #expect(byName["my file.txt"]?.isHidden == false)
        #expect(byName["my file.txt"]?.kind == .file)
        #expect(byName["my file.txt"]?.path == "/config/fixtures/my file.txt")
        #expect(byName["my file.txt"]?.size == 2)
        #expect(byName["my file.txt"]?.modified != nil)
        #expect(byName["my file.txt"]?.owner == "root")
        #expect(byName["my file.txt"]?.group == "root")
        #expect(byName["sub"]?.kind == .directory)
        #expect(byName["noaccess"]?.permissions?.octalString == "0000")
        #expect(byName["link-dir"]?.kind == .symlink(target: .directory))
        #expect(byName["broken"]?.kind == .symlink(target: nil))
    }

    @Test func listNoAccessIsPermissionDenied() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        await #expect(throws: RemoteError.permissionDenied(action: .list, path: "/config/fixtures/noaccess", user: "tester")) {
            try await fs.list("/config/fixtures/noaccess")
        }
    }

    @Test func mkdirRenameChmodDelete() async throws {
        try await withScratch { _, fs, base in
            let dir = RemotePath.join(base, "d")
            try await fs.mkdir(dir)
            await #expect(throws: RemoteError.alreadyExists(path: dir)) { try await fs.mkdir(dir) }
            let file = RemotePath.join(dir, "f.txt")
            try await fs.pool.withClient { client in
                try await client.withFile(filePath: file, flags: [.write, .create, .truncate]) { file in
                    try await file.write(ByteBuffer(string: "x"))
                }
            }
            try await fs.mkdir(RemotePath.join(dir, "sub"))

            let renamed = RemotePath.join(base, "it's \u{43D}\u{43E}\u{432}\u{430}\u{44F}")
            try await fs.rename(dir, to: renamed)
            await #expect(throws: RemoteError.notFound(path: dir)) { try await fs.stat(dir) }

            try await fs.chmod(renamed, Permissions(mode: 0o700))
            let item = try await fs.stat(renamed)
            #expect(item.kind == .directory)
            #expect(item.name == "it's \u{43D}\u{43E}\u{432}\u{430}\u{44F}")
            #expect(item.permissions?.octalString == "0700")

            try await fs.delete(item)
            await #expect(throws: RemoteError.notFound(path: renamed)) { try await fs.stat(renamed) }
        }
    }

    @Test func deleteTreeDoesNotFollowSymlinkOutside() async throws {
        try await withScratch { connection, fs, base in
            let q = RemotePath.shellQuote
            try await sh(connection, """
                mkdir -p \(q(base + "/outside")) \(q(base + "/victim")) && \
                printf x > \(q(base + "/outside/keep.txt")) && \
                ln -s ../outside \(q(base + "/victim/link"))
                """)
            let victim = try await fs.stat(RemotePath.join(base, "victim"))
            #expect(victim.kind == .directory)
            let link = try await fs.stat(RemotePath.join(base, "victim/link"))
            #expect(link.kind == .symlink(target: .directory))

            try await fs.delete(victim)

            await #expect(throws: RemoteError.notFound(path: RemotePath.join(base, "victim"))) {
                try await fs.stat(RemotePath.join(base, "victim"))
            }
            let kept = try await fs.stat(RemotePath.join(base, "outside/keep.txt"))
            #expect(kept.kind == .file)
        }
    }

    @Test func relativePathsAreRefusedAndNothingIsDeleted() async throws {
        let (connection, fs) = try await connect()
        // A folder in the SFTP working directory (home), reachable by its relative name.
        let home = try await fs.home()
        let name = "hostdeck-rel-\(UUID().uuidString)"
        let absolute = RemotePath.join(home, name)
        try await sh(connection, "mkdir -p -- \(RemotePath.shellQuote(absolute))/inner && touch -- \(RemotePath.shellQuote(absolute))/inner/f")

        func expectRefused(_ body: () async throws -> Void) async {
            do {
                try await body()
                Issue.record("a relative path was accepted")
            } catch {
                guard case .other? = error as? RemoteError else {
                    Issue.record("unexpected \(error)")
                    return
                }
            }
        }
        var failure: Error?
        do {
            await expectRefused { _ = try await fs.list(name) }
            await expectRefused { _ = try await fs.stat(name) }
            await expectRefused { _ = try await fs.realpath(name) }
            await expectRefused { try await fs.delete(RemoteItem(path: name, name: name, kind: .directory)) }
            await expectRefused { try await fs.delete(RemoteItem(path: "\(name)/inner/f", name: "f", kind: .file)) }
            await expectRefused { try await fs.chmod(name, Permissions(mode: 0o700)) }
            await expectRefused { try await fs.mkdir("\(name)/new") }
            await expectRefused { try await fs.rename("\(name)/inner", to: "\(absolute)/moved") }

            // Nothing was touched.
            let left = try await fs.list(RemotePath.join(absolute, "inner"))
            #expect(left.map(\.name) == ["f"])
            #expect(try await fs.realpath(absolute) == absolute)
        } catch {
            failure = error
        }
        // Waited for, before the connection closes: else the folder stays on the server.
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(absolute))")
        await connection.close()
        if let failure { throw failure }
    }

    @Test func manyListingsDoNotExhaustHandles() async throws {
        // Citadel leaks one server handle per listing; the pool replaces the client every 256.
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        for _ in 0..<1500 {
            let items = try await fs.list("/config/fixtures/sub")
            #expect(items.map(\.name) == ["inner.txt"])
        }
        #expect(await fs.pool.recycled == 1500 / SFTPFileSystem.defaultRecycleAfter)
    }

    @Test func deleteTreeWithManyDirectories() async throws {
        try await withScratch { connection, _, base in
            let tree = RemotePath.join(base, "tree")
            // 20 directories with 20 subdirectories and a file each: 421 directories in total.
            try await sh(connection, """
                mkdir \(RemotePath.shellQuote(tree)) && cd \(RemotePath.shellQuote(tree)) && \
                for i in $(seq 1 20); do mkdir d$i && (cd d$i && seq 1 20 | xargs mkdir && printf x > f); done
                """)
            let fs = connection.makeFileSystem(recycleAfter: 50)
            let item = try await fs.stat(tree)
            #expect(item.kind == .directory)
            try await fs.delete(item)
            #expect(await fs.pool.recycled >= 8, "the walk must recycle the client between directories")
            await #expect(throws: RemoteError.notFound(path: tree)) { try await fs.stat(tree) }
        }
    }

    @Test func listBigDirectoryUnder3s() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        let clock = ContinuousClock()
        let start = clock.now
        let items = try await fs.list("/config/fixtures/big")
        let elapsed = clock.now - start
        print("listBigDirectoryUnder3s: \(items.count) items in \(elapsed)")
        #expect(items.count == 10_000)
        #expect(elapsed < .seconds(3))
    }
}
