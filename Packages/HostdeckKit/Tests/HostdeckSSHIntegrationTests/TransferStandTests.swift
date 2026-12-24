import Foundation
import HostdeckCore
import HostdeckTestSupport
import Testing
@testable import HostdeckSSH

/// `TransferManager` against the stand, with the real local disk (a temporary folder) and a
/// scratch folder /config/rw/hostdeck-<UUID>.
@Suite("TransferManager on stand", .english, .enabled(if: itEnabled), .serialized)
@MainActor final class TransferStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func waitDone(_ job: TransferJob, seconds: Double = 60) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while job.isActive {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// Off the main actor: making megabytes in a debug build would stall the other main-actor tests.
    private nonisolated static func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var words = (0..<(count + 7) / 8).map { _ in generator.next() }
        return words.withUnsafeMutableBytes { Data($0.prefix(count)) }
    }

    @Test func uploadAndDownloadFolderOnStand() async throws {
        let connection = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        let base = "/config/rw/hostdeck-\(UUID().uuidString)"
        let temp = FileManager.default.temporaryDirectory.appending(path: "hostdeck-it-transfer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        var failure: Error?
        do {
            try await roundTrip(connection, base: base, temp: temp)
        } catch {
            failure = error
        }
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(base))")
        await connection.close()
        if let failure { throw failure }
    }

    /// A file with a composed name, downloaded (the Mac's URL of it is decomposed) and uploaded
    /// again: one file.
    @Test func downloadedFileGoesBackToItsName() async throws {
        let connection = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        let base = "/config/rw/hostdeck-\(UUID().uuidString)"
        let temp = FileManager.default.temporaryDirectory.appending(path: "hostdeck-it-names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        var failure: Error?
        do {
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            let fs = try await connection.transferFileSystem()
            try await fs.mkdir(base)
            try await checkRoundTripOfComposedNames(fs, dir: base, temp: temp)
        } catch {
            failure = error
        }
        _ = try? await connection.client.executeCommand("rm -rf -- \(RemotePath.shellQuote(base))")
        await connection.close()
        if let failure { throw failure }
    }

    private func roundTrip(_ connection: SSHConnection, base: String, temp: URL) async throws {
        let fs = try await connection.transferFileSystem()
        try await fs.mkdir(base)

        // Local tree: a Cyrillic-named folder with a text file, sub/big.bin (3 MB) and an empty file
        let folderName = "\u{41F}\u{430}\u{43F}\u{43A}\u{430} \u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}"
        let upRoot = temp.appending(path: "up")
        let tree = upRoot.appending(path: folderName)
        let sub = tree.appending(path: "sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let text = Data("\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}, \u{43C}\u{438}\u{440}\n".utf8)
        let big = await Task.detached { Self.randomData(3_000_000) }.value
        try text.write(to: tree.appending(path: "\u{442}\u{435}\u{43A}\u{441}\u{442}.txt"))
        try big.write(to: sub.appending(path: "big.bin"))
        try Data().write(to: sub.appending(path: "\u{43F}\u{443}\u{441}\u{442}\u{43E}.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o664],
                                              ofItemAtPath: tree.appending(path: "\u{442}\u{435}\u{43A}\u{441}\u{442}.txt").path(percentEncoded: false))

        let manager = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in
            try await connection.transferFileSystem()
        }, local: RealLocalFileSystem())

        let up = manager.upload([tree], to: base)
        #expect(await waitDone(up))
        #expect(up.state == .finished)
        #expect(up.failures.isEmpty, "\(up.failures)")
        #expect(up.fileCount == 3)
        #expect(up.doneBytes == up.totalBytes)
        #expect(up.totalBytes == UInt64(text.count + big.count))
        let remoteFolder = RemotePath.join(base, folderName)
        let listed = try await fs.list(remoteFolder)
        #expect(listed.map(\.name).sorted() == ["sub", "\u{442}\u{435}\u{43A}\u{441}\u{442}.txt"])
        #expect(listed.first { $0.name == "\u{442}\u{435}\u{43A}\u{441}\u{442}.txt" }?.permissions == Permissions(mode: 0o664))  // umask 022 would give 0644
        #expect(try await fs.list(RemotePath.join(remoteFolder, "sub")).map(\.name).sorted() == ["big.bin", "\u{43F}\u{443}\u{441}\u{442}\u{43E}.txt"])

        // Download the uploaded folder into another local folder.
        let downRoot = temp.appending(path: "down")
        try FileManager.default.createDirectory(at: downRoot, withIntermediateDirectories: true)
        let items = try await fs.list(base)
        let down = manager.download(items, to: downRoot)
        #expect(down.title == "Downloading “\(folderName)”")
        #expect(await waitDone(down))
        #expect(down.state == .finished)
        #expect(down.failures.isEmpty, "\(down.failures)")
        #expect(down.doneBytes == down.totalBytes)
        let downTree = downRoot.appending(path: folderName)
        #expect(try Data(contentsOf: downTree.appending(path: "\u{442}\u{435}\u{43A}\u{441}\u{442}.txt")) == text)
        #expect(try Data(contentsOf: downTree.appending(path: "sub/big.bin")) == big)
        #expect(try Data(contentsOf: downTree.appending(path: "sub/\u{43F}\u{443}\u{441}\u{442}\u{43E}.txt")) == Data())
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: downRoot.path(percentEncoded: false))
            .filter { $0.hasSuffix(".hostdeck-download") }
        #expect(leftovers.isEmpty)
        // The modification time is the server's.
        let remoteBig = try await fs.stat(RemotePath.join(remoteFolder, "sub/big.bin"))
        let localBig = try RealLocalFileSystem().attributes(downTree.appending(path: "sub/big.bin"))
        if let remoteDate = remoteBig.modified, let localDate = localBig.modified {
            #expect(abs(remoteDate.timeIntervalSince(localDate)) < 1)
        } else {
            Issue.record("no modification dates")
        }

        // Upload again: every file is a conflict; «Keep Both» for all → numbered copies.
        var questions = 0
        manager.askConflict = { _ in
            questions += 1
            return (.keepBoth, true)
        }
        let again = manager.upload([tree], to: base)
        #expect(await waitDone(again))
        #expect(again.state == .finished)
        #expect(questions == 1)
        #expect(try await fs.list(remoteFolder).map(\.name).sorted() == ["sub", "\u{442}\u{435}\u{43A}\u{441}\u{442} 2.txt", "\u{442}\u{435}\u{43A}\u{441}\u{442}.txt"])
        #expect(try await fs.list(RemotePath.join(remoteFolder, "sub")).map(\.name).sorted()
                == ["big 2.bin", "big.bin", "\u{43F}\u{443}\u{441}\u{442}\u{43E} 2.txt", "\u{43F}\u{443}\u{441}\u{442}\u{43E}.txt"])
    }
}
