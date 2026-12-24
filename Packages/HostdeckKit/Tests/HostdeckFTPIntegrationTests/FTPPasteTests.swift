import Foundation
import Testing
@testable import HostdeckCore
@testable import HostdeckFTP

/// `TransferManager.paste` against both FTP servers: moves are renames, copies go through this Mac.
/// Works in /config/ftp/rw and, for another disk, in the container's /dev/shm.
@Suite("Paste over FTP (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
@MainActor struct FTPPasteTests {
    let stand = FTPStand()

    private func withPlace(_ server: StandServer,
                           _ body: (TransferManager, RemoteFileSystem, String, String) async throws -> Void) async throws {
        let certificates = CertificateTrustStore(file: FileManager.default.temporaryDirectory
            .appending(path: "hostdeck-ftp-paste-\(UUID().uuidString)/trusted_certificates.json"))
        let connection = try await FTPConnection.open(server: server.server(stand), password: stand.password,
                                                      certificates: certificates, decide: { _, _ in true })
        let fs = try await connection.fileSystem()
        let id = UUID().uuidString
        let base = "/config/ftp/rw/\(id)", other = "/dev/shm/\(id)"
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                      local: RealLocalFileSystem())
        var failure: Error?
        do {
            for folder in [base, base + "/src", base + "/dst", other] { try await fs.mkdir(folder) }
            try await body(manager, fs, base, other)
        } catch {
            failure = error
        }
        for folder in [base, other] {
            try? await fs.delete(RemoteItem(path: folder, name: id, kind: .directory))
        }
        await connection.close()
        if let failure { throw failure }
    }

    private func write(_ fs: RemoteFileSystem, _ path: String, _ data: Data, mode: UInt16 = 0o644) async throws {
        let writer = try await fs.openWrite(path, mode: .createNew, permissions: Permissions(mode: mode))
        try await writer.write(data)
        try await writer.close()
    }

    private func read(_ fs: RemoteFileSystem, _ path: String) async throws -> Data {
        let reader = try await fs.openRead(path)
        var data = Data()
        while case let block = try await reader.read(maxLength: 1 << 18), !block.isEmpty { data.append(block) }
        await reader.close()
        return data
    }

    private func names(_ fs: RemoteFileSystem, _ folder: String) async throws -> [String] {
        try await fs.list(folder).map(\.name).sorted()
    }

    private func done(_ job: TransferJob) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(60)
        while job.isActive {
            if ContinuousClock.now >= deadline {
                job.cancel()
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static let data: Data = {
        var data = Data(count: 1_500_000)
        data.withUnsafeMutableBytes { if let base = $0.baseAddress { arc4random_buf(base, $0.count) } }
        return data
    }()

    @Test(arguments: StandServer.allCases) func copiesAndMoves(server: StandServer) async throws {
        try await withPlace(server) { manager, fs, base, other in
            let source = base + "/src", target = base + "/dst"
            try await fs.mkdir(source + "/site")
            try await fs.mkdir(source + "/site/in")
            try await write(fs, source + "/site/big", Self.data, mode: 0o600)
            try await write(fs, source + "/site/in/a b.txt", Data("a".utf8))
            try await dockerAsync("exec", "-u", "tester", "hostdeck-it-sshd", "ln", "-s", source + "/site/in", base + "/way")
            let site = try #require(try await fs.list(source).first)

            let copy = manager.paste([site], to: target, move: false, via: nil)
            #expect(await done(copy))
            #expect(copy.state == .finished && copy.failures.isEmpty && copy.goesThroughMac, "\(copy.failures)")
            #expect(copy.doneBytes == 1_500_001 && copy.totalBytes == 1_500_001)
            #expect(try await names(fs, target) == ["site"])
            #expect(try await read(fs, target + "/site/big") == Self.data)
            #expect(try await read(fs, target + "/site/in/a b.txt") == Data("a".utf8))
            #expect(try await fs.list(target + "/site").first { $0.name == "big" }?.permissions == Permissions(mode: 0o600))

            for folder in [source + "/site/in", base + "/way"] {
                let inside = manager.paste([site], to: folder, move: true, via: nil)
                #expect(await done(inside))
                #expect(inside.errors.map(\.message) == ["A folder cannot be pasted into itself."], "\(folder)")
            }

            // Taken: asked about, and a file is replaced.
            var asked: [ConflictQuestion] = []
            manager.askConflict = { question in
                asked.append(question)
                return (question.canReplace ? .replace : .keepBoth, false)
            }
            try await write(fs, source + "/f", Data("new".utf8))
            try await write(fs, target + "/f", Data("old".utf8))
            let move = manager.paste(try await fs.list(source), to: target, move: true, via: nil)
            #expect(await done(move))
            #expect(move.failures.isEmpty && !move.goesThroughMac, "\(move.failures)")
            #expect(asked.map(\.name).sorted() == ["f", "site"])
            #expect(try await names(fs, source).isEmpty)
            #expect(try await names(fs, target) == ["f", "site", "site 2"])
            #expect(try await read(fs, target + "/f") == Data("new".utf8))

            // To another disk: copied, then deleted.
            let across = manager.paste(try await fs.list(target).filter { $0.name != "site 2" }, to: other, move: true, via: nil)
            #expect(await done(across))
            #expect(across.failures.isEmpty && across.goesThroughMac, "\(across.failures)")
            #expect(try await names(fs, other) == ["f", "site"])
            #expect(try await read(fs, other + "/site/big") == Self.data)
            #expect(try await names(fs, target) == ["site 2"])
        }
    }

    @Test(arguments: StandServer.allCases) func linksStay(server: StandServer) async throws {
        try await withPlace(server) { manager, fs, base, other in
            let source = base + "/src"
            try await fs.mkdir(source + "/site")
            try await write(fs, source + "/site/a", Data("a".utf8))
            try await dockerAsync("exec", "-u", "tester", "hostdeck-it-sshd", "ln", "-s", "a", source + "/site/link")
            let job = manager.paste(try await fs.list(source), to: other, move: true, via: nil)
            #expect(await done(job))
            #expect(job.errors.map(\.name) == ["site/link", "site"], "\(job.failures)")
            #expect(try await names(fs, other + "/site") == ["a"])
            #expect(try await names(fs, source + "/site") == ["a", "link"])
        }
    }

    /// Every file needs both of the transfer connections: several jobs take turns.
    @Test(arguments: StandServer.allCases) func jobsAtOnce(server: StandServer) async throws {
        try await withPlace(server) { manager, fs, base, _ in
            for folder in ["one", "two", "three"] {
                try await fs.mkdir("\(base)/src/\(folder)")
                for name in 0..<4 { try await write(fs, "\(base)/src/\(folder)/\(name)", Data(repeating: 7, count: 100_000)) }
            }
            let jobs = try await fs.list(base + "/src").map { manager.paste([$0], to: base + "/dst", move: false, via: nil) }
            for job in jobs {
                #expect(await done(job))
                #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
            }
            #expect(try await names(fs, base + "/dst") == ["one", "three", "two"])
            for folder in ["one", "two", "three"] {
                #expect(try await fs.list("\(base)/dst/\(folder)").allSatisfy { $0.size == 100_000 })
            }
        }
    }
}
