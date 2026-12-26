import CryptoKit
import Foundation
@testable import HostdeckCore
import HostdeckTestSupport
import Synchronization
import Testing
@testable import HostdeckFTP

private func trustStore() -> CertificateTrustStore {
    CertificateTrustStore(file: FileManager.default.temporaryDirectory
        .appending(path: "hostdeck-ftp-fs-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        .appending(path: "trusted_certificates.json"))
}

/// The two stand servers: vsftpd over FTPS (LIST only, TLS session reuse required) and Pure-FTPd over plain FTP
/// (MLSD/MLST).
enum StandServer: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case vsftpd, pureFTPd

    var testDescription: String { rawValue }

    func server(_ stand: FTPStand, encoding: NameEncoding? = nil) -> Server {
        switch self {
        case .vsftpd: Server(proto: .ftps, host: stand.host, port: stand.vsftpdPort, user: stand.user, nameEncoding: encoding)
        case .pureFTPd: Server(proto: .ftp, host: stand.host, port: stand.pureFTPdPort, user: stand.user, nameEncoding: encoding)
        }
    }
}

/// A file system over a pool of connections that share one name codec (as an `FTPConnection` does).
func makeFileSystem(_ server: Server, password: String, maxConnections: Int = 2,
                    timeout: Duration = .seconds(15)) async throws -> (FTPFileSystem, FTPConnectionPool) {
    let codec = FTPNameCodec.resolve(setting: server.nameEncoding ?? .auto, sample: [])
    let certificates = trustStore()
    let open: @Sendable () async throws(RemoteError) -> any FTPControlling = { () async throws(RemoteError) in
        try await FTPControl.open(server: server, password: password, certificates: certificates,
                                  decide: { _, _ in true }, timeout: timeout, codec: codec)
    }
    let first = try await open()
    let pool = FTPConnectionPool(maxConnections: maxConnections, idleTimeout: .seconds(60), initial: first, open: open)
    return (FTPFileSystem(pool: pool, user: server.user, home: await first.home), pool)
}

private func readAll(_ fs: FTPFileSystem, _ path: String) async throws -> Data {
    let reader = try await fs.openRead(path)
    var all = Data()
    do {
        while true {
            let chunk = try await reader.read(maxLength: 256 * 1024)
            if chunk.isEmpty { break }
            all.append(chunk)
        }
    } catch {
        await reader.close()
        throw error
    }
    await reader.close()
    return all
}

private func writeAll(_ fs: FTPFileSystem, _ path: String, _ data: Data, mode: WriteMode = .createNew,
                      permissions: Permissions? = nil) async throws {
    let writer = try await fs.openWrite(path, mode: mode, permissions: permissions)
    var offset = 0
    while offset < data.count {
        let end = min(offset + 200_000, data.count)
        try await writer.write(data.subdata(in: offset..<end))
        offset = end
    }
    try await writer.close()
}

private func randomData(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { if let base = $0.baseAddress { arc4random_buf(base, count) } }
    return data
}

/// `docker exec hostdeck-it-sshd <arguments>`'s standard output (30 s at most).
private func sshdExec(_ arguments: String...) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["docker", "exec", "hostdeck-it-sshd"] + arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let deadline = Date().addingTimeInterval(30)
    while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    guard !process.isRunning else {
        process.terminate()
        throw StandError("docker exec \(arguments) did not finish in 30 s")
    }
    guard process.terminationStatus == 0 else { throw StandError("docker exec \(arguments) failed") }
    return output.fileHandleForReading.readDataToEndOfFile()
}

/// `FTPFileSystem` against both stand servers, each test in its own `/config/ftp/rw/<uuid>`.
@Suite("FTP file system on stand", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
struct FTPFileSystemTests {
    let stand = FTPStand()

    /// Runs `body` in a fresh scratch folder, which is deleted afterwards (also after a failure).
    private func withScratch(_ server: StandServer, encoding: NameEncoding? = nil,
                             _ body: (FTPFileSystem, String) async throws -> Void) async throws {
        let (fs, pool) = try await makeFileSystem(server.server(stand, encoding: encoding), password: stand.password)
        let dir = "/config/ftp/rw/\(UUID().uuidString)"
        try await fs.mkdir(dir)
        var failure: Error?
        do { try await body(fs, dir) } catch { failure = error }
        try? await fs.delete(RemoteItem(path: dir, name: RemotePath.components(dir).last!.name, kind: .directory))
        await pool.close()
        if let failure { throw failure }
    }

    @Test(arguments: StandServer.allCases)
    func listFixtures(server: StandServer) async throws {
        let (fs, pool) = try await makeFileSystem(server.server(stand), password: stand.password)
        let items = try await fs.list("/config/fixtures")
        let byName = Dictionary(items.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for name in ["my file.txt", "it's.txt", "\u{41E}\u{442}\u{447}\u{451}\u{442}.txt", "-rf", ".hidden"] {
            let item = try #require(byName[name], "\(name) missing")
            #expect(item.kind == .file)
            #expect(item.size == 2)
            #expect(item.modified != nil)
            #expect(item.path == "/config/fixtures/\(name)")
        }
        #expect(byName["sub"]?.kind == .directory)
        #expect(byName["link-dir"]?.kind == .symlink(target: .directory))
        guard case .symlink = byName["broken"]?.kind else {
            Issue.record("broken: \(String(describing: byName["broken"]))")
            await pool.close()
            return
        }
        #expect(!byName.keys.contains(".") && !byName.keys.contains(".."))
        // There, but not readable: the server's refusal (FTP has no sudo to suggest).
        let refusal = await #expect(throws: RemoteError.self) { _ = try await fs.list("/config/fixtures/noaccess") }
        guard case let .serverRefused(.list, "/config/fixtures/noaccess", reply, _)? = refusal, !reply.isEmpty else {
            Issue.record("noaccess: \(String(describing: refusal))")
            await pool.close()
            return
        }
        #expect(try await fs.list("/config/fixtures/link-dir").map(\.name) == ["inner.txt"])
        await pool.close()
    }

    @Test(arguments: StandServer.allCases)
    func roundTripSizes(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            for size in [0, 1, 1_048_577] {
                let data = randomData(size)
                let path = "\(dir)/\(size).bin"
                try await writeAll(fs, path, data)
                #expect(try await fs.stat(path).size == UInt64(size))
                #expect(try await readAll(fs, path) == data)
            }
            let big = try await readAll(fs, "/config/fixtures/media/random-8m.bin")
            let line = String(decoding: try await readAll(fs, "/config/fixtures/media/random-8m.sha256"), as: UTF8.self)
            let expected = String(line.prefix(64))
            let hex = { (d: Data) in SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
            #expect(big.count == 8 * 1024 * 1024)
            #expect(hex(big) == expected)
            try await writeAll(fs, "\(dir)/8m.bin", big)
            #expect(hex(try await readAll(fs, "\(dir)/8m.bin")) == expected)
        }
    }

    @Test(arguments: StandServer.allCases)
    func readsFromAnOffset(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/f.bin"
            let data = randomData(1_048_577)
            try await writeAll(fs, path, data)
            for offset in [0, 1, 500_001, data.count - 1, data.count, data.count + 1000] {
                let reader = try await fs.openRead(path, from: UInt64(offset))
                #expect(reader.size == UInt64(data.count))
                var rest = Data()
                while case let chunk = try await reader.read(maxLength: 256 * 1024), !chunk.isEmpty { rest.append(chunk) }
                await reader.close()
                // A plain Bool: on a mismatch the test would look for the difference of two long files, for minutes.
                let same = rest == data.dropFirst(offset)
                #expect(same, "from \(offset)")
            }
            // The offset was for that one transfer only.
            let whole = try await readAll(fs, path) == data
            #expect(whole)
            await #expect(throws: RemoteError.notFound(path: "\(dir)/none")) { _ = try await fs.openRead("\(dir)/none", from: 5) }
            #expect(await fs.pool.leasedCount == 0)
        }
    }

    /// vsftpd has no `MFMT`, and no `MLSD` to list exact dates with.
    @Test(arguments: StandServer.allCases)
    func setsTheDateOfAFile(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/it's a \u{444}\u{430}\u{439}\u{43B}.txt"
            let data = randomData(100_001)
            try await writeAll(fs, path, data)
            let before = try await fs.stat(path)
            let date = Date(timeIntervalSince1970: 1_700_000_001)
            let isSet = try await fs.setModified(path, date.addingTimeInterval(0.9))
            #expect(isSet == (server == .pureFTPd))

            let listed = try #require(try await fs.list(dir).first)
            #expect(listed.size == UInt64(data.count))
            #expect(fs.listsExactDates == (server == .pureFTPd))
            if isSet { #expect(listed.modified == date) }
            #expect(try await fs.stat(path).modified == (isSet ? date : before.modified))
            let same = try await readAll(fs, path) == data
            #expect(same)
            if isSet {
                await #expect(throws: RemoteError.self) { _ = try await fs.setModified("\(dir)/none", date) }
            }
        }
    }

    /// An upload cut in the middle and continued from the size the server has.
    @Test(arguments: StandServer.allCases)
    func continuesACutUpload(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/cut.bin"
            let data = randomData(3_000_000)
            let cut = try await fs.openWrite(path, mode: .createNew, permissions: nil)
            try await cut.write(data.prefix(1_234_567))
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await cut.write(data.subdata(in: 1_234_567..<2_000_000))
            }
            await #expect(throws: RemoteError.cancelled) { try await cancelled.value }
            #expect(await cut.confirmedOffset == nil)

            // The server may still be storing what it has received.
            var size = try await fs.stat(path).size
            while true {
                try await Task.sleep(for: .milliseconds(300))
                let now = try await fs.stat(path).size
                if now == size { break }
                size = now
            }
            let offset = try #require(size)
            #expect(offset > 0 && offset <= 1_234_567)
            try await fs.chmod(path, Permissions(mode: 0o640))
            let writer = try await fs.openWrite(path, continuingAt: offset)
            #expect(await writer.confirmedOffset == nil)
            try await writer.write(data.subdata(in: Int(offset)..<data.count))
            try await writer.close()
            #expect(await writer.confirmedOffset == nil)
            let same = try await readAll(fs, path) == data
            #expect(same)
            #expect(try await fs.list(dir).first?.permissions == Permissions(mode: 0o640))
        }
    }

    @Test(arguments: StandServer.allCases)
    func continuingNeedsAFileOfThatSize(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/f.txt"
            try await writeAll(fs, path, Data("0123456789".utf8))
            for offset: UInt64 in [0, 9, 11] {
                await #expect(throws: RemoteError.unexpectedSize(path)) { _ = try await fs.openWrite(path, continuingAt: offset) }
            }
            await #expect(throws: RemoteError.notFound(path: "\(dir)/none")) {
                _ = try await fs.openWrite("\(dir)/none", continuingAt: 0)
            }
            await #expect(throws: RemoteError.notRegularFile(dir)) { _ = try await fs.openWrite(dir, continuingAt: 0) }
            #expect(try await fs.list(dir).map(\.name) == ["f.txt"])
            #expect(try await readAll(fs, path) == Data("0123456789".utf8))
            #expect(await fs.pool.leasedCount == 0)
        }
    }

    @Test(arguments: StandServer.allCases)
    func roundTripTrickyNames(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let names = ["my file.txt", "it's.txt", "\u{41E}\u{442}\u{447}\u{451}\u{442}.txt", "-rf", " lead space.txt"]
            for name in names { try await writeAll(fs, "\(dir)/\(name)", Data(name.utf8)) }
            #expect(Set(try await fs.list(dir).map(\.name)) == Set(names))
            for name in names {
                #expect(try await readAll(fs, "\(dir)/\(name)") == Data(name.utf8))
                #expect(try await fs.stat("\(dir)/\(name)").kind == .file)
            }
        }
    }

    @Test(arguments: StandServer.allCases)
    func createNewOnExistingIsAlreadyExists(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/a.txt"
            try await writeAll(fs, path, Data("one".utf8))
            await #expect(throws: RemoteError.alreadyExists(path: path)) {
                _ = try await fs.openWrite(path, mode: .createNew, permissions: nil)
            }
            #expect(try await readAll(fs, path) == Data("one".utf8))
            // A folder is not overwritten either.
            try await fs.mkdir("\(dir)/d")
            await #expect(throws: RemoteError.notRegularFile("\(dir)/d")) {
                _ = try await fs.openWrite("\(dir)/d", mode: .overwrite, permissions: nil)
            }
        }
    }

    @Test(arguments: StandServer.allCases)
    func overwriteKeepsPermissions(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/kept.txt"
            try await writeAll(fs, path, Data("first version".utf8))
            try await fs.chmod(path, Permissions(mode: 0o640))
            try await writeAll(fs, path, Data("second".utf8), mode: .overwrite)
            #expect(try await readAll(fs, path) == Data("second".utf8))
            let item = try #require(try await fs.list(dir).first { $0.name == "kept.txt" })
            #expect(item.permissions == Permissions(mode: 0o640))
            #expect(item.size == 6)
        }
    }

    @Test(arguments: StandServer.allCases)
    func readMissingIsNotFound(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            await #expect(throws: RemoteError.notFound(path: "\(dir)/missing.txt")) {
                _ = try await fs.openRead("\(dir)/missing.txt")
            }
            for path in ["/config/fixtures/sub", "/config/fixtures/fifo"] {
                await #expect(throws: RemoteError.notRegularFile(path)) { _ = try await fs.openRead(path) }
            }
            // The connection is still fine.
            #expect(try await fs.list(dir).isEmpty)
        }
    }

    @Test(arguments: StandServer.allCases)
    func statMissingIsNotFound(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            await #expect(throws: RemoteError.notFound(path: "\(dir)/missing.txt")) {
                _ = try await fs.stat("\(dir)/missing.txt")
            }
            await #expect(throws: RemoteError.notFound(path: "\(dir)/missing")) {
                _ = try await fs.list("\(dir)/missing")
            }
            await #expect(throws: RemoteError.notFound(path: "\(dir)/missing")) {
                _ = try await fs.realpath("\(dir)/missing")
            }
            #expect(try await fs.stat(dir).kind == .directory)
            #expect(try await fs.stat("/config/fixtures/my file.txt").size == 2)
            #expect(try await fs.realpath("/config/fixtures/link-dir") == "/config/fixtures/sub")
            #expect(try await fs.realpath("/config/fixtures/my file.txt") == "/config/fixtures/my file.txt")
            #expect(try await fs.stat("/").kind == .directory)
        }
    }

    @Test(arguments: StandServer.allCases)
    func deleteTree(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let top = "\(dir)/tree"
            let folders = [top, "\(top)/a", "\(top)/a/b", "\(top)/c"]
            for folder in folders { try await fs.mkdir(folder) }
            for i in 0..<20 {
                try await writeAll(fs, "\(folders[i % folders.count])/f\(i).txt", Data("\(i)".utf8))
            }
            try await fs.delete(RemoteItem(path: top, name: "tree", kind: .directory))
            await #expect(throws: RemoteError.notFound(path: top)) { _ = try await fs.stat(top) }
            #expect(try await fs.list(dir).isEmpty)
        }
    }

    /// `LIST` takes its argument as a pattern (`[2024]` matches `2`): the folder is entered with `CWD` and listed
    /// without an argument. Pure-FTPd would list with `MLSD` (no patterns): `LIST -a` is forced here.
    @Test(arguments: StandServer.allCases)
    func bracketFolderListsItsOwnContents(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let lease = try await fs.pool.lease()
            await lease.control.useListCommand(.listAll)
            await lease.release(broken: false)
            try await fs.mkdir("\(dir)/photos[2024]")
            try await fs.mkdir("\(dir)/photos2")
            try await writeAll(fs, "\(dir)/photos[2024]/a.txt", Data("a".utf8))
            try await writeAll(fs, "\(dir)/photos2/b.txt", Data("b".utf8))
            #expect(try await fs.list("\(dir)/photos[2024]").map(\.name) == ["a.txt"])
            #expect(try await fs.list("\(dir)/photos2").map(\.name) == ["b.txt"])
            await #expect(throws: RemoteError.notFound(path: "\(dir)/photos[2024]/missing")) {
                _ = try await fs.stat("\(dir)/photos[2024]/missing")
            }
            try await fs.delete(RemoteItem(path: "\(dir)/photos[2024]", name: "photos[2024]", kind: .directory))
            #expect(try await fs.list(dir).map(\.name) == ["photos2"])
        }
    }

    /// A folder that may be entered but not read (`0311`, like `/home/*` at hostings): refused, not shown empty.
    @Test(arguments: StandServer.allCases)
    func unreadableFolderIsRefused(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let locked = "\(dir)/locked"
            try await fs.mkdir(locked)
            try await writeAll(fs, "\(locked)/f.txt", Data("f".utf8))
            try await fs.chmod(locked, Permissions(mode: 0o311))
            let refusal = await #expect(throws: RemoteError.self) { _ = try await fs.list(locked) }
            if case let .serverRefused(.list, path, reply, _)? = refusal {
                #expect(path == locked && !reply.isEmpty)
            } else {
                Issue.record("locked: \(String(describing: refusal))")
            }
            // The refusal is that folder's: others are still listed with the same command.
            #expect(try await fs.list(dir).map(\.name) == ["locked"])
            // Pure-FTPd will not change the mode of a folder it cannot read: back to normal from the SSH side.
            _ = try sshdExec("chmod", "755", locked)
        }
    }

    @Test(arguments: StandServer.allCases)
    func renameAndMkdir(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            try await fs.mkdir("\(dir)/d")
            await #expect(throws: RemoteError.alreadyExists(path: "\(dir)/d")) { try await fs.mkdir("\(dir)/d") }
            try await writeAll(fs, "\(dir)/f.txt", Data("f".utf8))
            try await writeAll(fs, "\(dir)/other.txt", Data("o".utf8))
            try await fs.rename("\(dir)/f.txt", to: "\(dir)/d/g.txt")
            #expect(try await fs.stat("\(dir)/d/g.txt").kind == .file)
            await #expect(throws: RemoteError.notFound(path: "\(dir)/f.txt")) { _ = try await fs.stat("\(dir)/f.txt") }
            // Never over another file.
            await #expect(throws: RemoteError.alreadyExists(path: "\(dir)/other.txt")) {
                try await fs.rename("\(dir)/d/g.txt", to: "\(dir)/other.txt")
            }
            #expect(try await readAll(fs, "\(dir)/other.txt") == Data("o".utf8))
            await #expect(throws: RemoteError.notFound(path: "\(dir)/nothing")) {
                try await fs.rename("\(dir)/nothing", to: "\(dir)/x")
            }
            try await fs.remove("\(dir)/d/g.txt")
            #expect(try await fs.list("\(dir)/d").isEmpty)
        }
    }

    /// A chain, and three files that take each other's names; the server's own rename would replace a file.
    @Test(arguments: StandServer.allCases)
    func severalItemsAreRenamed(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            func rename(_ pairs: [(String, String)]) async throws -> RenameResult {
                let folder = try await fs.list(dir)
                let items = try pairs.map { pair in try #require(folder.first { $0.name == pair.0 }) }
                let plan = RenamePlan(items: items, newNames: pairs.map(\.1), folder: items)
                return await BatchRename(plan: plan, fs: fs, leave: { Issue.record("left: \($0.path)") }, progress: { _ in }).run()
            }
            func contents() async throws -> [String] {
                var all: [String] = []
                for item in try await fs.list(dir) {
                    all.append("\(item.name)=\(String(decoding: try await readAll(fs, item.path), as: UTF8.self))")
                }
                return all.sorted()
            }
            for name in ["1", "2", "3", ".x"] { try await writeAll(fs, "\(dir)/\(name)", Data(name.utf8)) }
            let chain = try await rename([("1", "2"), ("2", "3"), ("3", "4")])
            #expect(chain.renamed.count == 3 && chain.failures.isEmpty)
            #expect(try await contents() == [".x=.x", "2=1", "3=2", "4=3"])
            let cycle = try await rename([("2", "3"), ("3", "4"), ("4", "2")])
            #expect(cycle.renamed.count == 3 && cycle.failures.isEmpty)
            #expect(try await contents() == [".x=.x", "2=3", "3=1", "4=2"])
            let refused = try await rename([("2", ".x")])
            #expect(refused.renamed.isEmpty && refused.failures.map(\.message) == [".x already exists."])
            #expect(try await contents() == [".x=.x", "2=3", "3=1", "4=2"])
        }
    }

    /// Both spellings of one name are two files on the server.
    @Test(arguments: StandServer.allCases)
    func spellingsAreTwoFiles(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let composed = "\(dir)/\u{E9}.txt", decomposed = "\(dir)/e\u{301}.txt"
            func names() async throws -> Set<ExactText> { Set(try await fs.list(dir).map { ExactText($0.name) }) }
            try await writeAll(fs, composed, Data("one".utf8))
            try await writeAll(fs, decomposed, Data("two".utf8))
            #expect(try await names() == [ExactText("\u{E9}.txt"), ExactText("e\u{301}.txt")])
            #expect(try await readAll(fs, composed) == Data("one".utf8))
            #expect(try await readAll(fs, decomposed) == Data("two".utf8))

            // Neither is renamed over the other, and each can be renamed.
            for (from, to) in [(composed, decomposed), (decomposed, composed)] {
                await #expect(throws: RemoteError.alreadyExists(path: to)) { try await fs.rename(from, to: to) }
            }
            #expect(try await names().count == 2)
            try await fs.rename(decomposed, to: "\(dir)/x.txt")
            #expect(try await readAll(fs, "\(dir)/x.txt") == Data("two".utf8))
            #expect(try await readAll(fs, composed) == Data("one".utf8))
            // From one spelling to the other.
            try await fs.rename(composed, to: decomposed)
            #expect(try await names() == [ExactText("e\u{301}.txt"), ExactText("x.txt")])
            try await fs.rename("\(dir)/x.txt", to: composed)

            let item = try #require(try await fs.list(dir).first { ExactText($0.path) == ExactText(decomposed) })
            try await fs.delete(item)
            #expect(try await names() == [ExactText("\u{E9}.txt")])
            #expect(try await readAll(fs, composed) == Data("two".utf8))
        }
    }

    /// A folder is not taken for the link that has the other spelling of its name, nor the link for the folder.
    @Test(arguments: StandServer.allCases)
    func linkWithTheOtherSpellingOfAFolder(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let folder = "\(dir)/caf\u{E9}", link = "\(dir)/cafe\u{301}"
            try await fs.mkdir(folder)
            try await writeAll(fs, "\(folder)/keep.txt", Data("k".utf8))
            _ = try sshdExec("ln", "-s", folder, link)
            // Listed before the link took the folder's place.
            try await fs.delete(RemoteItem(path: link, name: "cafe\u{301}", kind: .directory))
            #expect(Set(try await fs.list(dir).map { ExactText($0.name) }) == [ExactText("caf\u{E9}")])
            #expect(try await readAll(fs, "\(folder)/keep.txt") == Data("k".utf8))
        }
    }

    /// A name that begins with a combining mark.
    @Test(arguments: StandServer.allCases)
    func nameBeginningWithACombiningMark(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let folder = RemotePath.join(dir, "\u{301}d"), file = RemotePath.join(folder, "\u{301}f")
            try await fs.mkdir(folder)
            try await writeAll(fs, file, Data("f".utf8))
            #expect(try await fs.list(folder).map { ExactText($0.path) } == [ExactText(file)])
            #expect(ExactText(try await fs.stat(file).name) == ExactText("\u{301}f"))
            #expect(try await readAll(fs, file) == Data("f".utf8))
            try await fs.delete(try await fs.stat(folder))
            #expect(try await fs.list(dir).isEmpty)
        }
    }

    @Test(arguments: StandServer.allCases)
    func chmodWorksOrSaysUnsupported(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/p.txt"
            try await writeAll(fs, path, Data("p".utf8), permissions: Permissions(mode: 0o600))
            #expect(try await fs.list(dir).first?.permissions == Permissions(mode: 0o600))
            try await fs.chmod(path, Permissions(mode: 0o604))
            #expect(try await fs.list(dir).first?.permissions == Permissions(mode: 0o604))
        }
    }

    /// A file with a composed name, downloaded (the Mac's URL of it is decomposed) and uploaded again: one file.
    @Test(arguments: StandServer.allCases)
    func downloadedFileGoesBackToItsName(server: StandServer) async throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: "hostdeck-it-names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            try await checkRoundTripOfComposedNames(fs, dir: dir, temp: temp)
        }
    }

    /// vsftpd serves names as bytes on disk; in «Auto» the cp1251 folder settles new names on Windows-1251.
    @Test func cp1251RoundTrip() async throws {
        try await withScratch(.vsftpd, encoding: .auto) { (fs: FTPFileSystem, dir: String) async throws in
            #expect(try await fs.list("/config/ftp/cp1251").map(\.name) == ["\u{41E}\u{442}\u{447}\u{451}\u{442}.txt"])
            try await writeAll(fs, "\(dir)/\u{422}\u{435}\u{441}\u{442}.txt", Data("t".utf8))
            let onDisk = try sshdExec("ls", dir)
            #expect(onDisk == "\u{422}\u{435}\u{441}\u{442}.txt\n".data(using: .windowsCP1251))
            #expect(try await fs.list(dir).map(\.name) == ["\u{422}\u{435}\u{441}\u{442}.txt"])
            #expect(try await readAll(fs, "\(dir)/\u{422}\u{435}\u{441}\u{442}.txt") == Data("t".utf8))
            #expect(try await readAll(fs, "/config/ftp/cp1251/\u{41E}\u{442}\u{447}\u{451}\u{442}.txt") == Data("x\n".utf8))
        }
    }

    @Test(arguments: StandServer.allCases)
    func cancelledUploadLeavesNoNewFile(server: StandServer) async throws {
        try await withScratch(server) { (fs: FTPFileSystem, dir: String) async throws in
            let path = "\(dir)/cancelled.bin"
            let data = randomData(8 * 1024 * 1024)
            let sent = Mutex(0)
            let upload = Task {
                let writer = try await fs.openWrite(path, mode: .createNew, permissions: nil)
                do {
                    var offset = 0
                    while offset < data.count {
                        let end = min(offset + 65536, data.count)
                        try await writer.write(data.subdata(in: offset..<end))
                        sent.withLock { $0 = end }
                        offset = end
                    }
                } catch {
                    _ = try? await writer.close()
                    throw error
                }
                try await writer.close()
            }
            while sent.withLock({ $0 }) < 1024 * 1024 { try await Task.sleep(for: .milliseconds(5)) }
            let clock = ContinuousClock()
            let start = clock.now
            upload.cancel()
            await #expect(throws: RemoteError.cancelled) { try await upload.value }
            #expect(clock.now - start < .seconds(3))
            #expect(sent.withLock { $0 } < data.count)
            // As TransferManager does: the new file is removed.
            do { try await fs.remove(path) } catch RemoteError.notFound {}
            await #expect(throws: RemoteError.notFound(path: path)) { _ = try await fs.stat(path) }
            #expect(try await fs.list(dir).isEmpty)
        }
    }
}

/// `FTPFileSystem` against scripted servers (no stand).
@Suite("FTP file system (scripted server)", .english, .timeLimit(.minutes(2)))
struct FTPFileSystemScriptedTests {
    /// Login and setup replies; other lines go to `rest`.
    private static func script(feat: String = "211-Features:\r\n EPSV\r\n SIZE\r\n MDTM\r\n211 End\r\n",
                               _ rest: @escaping @Sendable (String) -> String?) -> @Sendable (String) -> String? {
        { line in
            switch line {
            case _ where line.hasPrefix("USER "): "331 Password\r\n"
            case _ where line.hasPrefix("PASS "): "230 Logged in\r\n"
            case "FEAT": feat
            case "TYPE I": "200 Binary\r\n"
            case "PWD": "257 \"/home/u\" is the current directory\r\n"
            case "QUIT": "221 Bye\r\n"
            default: rest(line)
            }
        }
    }

    private func fileSystem(_ scripted: ScriptedTCPServer) async throws -> (FTPFileSystem, FTPConnectionPool) {
        try await makeFileSystem(Server(proto: .ftp, host: "127.0.0.1", port: scripted.port, user: "u"), password: "p")
    }

    @Test func chmodUnsupportedIsSaid() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            line.hasPrefix("SITE") ? "500 Unknown SITE command.\r\n" : "200 OK\r\n"
        })
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.other("The server does not support changing permissions over FTP.")) {
            try await fs.chmod("/home/u/a.txt", Permissions(mode: 0o644))
        }
        #expect(scripted.received.contains("SITE CHMOD 0644 /home/u/a.txt"))
        await pool.close()
        await scripted.stop()
    }

    private static let withMFMT = "211-Features:\r\n EPSV\r\n MFMT\r\n211 End\r\n"
    /// 2026-12-26 10:12:00.9 UTC.
    private static let date = Date(timeIntervalSince1970: 1_798_279_920.9)

    @Test func setsADate() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script(feat: Self.withMFMT) { line in
            switch line {
            case "MFMT 20261226101200 /a b.txt": "213 Modify=20261226101200; /a b.txt\r\n"
            case _ where line.hasPrefix("MFMT "): "550 No such file\r\n"
            default: "500 ?\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        #expect(try await fs.setModified("/a b.txt", Self.date))
        // One file's refusal: the command stays in use.
        await #expect(throws: RemoteError.serverRefused(action: .write, path: "/none", reply: "No such file")) {
            _ = try await fs.setModified("/none", Self.date)
        }
        #expect(try await fs.setModified("/a b.txt", Self.date))
        #expect(scripted.received.filter { $0.hasPrefix("MFMT") }
            == ["MFMT 20261226101200 /a b.txt", "MFMT 20261226101200 /none", "MFMT 20261226101200 /a b.txt"])
        await #expect(throws: RemoteError.self) { _ = try await fs.setModified("a b.txt", Self.date) }
        // A date the command has no way to say.
        #expect(try await !fs.setModified("/a b.txt", Date(timeIntervalSince1970: 1e12)))
        #expect(scripted.received.filter { $0.hasPrefix("MFMT") }.count == 3)
        await pool.close()
        await scripted.stop()
    }

    @Test func aServerWithoutMFMTIsNotAsked() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { _ in "213 OK\r\n" })
        let (fs, pool) = try await fileSystem(scripted)
        let before = scripted.received
        #expect(try await !fs.setModified("/a.txt", Self.date))
        #expect(scripted.received == before)
        // The next answer needs no connection: there is none to be had any more.
        await pool.close()
        #expect(try await !fs.setModified("/b.txt", Self.date))
        await scripted.stop()
    }

    /// `FEAT` names `MFMT`, but the server does not know it: asked once, whatever connection comes next. `202` is
    /// positive, yet it says that nothing was done.
    @Test(arguments: [202, 500, 502, 504]) func mfmtUnknownAfterAll(code: Int) async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script(feat: Self.withMFMT) { _ in
            "\(code) Unknown command\r\n"
        })
        let (fs, pool) = try await fileSystem(scripted)
        #expect(try await !fs.setModified("/a.txt", Self.date))
        let first = try await pool.lease()
        #expect(try await !fs.setModified("/b.txt", Self.date))
        await first.release(broken: false)
        #expect(scripted.received.filter { $0.hasPrefix("MFMT") } == ["MFMT 20261226101200 /a.txt"])
        await pool.close()
        await scripted.stop()
    }

    /// `MLSD` gives dates in UTC to the second, `LIST` does not. This server names `MLSD` in `FEAT` either way.
    @Test(arguments: [true, false]) func datesOfAListing(mlsd: Bool) async throws {
        let data = try await ScriptedTCPServer.start(reply: mlsd
            ? "type=file;size=1;modify=20261121100000; b.txt\r\n" : "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case "MLSD /x" where mlsd: "150 Here it comes\r\n226 Done\r\n"
                case "LIST -a" where !mlsd: "150 Here it comes\r\n226 Done\r\n"
                case "CWD /x": "250 OK\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        #expect(fs.listsExactDates)
        #expect(try await fs.list("/x").count == 1)
        #expect(fs.listsExactDates == mlsd)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// One line of the answer is not understood: the listing has the rest and says that something is missing.
    @Test(arguments: [true, false], [true, false]) func aListingSaysWhatItLeavesOut(mlsd: Bool, odd: Bool) async throws {
        let good = mlsd ? "type=file;size=1;modify=20261121100000; b.txt\r\n" : "-rw-r--r-- 1 u u 2 Nov 21 10:00 b.txt\r\n"
        let lost = mlsd ? "size=5; lost.txt\r\n" : "-rw-r--r-- 1 ann domain users 5 Dec 20 10:12 lost.txt\r\n"
        let data = try await ScriptedTCPServer.start(reply: good + (odd ? lost : ""))
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: mlsd ? "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n" : "211-Features:\r\n EPSV\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case "MLSD /x", "LIST -a": "150 Here it comes\r\n226 Done\r\n"
                case "CWD /x": "250 OK\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        let listing = try await fs.contents(of: "/x")
        #expect(listing.items.map(\.name) == ["b.txt"])
        #expect(listing.isIncomplete == odd)
        #expect(try await fs.list("/x") == listing.items)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// Whether `/d/lost.txt` is certainly not there. `names`: how the server answers a question for it by name; `list`:
    /// what is listed in `/d`, nil when that is refused; `closing`: the reply after the list; `folder`: whether `/d` is there.
    private func isMissing(knows: String = "MLST", names: String = "550 No such file", list: String? = "type=file;size=1; b.txt\r\n",
                           closing: String = "226 Done", folder: Bool = true, path: String = "/d/lost.txt",
                           parent: RemoteListing? = nil) async throws -> (answer: Bool, asked: [String]) {
        let data = try await ScriptedTCPServer.start(reply: list ?? "")
        let root = try await ScriptedTCPServer.start(reply: folder ? "type=dir; d\r\n" : "type=dir; e\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n \(knows)\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(folder ? data.port : root.port)|)\r\n"
                case "MLSD /d": list == nil || !folder ? "550 Permission denied\r\n" : "150 Here it comes\r\n\(closing)\r\n"
                case "MLSD /": "150 Here it comes\r\n226 Done\r\n"
                case "MLST /d": folder ? "250-Listing\r\n type=dir; /d\r\n250 End\r\n" : "550 No such file\r\n"
                case _ where line.hasPrefix("\(knows) "): "\(names)\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        let answer = try await fs.isMissing(path, parent: parent)
        await pool.close()
        await scripted.stop()
        await data.stop()
        await root.stop()
        return (answer, scripted.received)
    }

    @Test func certainlyMissing() async throws {
        #expect(try await isMissing().answer)
        // One that speaks of permission is no answer, whatever the listing has. The file's own name says nothing.
        for text in ["Permission denied", "PERMISSION problem", "/d/lost.txt: Operation not allowed", "Can't access file"] {
            #expect(try await !isMissing(names: "550 \(text)").answer, "\(text)")
        }
        for text in ["/d/access.log: No such file", "access.log not found"] {
            #expect(try await isMissing(names: "550 \(text)", path: "/d/access.log").answer, "\(text)")
        }
        #expect(try await !isMissing(names: "550 No access", path: "/d/access").answer)
        // Any other text says nothing: the listing does.
        #expect(try await isMissing(names: "550 What?").answer)
        #expect(try await !isMissing(names: "550 What?", list: "type=file;size=1; lost.txt\r\n").answer)
        #expect(try await !isMissing(names: "550 Permission denied", list: "type=file;size=1; lost.txt\r\n").answer)
        #expect(try await !isMissing(list: "type=file;size=1; LOST.txt\r\n").answer)
        // There, or not a clear answer.
        for reply in ["250-Listing\r\n type=file;size=1; /d/lost.txt\r\n250 End", "450 Busy", "553 Not allowed", "530 Not logged in"] {
            #expect(try await !isMissing(names: reply).answer, "\(reply)")
        }
    }

    @Test func aListingThatIsNotCompleteIsNotCertain() async throws {
        #expect(try await !isMissing(list: "type=file;size=1; b.txt\r\ngarbage\r\n").answer)
        #expect(try await !isMissing(list: nil).answer)
        #expect(try await !isMissing(closing: "226 Output truncated to 10000 matches").answer)
        #expect(try await !isMissing(path: "/d/.env").answer)
        #expect(try await isMissing(list: "type=file;size=1; .other\r\n", path: "/d/.env").answer)
    }

    /// Without `MLST` a file is asked for with `SIZE`, and without that there is only the listing.
    @Test func missingWithoutMLST() async throws {
        let bySize = try await isMissing(knows: "SIZE")
        #expect(bySize.answer && bySize.asked.contains("SIZE /d/lost.txt") && !bySize.asked.contains { $0.hasPrefix("MLST") })
        #expect(try await !isMissing(knows: "SIZE", names: "213 5").answer)
        #expect(try await !isMissing(knows: "SIZE", list: "type=dir; lost.txt\r\n").answer)
        #expect(try await isMissing(knows: "REST").answer)
        #expect(try await !isMissing(knows: "REST", list: "type=file; lost.txt\r\n").answer)
    }

    @Test func aMissingFolderHasNothing() async throws {
        #expect(try await isMissing(folder: false).answer)
    }

    @Test func aListingAtHandIsUsed() async throws {
        let item = RemoteItem(path: "/d/b.txt", name: "b.txt", kind: .file)
        let known = try await isMissing(parent: RemoteListing(items: [item]))
        #expect(known.answer && !known.asked.contains { $0.hasPrefix("MLSD") })
        #expect(try await !isMissing(parent: RemoteListing(items: [item], isIncomplete: true)).answer)
    }

    /// The server ends the list at a number of files, and only its closing reply says so.
    @Test(arguments: ["MLSD /x", "LIST -a"], ["226 Output truncated to 10000 matches", "226-Options: -a\r\n226 OUTPUT TRUNCATED", "226 3 matches total",
                                                "226 Sortie tronqu\u{E9}e \u{E0} 10000", "226 Salida truncada a 10000", "226 Output TRONCATO a 10000",
                                                "226 Ausgabe auf 10000 Treffer beschr\u{E4}nkt"])
    func aListThatTheServerCutShort(_ command: String, _ reply: String) async throws {
        let isMLSD = command.hasPrefix("MLSD")
        let data = try await ScriptedTCPServer.start(
            reply: isMLSD ? "type=file;size=1;modify=20261121100000; b.txt\r\n" : "-rw-r--r-- 1 u u 1 Nov 21 10:00 b.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n\(isMLSD ? " MLSD\r\n" : "")211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case command: "150 Here it comes\r\n\(reply)\r\n"
                case "CWD /x": "250 OK\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        let listing = try await fs.contents(of: "/x")
        #expect(listing.isIncomplete == !reply.contains("total"))
        #expect(try await fs.list("/x").map(\.name) == ["b.txt"])
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `x.txt` is a link on the server, to "My Files". On the Mac it is a folder with something in it.
    @Test func aLinkToANameWithASpaceIsNotMissing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "hostdeck-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "x.txt"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "x.txt/inner"))
        try Data("a".utf8).write(to: root.appending(path: "old"))
        let data = try await ScriptedTCPServer.start(reply: "type=file;size=1;modify=20261121100000; b.txt\r\n"
            + "type=OS.unix=slink:My Files;size=20;modify=20261121100000; x.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case "MLSD /x": "150 Here it comes\r\n226 Done\r\n"
                case "CWD /x/x.txt": "250 OK\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        let comparison = try await FolderComparison.compare(mac: root, server: "/x", direction: .toMac, skip: SkipRules(""),
                                                            local: RealLocalFileSystem(), fs: fs, listsSeveral: false)
        #expect(comparison.entries.map { $0.relative.joined(separator: "/") } == ["b.txt", "old"])
        #expect(comparison.entries.map(\.action) == [.add, .delete])
        #expect(comparison.leftOut.map(\.name) == ["x.txt"])
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `MLST` need not tell the size. A server without `SIZE` is not asked for it.
    @Test(arguments: [true, false]) func aSizeThatMLSTLacks(hasSize: Bool) async throws {
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLST\r\n\(hasSize ? " SIZE\r\n" : "")211 End\r\n") { line in
                switch line {
                case "MLST /a.txt": "250-Listing\r\n type=file;modify=20261121100000; /a.txt\r\n250 End\r\n"
                case "MLST /b.txt": "250-Listing\r\n type=file;size=7;modify=20261121100000; /b.txt\r\n250 End\r\n"
                case "MLST /d": "250-Listing\r\n type=dir;modify=20261121100000; /d\r\n250 End\r\n"
                case "SIZE /a.txt": "213 5\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        let item = try await fs.stat("/a.txt")
        #expect(item.size == (hasSize ? 5 : nil))
        #expect(item.kind == .file && item.modified == FTPTime.parseMDTM("20261121100000"))
        #expect(try await fs.stat("/b.txt").size == 7)
        #expect(try await fs.stat("/d").kind == .directory)
        #expect(scripted.received.filter { $0.hasPrefix("SIZE") } == (hasSize ? ["SIZE /a.txt"] : []))
        await pool.close()
        await scripted.stop()
    }

    /// Whatever the command, a server can be set up to keep such names to itself. One that is seen shows that it does not.
    @Test(arguments: ["MLSD", "LIST -a", "LIST"], [nil, ".htaccess", "..."] as [String?])
    func dotNamesThatAreNotSeen(_ command: String, _ name: String?) async throws {
        let line = { (name: String, isFolder: Bool) in
            command == "MLSD" ? "type=\(isFolder ? "dir" : "file");size=1; \(name)\r\n"
                : "\(isFolder ? "d" : "-")rw-r--r-- 1 u u 2 Nov 21 10:00 \(name)\r\n"
        }
        let data = try await ScriptedTCPServer.start(
            reply: line(".", true) + line("..", true) + line("b.txt", false) + (name.map { line($0, false) } ?? ""))
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: command == "MLSD" ? "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n"
                : "211-Features:\r\n EPSV\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case _ where line == command || line == "\(command) /x": "150 Here it comes\r\n226 Done\r\n"
                case "CWD /x": "250 OK\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        let listing = try await fs.contents(of: "/x")
        #expect(listing.items.map(\.name) == ["b.txt"] + (name.map { [$0] } ?? []))
        #expect(listing.mayHideDotNames == (name == nil))
        #expect(!listing.isIncomplete)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// The server has sent everything and says so, but the connection for the data is lost before all of it arrived.
    @Test(arguments: [false, true]) func aResetIsNotTheEndOfTheFile(reset: Bool) async throws {
        let data = try await ScriptedTCPServer.start(reply: "the first half", reset: reset)
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("SIZE "): reset ? "213 28\r\n" : "213 14\r\n"
            case _ where line.hasPrefix("RETR "): "150 Here it comes\r\n226 Done\r\n"
            default: "500 ?\r\n"
            }
        })
        for _ in 0..<5 {
            let (fs, pool) = try await fileSystem(scripted)
            func readAll() async throws {
                let reader = try await fs.openRead("/home/u/a.txt")
                while !(try await reader.read(maxLength: 1000)).isEmpty {}
            }
            if reset {
                await #expect(throws: RemoteError.dataConnectionFailed(reply: nil)) { try await readAll() }
            } else {
                try await readAll()
            }
            await pool.close()
        }
        await scripted.stop()
        await data.stop()
    }

    /// Renames `from` to another case or spelling of it, which the server says exists. `listed`: the names in the
    /// folder; nil: it cannot be listed. Whether the server was told to rename.
    private func renamed(_ from: String, to: String, listed: [String]?) async throws -> Bool {
        let lines = (listed ?? []).map { "type=file;size=1; \($0)\r\n" }.joined()
        let data = try await ScriptedTCPServer.start(reply: lines)
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script(
            feat: "211-Features:\r\n EPSV\r\n MLSD\r\n MLST type*;size*;\r\n211 End\r\n"
        ) { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case "MLSD /d": listed == nil ? "550 No permission\r\n" : "150 Here it comes\r\n226 Done\r\n"
            case _ where line.hasPrefix("MLST "): "250-Begin\r\n type=file;size=1; x\r\n250 End\r\n"
            case _ where line.hasPrefix("RNFR "): "350 Go on\r\n"
            case _ where line.hasPrefix("RNTO "): "250 Renamed\r\n"
            default: "500 ?\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        do {
            try await fs.rename("/d/" + from, to: "/d/" + to)
        } catch {
            #expect(error == .alreadyExists(path: "/d/" + to))
        }
        await pool.close()
        await scripted.stop()
        await data.stop()
        return scripted.received.contains { $0.hasPrefix("RNTO ") }
    }

    /// On a server that takes both names for one file (a Mac) the "existing" file is the one renamed. Only the
    /// folder's listing tells that from another file, which `RNTO` would replace.
    @Test(arguments: [("\u{E9}", "e\u{301}"), ("e\u{301}", "\u{E9}"), ("a", "A")])
    func renameToAnotherSpelling(from: String, to: String) async throws {
        #expect(try await renamed(from, to: to, listed: [from, "other"]))
        #expect(try await !renamed(from, to: to, listed: [from, to]))
        #expect(try await !renamed(from, to: to, listed: [to]))
        #expect(try await !renamed(from, to: to, listed: nil))
    }

    /// `action` on a server with Windows-1251 names and neither `MLST` nor `SIZE`: `stat` has only the folder's
    /// listing, where `/d` has `listed` (`ls -l` lines without the date). What the server was told.
    private func onPlainCp1251Server(listed: [String], _ action: (FTPFileSystem) async throws -> Void) async throws -> [String] {
        let lines = listed.map { $0.replacingOccurrences(of: "|", with: " 1 u u 2 Nov 21 10:00 ") + "\r\n" }.joined()
        let data = try await ScriptedTCPServer.start(reply: try #require(lines.data(using: .windowsCP1251)))
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script(
            feat: "211-Features:\r\n EPSV\r\n211 End\r\n"
        ) { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case "CWD /d": "250 OK\r\n"
            case _ where line.hasPrefix("CWD "): "550 No such folder\r\n"
            case _ where line.hasPrefix("LIST"): "150 Here it comes\r\n226 Done\r\n"
            case _ where line.hasPrefix("STOR "): "150 Go on\r\n226 Done\r\n"
            case _ where line.hasPrefix("RNFR "): "350 Go on\r\n"
            case _ where line.hasPrefix("RNTO "), _ where line.hasPrefix("DELE "): "250 Done\r\n"
            default: "500 ?\r\n"
            }
        })
        var server = Server(proto: .ftp, host: "127.0.0.1", port: scripted.port, user: "u")
        server.nameEncoding = .windows1251
        let (fs, pool) = try await makeFileSystem(server, password: "p")
        do { try await action(fs) } catch {
            await pool.close(); await scripted.stop(); await data.stop()
            throw error
        }
        await pool.close(); await scripted.stop(); await data.stop()
        return scripted.received
    }

    /// Both spellings of U+0439 are one byte in Windows-1251, so they are one file: an upload or a rename to the
    /// other spelling would replace it.
    @Test func bothSpellingsAreOneNameInASingleByteEncoding() async throws {
        let typed = "/d/\u{438}\u{306}.txt"
        let received = try await onPlainCp1251Server(listed: ["-rw-r--r--|\u{439}.txt", "-rw-r--r--|a.txt"]) { (fs: FTPFileSystem) async throws in
            #expect(try await fs.stat(typed).kind == .file)
            await #expect(throws: RemoteError.alreadyExists(path: typed)) {
                let writer = try await fs.openWrite(typed, mode: .createNew, permissions: nil)
                try await writer.close()
            }
            await #expect(throws: RemoteError.alreadyExists(path: typed)) { try await fs.rename("/d/a.txt", to: typed) }
        }
        #expect(!received.contains { $0.hasPrefix("STOR ") || $0.hasPrefix("RNTO ") })
    }

    /// U+0439 to its capital: the capital is another file when both are listed, whatever spelling is typed.
    @Test func caseOnlyRenameInASingleByteEncoding() async throws {
        let capital = "/d/\u{418}\u{306}.txt"
        let refused = try await onPlainCp1251Server(listed: ["-rw-r--r--|\u{439}.txt", "-rw-r--r--|\u{419}.txt"]) { fs in
            await #expect(throws: RemoteError.alreadyExists(path: capital)) {
                try await fs.rename("/d/\u{439}.txt", to: capital)
            }
        }
        #expect(!refused.contains { $0.hasPrefix("RNTO ") })
        // The same name for the server: nothing else can be replaced.
        let same = try await onPlainCp1251Server(listed: ["-rw-r--r--|\u{439}.txt"]) { fs in
            try await fs.rename("/d/\u{439}.txt", to: "/d/\u{438}\u{306}.txt")
        }
        #expect(same.contains { $0.hasPrefix("RNTO ") })
    }

    /// A folder that has become a link is still seen as one.
    @Test func linkInTheOtherSpellingIsRemovedAsALink() async throws {
        let path = "/d/\u{438}\u{306}"
        let received = try await onPlainCp1251Server(listed: ["lrwxrwxrwx|\u{439} -> x"]) { fs in
            try await fs.delete(RemoteItem(path: path, name: "\u{438}\u{306}", kind: .directory))
        }
        #expect(received.contains { $0.hasPrefix("DELE ") })
    }

    /// `FEAT` names only `MLST`, the server does not know `MLSD`: `LIST -a`, and `MLSD` is not tried again on that
    /// connection. A server that does not take `-a` gets a plain `LIST`. Both list the folder entered with `CWD`.
    @Test func refusedListingCommandsFallBack() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLST type*;size*;modify*;\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case _ where line.hasPrefix("MLSD"): "500 Unknown command.\r\n"
                case "LIST -a": "501 Bad option\r\n"
                case "LIST": "150 Here it comes\r\n226 Done\r\n"
                case "CWD /x": "250 OK\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        for _ in 0..<2 {
            let items = try await fs.list("/x")
            #expect(items.map(\.path) == ["/x/a.txt"])
        }
        #expect(scripted.received.filter { $0.hasPrefix("MLSD") }.count == 1)
        #expect(scripted.received.filter { $0 == "LIST -a" }.count == 1)
        #expect(scripted.received.filter { $0 == "LIST" }.count == 2)
        #expect(!scripted.received.contains { $0.hasPrefix("LIST /") || $0.hasPrefix("LIST -a /") })
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `550` for one folder (read permission missing) is that folder's refusal, not a reason to stop using `MLSD`.
    @Test func mlsdRefusalForOneFolderKeepsMLSD() async throws {
        let data = try await ScriptedTCPServer.start(reply: "type=file;size=1;modify=20261121100000; b.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n MLST type*;size*;\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case "MLSD /a": "550 Can't check for file existence\r\n"
                case "MLSD /b": "150 Here it comes\r\n226 Done\r\n"
                case "MLST /a": "250-Begin\r\n type=dir;modify=20261121100000; /a\r\n250 End.\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.serverRefused(action: .list, path: "/a", reply: "Can't check for file existence")) {
            _ = try await fs.list("/a")
        }
        #expect(try await fs.list("/b").map(\.path) == ["/b/b.txt"])
        #expect(!scripted.received.contains { $0.hasPrefix("LIST") })
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `MLSD` unknown (`500`) → `LIST -a`; then a folder `CWD` refuses is that folder's refusal: the `500` left from
    /// `MLSD` is not taken as a refusal of `LIST -a`, which stays in use (hidden files are still listed).
    @Test func refusedFolderKeepsListAll() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case _ where line.hasPrefix("MLSD"): "500 Unknown command.\r\n"
                case "CWD /locked": "550 Permission denied.\r\n"
                case "CWD /", "CWD /x": "250 OK\r\n"
                case "LIST -a", "LIST": "150 Here it comes\r\n226 Done\r\n"
                case _ where line.hasPrefix("SIZE"): "550 No such file\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.self) { _ = try await fs.list("/locked") }
        #expect(try await fs.list("/x").map(\.path) == ["/x/a.txt"])
        #expect(scripted.received.contains("LIST -a"))
        #expect(!scripted.received.contains("LIST"))
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `501` to `MLSD` of a file («not a directory») is that path's refusal: a server that has `MLSD` keeps it.
    @Test func mlsdSyntaxRefusalOfAFileKeepsMLSD() async throws {
        let data = try await ScriptedTCPServer.start(reply: "type=file;size=1;modify=20261121100000; b.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n MLST type*;size*;\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case "MLSD /f.txt": "501 '/f.txt' is not a directory\r\n"
                case "CWD /f.txt": "550 Not a directory\r\n"
                case "MLST /f.txt": "250-Begin\r\n type=file;size=3; /f.txt\r\n250 End.\r\n"
                case "MLSD /b": "150 Here it comes\r\n226 Done\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.serverRefused(action: .list, path: "/f.txt", reply: "'/f.txt' is not a directory")) {
            _ = try await fs.list("/f.txt")
        }
        #expect(try await fs.list("/b").map(\.path) == ["/b/b.txt"])
        #expect(!scripted.received.contains { $0.hasPrefix("LIST") })
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `501` to `MLSD` of a folder `CWD` enters: the server does not really have `MLSD`; `LIST -a` from then on.
    @Test func mlsdSyntaxRefusalOfAFolderFallsBack() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script(feat: "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n") { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case _ where line.hasPrefix("MLSD"): "501 Syntax error\r\n"
                case "CWD /x": "250 OK\r\n"
                case "LIST -a": "150 Here it comes\r\n226 Done\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        for _ in 0..<2 {
            #expect(try await fs.list("/x").map(\.path) == ["/x/a.txt"])
        }
        #expect(scripted.received.filter { $0.hasPrefix("MLSD") }.count == 1)
        #expect(scripted.received.filter { $0 == "LIST -a" }.count == 2)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `LIST -a` refused with `550` in a folder `CWD` entered (a server that takes `-a` for a file name): that folder
    /// is listed with a bare `LIST`, and `LIST -a` stays in use for the next one.
    @Test func listAllRefusalRetriesBareListOnce() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(
            greeting: "220 Hi\r\n",
            respond: Self.script { line in
                switch line {
                case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
                case "CWD /x": "250 OK\r\n"
                case "LIST -a": "550 -a: No such file or directory\r\n"
                case "LIST": "150 Here it comes\r\n226 Done\r\n"
                default: "500 ?\r\n"
                }
            })
        let (fs, pool) = try await fileSystem(scripted)
        for _ in 0..<2 {
            #expect(try await fs.list("/x").map(\.path) == ["/x/a.txt"])
        }
        #expect(scripted.received.filter { $0 == "LIST -a" }.count == 2)
        #expect(scripted.received.filter { $0 == "LIST" }.count == 2)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// Lines that are no entries at all (`total N`, `.`, `..`) make an empty folder; anything else that yields no
    /// entry is a listing Hostdeck cannot read, said as such instead of showing an empty folder.
    @Test(arguments: [
        ("total 0\r\ndrwxr-xr-x 2 u u 4096 Nov 21 10:00 .\r\ndrwxr-xr-x 3 u u 4096 Nov 21 10:00 ..\r\n", true),
        ("total 2\r\n+i8388621.29609,m824255902,/,\tdev\r\n+i8388621.44468,m839956783,r,s10376,\tRFC\r\n", false),
    ])
    func listingWithoutEntries(listing: String, readable: Bool) async throws {
        let data = try await ScriptedTCPServer.start(reply: listing)
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case "CWD /x": "250 OK\r\n"
            case "LIST -a": "150 Here it comes\r\n226 Done\r\n"
            default: "500 ?\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        if readable {
            #expect(try await fs.list("/x").isEmpty)
        } else {
            await #expect(throws: RemoteError.other("Could not parse the server's file listing.")) {
                _ = try await fs.list("/x")
            }
        }
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `LIST -a` is sent in the folder `CWD` entered: a refusal after `150` names that folder, not `-a`.
    @Test func lateListingRefusalNamesTheFolder() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case "CWD /x": "250 OK\r\n"
            case "LIST -a": "150 Here it comes\r\n451 Transfer aborted: local error\r\n"
            default: "500 ?\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.serverRefused(action: .list, path: "/x", reply: "Transfer aborted: local error")) {
            _ = try await fs.list("/x")
        }
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// A cancelled transfer is not resynchronised with `ABOR` (the connection is not lent again anyway): its control
    /// connection is closed at once.
    @Test func cancelledDownloadClosesTheConnection() async throws {
        let data = try await ScriptedTCPServer.start(greeting: "", respond: { _ in "" })
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("SIZE"): "213 100\r\n"
            case _ where line.hasPrefix("MDTM"): "213 20261121100000\r\n"
            case _ where line.hasPrefix("RETR"): "150 Here it comes\r\n"
            case "ABOR": "226 Aborted\r\n"
            default: "200 OK\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        let reader = try await fs.openRead("/home/u/big.bin")
        let reading = Task { try await reader.read(maxLength: 65536) }
        try await Task.sleep(for: .milliseconds(100))
        reading.cancel()
        await #expect(throws: RemoteError.cancelled) { _ = try await reading.value }
        try await waitUntil { await pool.leasedCount == 0 }
        #expect(!scripted.received.contains("ABOR"))
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// An upload whose `226` does not come: a cancel while `close()` waits for it ends the wait at once.
    @Test func cancelWhileWaitingForUploadConfirmation() async throws {
        let data = try await ScriptedTCPServer.start(greeting: "", respond: { _ in "" })
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("SIZE"): "213 100\r\n"
            case _ where line.hasPrefix("MDTM"): "213 20261121100000\r\n"
            case _ where line.hasPrefix("STOR"): "150 Go ahead\r\n"
            case "ABOR": "226 Aborted\r\n"
            default: "200 OK\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        let writer = try await fs.openWrite("/home/u/w.bin", mode: .overwrite, permissions: nil)
        try await writer.write(Data(count: 1000))
        let closing = Task { try await writer.close() }
        try await Task.sleep(for: .milliseconds(200))
        let clock = ContinuousClock()
        let start = clock.now
        closing.cancel()
        await #expect(throws: RemoteError.cancelled) { try await closing.value }
        #expect(clock.now - start < .seconds(3))
        try await waitUntil { await pool.leasedCount == 0 }
        #expect(!scripted.received.contains("ABOR"))
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// A reader and a writer dropped without `close()` still give their connections back.
    @Test func droppedStreamsReturnTheirLeases() async throws {
        let data = try await ScriptedTCPServer.start(greeting: "", respond: { _ in "" })
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("SIZE /home/u/r.bin"): "213 100\r\n"
            case _ where line.hasPrefix("SIZE"): "550 No such file\r\n"
            case _ where line.hasPrefix("MDTM"): "213 20261121100000\r\n"
            case _ where line.hasPrefix("CWD"): "550 No such folder\r\n"
            case "LIST", "LIST -a": "150 Here it comes\r\n226 Done\r\n"
            case _ where line.hasPrefix("RETR"), _ where line.hasPrefix("STOR"): "150 Go ahead\r\n"
            case "ABOR": "226 Aborted\r\n"
            default: "200 OK\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        do {
            let reader = try await fs.openRead("/home/u/r.bin")
            #expect(await pool.leasedCount == 1)
            _ = reader
        }
        try await waitUntil { await pool.leasedCount == 0 }
        do {
            let writer = try await fs.openWrite("/home/u/w.bin", mode: .createNew, permissions: nil)
            #expect(await pool.leasedCount == 1)
            _ = writer
        }
        try await waitUntil { await pool.leasedCount == 0 }
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    // MARK: From an offset

    /// A server with a file of 10 bytes, `/f`; `answer` goes first. The data connection sends what `data` has and closes.
    private func offsetServer(_ data: ScriptedTCPServer,
                              answer: @escaping @Sendable (String) -> String?) async throws -> ScriptedTCPServer {
        try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            if let special = answer(line) { return special }
            return switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case "SIZE /f": "213 10\r\n"
            case "MDTM /f": "213 20261121100000\r\n"
            case "RETR /f", "STOR /f", "APPE /f": "150 Go ahead\r\n226 Done\r\n"
            case "CWD /": "250 OK\r\n"
            case "LIST", "LIST -a": "150 Here it comes\r\n226 Done\r\n"
            case _ where line.hasPrefix("REST "): "350 Restarting\r\n"
            case _ where line.hasPrefix("SIZE") || line.hasPrefix("CWD"): "550 No such file\r\n"
            default: "200 OK\r\n"
            }
        })
    }

    /// What was sent after the login.
    private func commands(_ server: ScriptedTCPServer) -> [String] {
        Array(server.received.drop { $0 != "PWD" }.dropFirst())
    }

    @Test func offsetCommands() async throws {
        let data = try await ScriptedTCPServer.start(reply: "56789")
        let scripted = try await offsetServer(data) { _ in nil }
        let (fs, pool) = try await fileSystem(scripted)
        let reader = try await fs.openRead("/f", from: 5)
        #expect(reader.size == 10)
        #expect(try await reader.read(maxLength: 100) == Data("56789".utf8))
        #expect(try await reader.read(maxLength: 100).isEmpty)
        await reader.close()
        #expect(commands(scripted) == ["SIZE /f", "MDTM /f", "EPSV", "REST 5", "RETR /f"])

        let writer = try await fs.openWrite("/f", continuingAt: 10)
        try await writer.close()
        #expect(commands(scripted).dropFirst(5) == ["SIZE /f", "EPSV", "APPE /f"])
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    @Test func plainOpensSendNoOffset() async throws {
        let data = try await ScriptedTCPServer.start(reply: "0123456789")
        let scripted = try await offsetServer(data) { _ in nil }
        let (fs, pool) = try await fileSystem(scripted)
        _ = try await readAll(fs, "/f")
        let writer = try await fs.openWrite("/f", mode: .overwrite, permissions: nil)
        try await writer.close()
        #expect(commands(scripted) == ["SIZE /f", "MDTM /f", "EPSV", "RETR /f", "SIZE /f", "MDTM /f", "EPSV", "STOR /f"])
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// No file was refused, only the connection for its data.
    @Test func noDataConnectionIsNoRefusal() async throws {
        let data = try await ScriptedTCPServer.start(reply: "56789")
        let scripted = try await offsetServer(data) { $0.hasPrefix("RETR") ? "425 No data connection\r\n" : nil }
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.dataConnectionFailed(reply: "No data connection")) { _ = try await fs.openRead("/f") }
        #expect(await pool.leasedCount == 0)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// Without `350` the server would send the file from its start: it is not asked to.
    @Test(arguments: ["502 No REST here", "200 Fine"])
    func refusedRESTSendsNoRETR(reply: String) async throws {
        let data = try await ScriptedTCPServer.start(reply: "0123456789")
        let scripted = try await offsetServer(data) { $0.hasPrefix("REST") ? reply + "\r\n" : nil }
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.serverRefused(action: .read, path: "/f", reply: String(reply.dropFirst(4)))) {
            _ = try await fs.openRead("/f", from: 5)
        }
        #expect(await pool.leasedCount == 0)
        #expect(commands(scripted) == ["SIZE /f", "MDTM /f", "EPSV", "REST 5"])
        #expect(try await readAll(fs, "/f") == Data("0123456789".utf8))
        #expect(scripted.received.filter { $0.hasPrefix("USER") }.count == 1)  // the same connection
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// A `5xx` says that the file cannot be read, anything else only that it cannot be now.
    @Test(arguments: [("550 No", false), ("450 Busy", true), ("451 Local error", true)])
    func aRefusalToReadSaysWhetherItIsTemporary(reply: String, isTemporary: Bool) async throws {
        let data = try await ScriptedTCPServer.start(reply: "56789")
        for (verb, offset) in [("REST", UInt64(5)), ("RETR", 5), ("RETR", 0)] {
            let scripted = try await offsetServer(data) { $0.hasPrefix(verb) ? reply + "\r\n" : nil }
            let (fs, pool) = try await fileSystem(scripted)
            await #expect(throws: RemoteError.serverRefused(action: .read, path: "/f", reply: String(reply.dropFirst(4)),
                                                            isTemporary: isTemporary)) {
                _ = try await fs.openRead("/f", from: offset)
            }
            await pool.close()
            await scripted.stop()
        }
        await data.stop()
    }

    /// A server may keep the position it accepted for the next transfer: that one goes over another connection.
    @Test func refusedRETRAfterRESTRetiresTheConnection() async throws {
        let data = try await ScriptedTCPServer.start(reply: "0123456789")
        let refuses = Mutex(true)
        let scripted = try await offsetServer(data) { line in
            guard line.hasPrefix("RETR") else { return nil }
            return refuses.withLock { first in
                defer { first = false }
                return first ? "550 Not now\r\n" : nil
            }
        }
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.serverRefused(action: .read, path: "/f", reply: "Not now")) {
            _ = try await fs.openRead("/f", from: 5)
        }
        #expect(await pool.leasedCount == 0)
        #expect(commands(scripted) == ["SIZE /f", "MDTM /f", "EPSV", "REST 5", "RETR /f"])
        #expect(try await readAll(fs, "/f") == Data("0123456789".utf8))
        #expect(scripted.received.filter { $0.hasPrefix("USER") }.count == 2)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    @Test func refusedAPPE() async throws {
        let data = try await ScriptedTCPServer.start(reply: "0123456789")
        let scripted = try await offsetServer(data) { $0.hasPrefix("APPE") ? "550 No appending\r\n" : nil }
        let (fs, pool) = try await fileSystem(scripted)
        await #expect(throws: RemoteError.serverRefused(action: .write, path: "/f", reply: "No appending")) {
            _ = try await fs.openWrite("/f", continuingAt: 10)
        }
        #expect(await pool.leasedCount == 0)
        #expect(try await readAll(fs, "/f") == Data("0123456789".utf8))
        #expect(scripted.received.filter { $0.hasPrefix("USER") }.count == 1)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    /// `APPE` would create a missing file and add to the end of a longer one: neither is asked for. Without `SIZE`
    /// nobody knows where it would go on.
    @Test func noAPPEUnlessTheSizeIsTheOffset() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 10 Nov 21 10:00 unsized\r\n")
        let scripted = try await offsetServer(data) { _ in nil }
        let (fs, pool) = try await fileSystem(scripted)
        for offset: UInt64 in [0, 9, 11] {
            await #expect(throws: RemoteError.unexpectedSize("/f")) { _ = try await fs.openWrite("/f", continuingAt: offset) }
        }
        await #expect(throws: RemoteError.notFound(path: "/none")) { _ = try await fs.openWrite("/none", continuingAt: 0) }
        await #expect(throws: RemoteError.serverRefused(action: .write, path: "/unsized", reply: "No such file")) {
            _ = try await fs.openWrite("/unsized", continuingAt: 10)
        }
        #expect(!scripted.received.contains { $0.hasPrefix("APPE") || $0.hasPrefix("STOR") })
        #expect(scripted.received.filter { $0.hasPrefix("USER") }.count == 1)
        await pool.close()
        await scripted.stop()
        await data.stop()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition not met in 5 s")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// `150`, then a data connection that never sends anything.
    @Test func dataConnectionStallTimesOut() async throws {
        let data = try await ScriptedTCPServer.start(greeting: "", respond: { _ in "" })
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("SIZE"): "213 100\r\n"
            case _ where line.hasPrefix("MDTM"): "213 20261121100000\r\n"
            case _ where line.hasPrefix("RETR"): "150 Here it comes\r\n"
            case "ABOR": "226 Aborted\r\n"
            default: "200 OK\r\n"
            }
        })
        let (fs, pool) = try await fileSystem(scripted)
        let reader = try await fs.openRead("/home/u/stalled.bin")
        #expect(reader.size == 100)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: RemoteError.timeout) { _ = try await reader.read(maxLength: 65536) }
        #expect(clock.now - start <= .seconds(31))
        await reader.close()
        await pool.close()
        await scripted.stop()
        await data.stop()
    }
}
