import Foundation
import HostdeckTestSupport
import Testing
@testable import HostdeckCore
@testable import HostdeckFTP

/// Folders are made alike over FTP and FTPS: vsftpd tells no exact dates and cannot set them, Pure-FTPd does both.
/// Works in folders of its own in /config/ftp/rw.
@Suite("Synchronizing over FTP (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
@MainActor struct FTPSyncTests {
    let stand = FTPStand()

    private func withFolder(_ server: StandServer, _ body: (FTPConnection, RemoteFileSystem, String, URL) async throws -> Void) async throws {
        let id = UUID().uuidString, temp = FileManager.default.temporaryDirectory.appending(path: "hostdeck-ftp-sync-\(id)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let certificates = CertificateTrustStore(file: temp.appending(path: "trusted_certificates.json"))
        let connection = try await FTPConnection.open(server: server.server(stand), password: stand.password,
                                                      certificates: certificates, decide: { _, _ in true })
        let base = "/config/ftp/rw/\(id)"
        let fs = try await connection.fileSystem()
        var failure: Error?
        do {
            try await fs.mkdir(base)
            try await body(connection, fs, base, temp)
        } catch {
            failure = error
        }
        try? await fs.delete(RemoteItem(path: base, name: id, kind: .directory))
        await connection.close()
        if let failure { throw failure }
    }

    @Test(arguments: StandServer.allCases) func bothWays(server: StandServer) async throws {
        try await withFolder(server) { connection, fs, base, temp in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            try await checkSync(manager, fs, dir: base, temp: temp)
        }
    }

    @Test(arguments: StandServer.allCases) func stoppedInTheMiddleOfAFile(server: StandServer) async throws {
        try await withFolder(server) { connection, fs, base, temp in
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                          local: RealLocalFileSystem())
            try await checkStoppedSync(manager, fs, dir: base, temp: temp, setsDates: server == .pureFTPd)
        }
    }

    @Test(arguments: StandServer.allCases) func whatIsMissing(server: StandServer) async throws {
        try await withFolder(server) { _, fs, base, _ in
            try await fs.mkdir("\(base)/sub")
            for name in ["file", ".seen"] {
                let writer = try await fs.openWrite("\(base)/\(name)", mode: .createNew, permissions: nil)
                try await writer.close()
            }
            for (name, expected) in [("nothing", true), ("sub/nothing", true), ("no/folder", true), (".nothing", true),
                                     ("file", false), ("FILE", false), ("sub", false), (".seen", false), ("sub/.hidden", false)] {
                #expect(try await fs.isMissing("\(base)/\(name)", parent: nil) == expected, "\(name)")
            }
        }
    }
}
