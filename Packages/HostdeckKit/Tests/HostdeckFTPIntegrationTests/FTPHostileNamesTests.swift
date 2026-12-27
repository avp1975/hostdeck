import Foundation
import Synchronization
import Testing
@testable import HostdeckCore
@testable import HostdeckFTP

/// A server whose listing has paths for names: they are no entries of the folder, neither for a download nor for a delete.
@Suite("FTP listings with paths for names (scripted server)", .english, .timeLimit(.minutes(1)))
@MainActor struct FTPHostileNamesTests {
    private static let paths = ["../evil.txt", "../../evil", "sub/../evil", "/dst/evil"]

    private func with(_ body: (StoringFTPServer, FTPConnection) async throws -> Void) async throws {
        var files = ["/src/site/good.txt": Data("good".utf8), "/src/site/sub/fine.txt": Data("fine".utf8)]
        for path in Self.paths { files["/src/site/" + path] = Data("evil".utf8) }
        let server = try StoringFTPServer(
            files: files, folders: ["/src", "/src/site", "/src/site/sub", "/src/site/..", "/dst"], cuts: [],
            listings: ["/src/site": Self.paths.map { "type=file;size=4; " + $0 }
                + ["type=file;size=4; good.txt", "type=dir; ../../dst", "type=dir; ..", "type=dir; sub/"]])
        let connection = try await FTPConnection.open(
            server: Server(proto: .ftp, host: "127.0.0.1", port: server.port, user: "u"), password: "p",
            certificates: CertificateTrustStore(file: URL(filePath: "/dev/null/none.json")), decide: { _, _ in true })
        var failure: Error?
        do { try await body(server, connection) } catch { failure = error }
        await connection.close()
        server.stop()
        if let failure { throw failure }
    }

    @Test func aDownloadedFolderHasOnlyItsOwnFiles() async throws {
        let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? FileManager.default.temporaryDirectory
        let base = temp.appending(path: "hostdeck-ftp-names-\(UUID().uuidString)", directoryHint: .isDirectory)
        let chosen = base.appending(path: "outer/inner/chosen", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await with { _, connection in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            let job = manager.download([RemoteItem(path: "/src/site", name: "site", kind: .directory)], to: chosen)
            await job.waitUntilDone()
            #expect(job.state == .finished)
            #expect(job.failures.isEmpty)
            let there = Set(try FileManager.default.subpathsOfDirectory(atPath: base.path))
            #expect(there == ["outer", "outer/inner", "outer/inner/chosen", "outer/inner/chosen/site", "outer/inner/chosen/site/good.txt",
                              "outer/inner/chosen/site/sub", "outer/inner/chosen/site/sub/fine.txt"])
        }
    }

    /// `sub/` is the folder `sub` of the Mac. In `site` there may be more than is known, so nothing is deleted there.
    @Test(arguments: [SyncDirection.toMac, .toServer]) func aSynchronizationDeletesNothingThere(direction: SyncDirection) async throws {
        let mac = FileManager.default.temporaryDirectory.appending(path: "hostdeck-ftp-names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mac) }
        for path in ["site/good.txt", "site/sub/fine.txt", "site/extra", "site/sub/extra", "gone"] {
            let url = mac.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(String(url.lastPathComponent.prefix(4)).utf8).write(to: url)
        }
        try await with { server, connection in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            let comparison = try await manager.compare(mac: mac, server: "/src", direction: direction, skip: SkipRules("")) { _ in }
            #expect(comparison.unchanged == 2)
            #expect(comparison.unreadable.map(\.name) == ["site"])
            #expect(!comparison.entries.contains { $0.action == .delete && $0.relative.count > 1 })
            #expect(comparison.entries.allSatisfy { ($0.relative + $0.destination).allSatisfy(RemotePath.isEntryName) })
            let trashed = Mutex<[String]>([])
            let job = manager.synchronize(comparison, chosen: Set(comparison.entries.map(\.id)), mac: mac, server: "/src") { url in
                trashed.withLock { $0.append(url.lastPathComponent) }
            }
            await job.waitUntilDone()
            #expect(!server.received.contains { $0.hasPrefix("DELE") || $0.hasPrefix("RMD") || $0.contains("evil") })
            #expect(trashed.withLock { $0 } == (direction == .toMac ? ["gone"] : []))
        }
    }

    @Test func aDeletedFolderTakesNothingElseWithIt() async throws {
        try await with { server, connection in
            // The server knows no `RMD`; what counts is what it was asked to delete before.
            try? await connection.fileSystem().delete(RemoteItem(path: "/src/site", name: "site", kind: .directory))
            let deletions = server.received.filter { $0.hasPrefix("DELE ") || $0.hasPrefix("RMD ") }
            #expect(!deletions.isEmpty)
            // The listing calls it "sub/"; the command has the path without that slash.
            #expect(server.received.contains("MLSD /src/site/sub"))
            #expect(Set(deletions).isSubset(of: ["DELE /src/site/good.txt", "DELE /src/site/sub/fine.txt", "RMD /src/site/sub", "RMD /src/site"]))
        }
    }
}
