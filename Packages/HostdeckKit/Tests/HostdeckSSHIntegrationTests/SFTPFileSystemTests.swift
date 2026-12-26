import Citadel
import Foundation
@testable import HostdeckCore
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

    /// Neither a listing nor `stat` tells the size and date of what a link leads to.
    @Test func theFileBehindALink() async throws {
        try await withScratch { connection, fs, base in
            try await sh(connection, "cd \(base) && printf 12345 > file && touch -d @1700000000 file && ln -s file link && ln -s nowhere broken")
            let path = base + "/link"
            let listed = try #require(try await fs.list(base).first { $0.name == "link" })
            #expect(listed.kind == .symlink(target: .file))
            #expect(listed.size == 4)  // the length of «file»
            let link = try await fs.stat(path)
            #expect(link.kind == .symlink(target: .file))
            #expect(link.size == nil && link.modified == nil)
            let file = try await fs.file(behind: path)
            #expect(file.path == path && file.name == "link" && file.kind == .file)
            #expect(file.size == 5)
            #expect(file.modified == Date(timeIntervalSince1970: 1_700_000_000))
            #expect(try await fs.file(behind: base + "/file").size == 5)
            await #expect(throws: RemoteError.notFound(path: base + "/broken")) { _ = try await fs.file(behind: base + "/broken") }

            // Whether a link to be replaced still leads to the same file, over the next connection.
            let transfers = TransferLink(isUp: true) { () async throws(RemoteError) in fs }
            let calls = TransferCalls(link: transfers, number: 1, fs: fs)
            let known = ExistingItem(isFolder: false, listed: listed, behind: file, connection: 0)
            func look() async throws -> ReplacedFiles.Answer {
                try await ReplacedFiles().look(at: known, in: base, calls, isFresh: true)
            }
            #expect(try await look() == .unchanged)
            try await sh(connection, "cd \(base) && printf 123456 > file && touch -d @1700000000 file")
            #expect(try await look() == .changed)
            try await sh(connection, "cd \(base) && printf 54321 > file")
            #expect(try await look() == .changed)
            try await sh(connection, "rm \(base)/link")
            #expect(try await look() == .gone)
        }
    }

    @Test func listNoAccessIsPermissionDenied() async throws {
        let (connection, fs) = try await connect()
        defer { Task { await connection.close() } }
        await #expect(throws: RemoteError.permissionDenied(action: .list, path: "/config/fixtures/noaccess", user: "tester")) {
            try await fs.list("/config/fixtures/noaccess")
        }
    }

    /// Both spellings of one name are two files on the server.
    @Test func spellingsAreTwoFiles() async throws {
        try await withScratch { connection, fs, base in
            let composed = RemotePath.join(base, "\u{E9}.txt"), decomposed = RemotePath.join(base, "e\u{301}.txt")
            func names() async throws -> Set<ExactText> { Set(try await fs.list(base).map { ExactText($0.name) }) }
            func text(_ path: String) async throws -> Data {
                let reader = try await fs.openRead(path)
                let data = try await reader.read(maxLength: 100)
                await reader.close()
                return data
            }
            for (path, content) in [(composed, "one"), (decomposed, "two")] {
                let writer = try await fs.openWrite(path, mode: .createNew, permissions: nil)
                try await writer.write(Data(content.utf8))
                try await writer.close()
            }
            #expect(try await names() == [ExactText("\u{E9}.txt"), ExactText("e\u{301}.txt")])
            #expect(try await text(composed) == Data("one".utf8))
            #expect(try await text(decomposed) == Data("two".utf8))

            await #expect(throws: RemoteError.alreadyExists(path: decomposed)) { try await fs.rename(composed, to: decomposed) }
            let item = try #require(try await fs.list(base).first { ExactText($0.path) == ExactText(composed) })
            try await fs.delete(item)
            #expect(try await names() == [ExactText("e\u{301}.txt")])
            try await fs.rename(decomposed, to: composed)
            #expect(try await names() == [ExactText("\u{E9}.txt")])
            #expect(try await text(composed) == Data("two".utf8))
        }
    }

    /// A chain, and three files that take each other's names; a link that leads nowhere keeps its name.
    @Test func severalItemsAreRenamed() async throws {
        try await withScratch { connection, fs, base in
            func rename(_ pairs: [(String, String)]) async throws -> RenameResult {
                let folder = try await fs.list(base)
                let items = try pairs.map { pair in try #require(folder.first { $0.name == pair.0 }) }
                let plan = RenamePlan(items: items, newNames: pairs.map(\.1), folder: items)
                return await BatchRename(plan: plan, fs: fs, leave: { Issue.record("left: \($0.path)") }, progress: { _ in }).run()
            }
            func contents() async throws -> String {
                let output = try await connection.client.executeCommand("cd \(base) && for f in *; do echo \"$f=$(cat -- \"$f\" 2>&1)\"; done")
                return String(buffer: output)
            }
            try await sh(connection, "cd \(base) && for f in 1 2 3; do printf $f > $f; done")
            let chain = try await rename([("1", "2"), ("2", "3"), ("3", "4")])
            #expect(chain.renamed.count == 3 && chain.failures.isEmpty)
            #expect(try await contents() == "2=1\n3=2\n4=3\n")
            let cycle = try await rename([("2", "3"), ("3", "4"), ("4", "2")])
            #expect(cycle.renamed.count == 3 && cycle.failures.isEmpty)
            #expect(try await contents() == "2=3\n3=1\n4=2\n")
            #expect(try await fs.list(base).count == 3)

            // The server itself would put a folder in the place of such a link.
            try await sh(connection, "cd \(base) && mkdir dir && ln -s nowhere link")
            let refused = try await rename([("dir", "link")])
            #expect(refused.renamed.isEmpty)
            #expect(refused.failures.map(\.message) == ["link already exists."])
            #expect(try await fs.stat(RemotePath.join(base, "link")).kind == .symlink(target: nil))
        }
    }

    /// A link to the folder with the other spelling of its name is still a link: deleting it must not empty the folder.
    @Test func linkToTheOtherSpellingIsALink() async throws {
        try await withScratch { connection, fs, base in
            let folder = RemotePath.join(base, "caf\u{E9}"), link = RemotePath.join(base, "cafe\u{301}")
            try await fs.mkdir(folder)
            try await fs.mkdir(RemotePath.join(folder, "keep"))
            try await sh(connection, "ln -s \(RemotePath.shellQuote(folder)) \(RemotePath.shellQuote(link))")
            #expect(try await fs.stat(link).kind == .symlink(target: .directory))
            // Listed as a folder before the link took its place.
            try await fs.delete(RemoteItem(path: link, name: "cafe\u{301}", kind: .directory))
            #expect(try await fs.list(base).map { ExactText($0.name) } == [ExactText("caf\u{E9}")])
            #expect(try await fs.list(folder).map(\.name) == ["keep"])
        }
    }

    /// `/` separates names also before a combining mark.
    @Test func nameBeginningWithACombiningMark() async throws {
        try await withScratch { _, fs, base in
            let folder = RemotePath.join(base, "\u{301}d"), inner = RemotePath.join(folder, "\u{301}e")
            try await fs.mkdir(folder)
            try await fs.mkdir(inner)
            #expect(try await fs.list(folder).map { ExactText($0.path) } == [ExactText(inner)])
            let item = try await fs.stat(folder)
            #expect(ExactText(item.name) == ExactText("\u{301}d"))
            #expect(item.kind == .directory)
            try await fs.delete(item)
            #expect(try await fs.list(base).isEmpty)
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

    @Test func setsTheDateOfAFile() async throws {
        try await withScratch { connection, fs, base in
            let path = base + "/it's a \u{444}\u{430}\u{439}\u{43B}.txt"
            let writer = try await fs.openWrite(path, mode: .createNew, permissions: Permissions(mode: 0o640))
            try await writer.write(Data("content".utf8))
            try await writer.close()
            // The last one does not fit into 31 bits.
            for seconds in [1_700_000_001.0, 0, 4_000_000_000] {
                #expect(try await fs.setModified(path, Date(timeIntervalSince1970: seconds + 0.9)))
                let listed = try #require(try await fs.list(base).first)
                #expect(listed.modified == Date(timeIntervalSince1970: seconds))
                #expect(listed.size == 7)
                #expect(listed.permissions == Permissions(mode: 0o640))
            }
            let reader = try await fs.openRead(path)
            #expect(try await reader.read(maxLength: 100) == Data("content".utf8))
            await reader.close()
            #expect(fs.listsExactDates)
            await #expect(throws: RemoteError.notFound(path: base + "/none")) { _ = try await fs.setModified(base + "/none", Date()) }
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
            await expectRefused { _ = try await fs.setModified(name, Date()) }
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
