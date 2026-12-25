import Foundation
import HostdeckCore
import HostdeckTestSupport
import Testing
@testable import HostdeckFTP

/// Transfers over FTPS (vsftpd) and FTP (Pure-FTPd) whose connection to the stand is lost on the way and comes back.
@Suite("Interrupted transfers over FTP (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
@MainActor struct FTPResumeTests {
    private func run(_ kind: StandServer, _ body: (ResumeStand) async throws -> Void) async throws {
        let stand = FTPStand()
        let direct = kind.server(stand)
        // The ports for data that the stand's servers are set up with.
        let dataPorts = kind == .vsftpd ? 21100...21109 : 21110...21119
        try await ResumeStand.run(
            ports: [direct.port] + dataPorts,
            server: { relay in
                var server = direct
                server.port = relay.port(for: direct.port)
                return server
            },
            password: stand.password, parent: "/config/ftp/rw",
            connect: { relay, temp in
                let certificates = CertificateTrustStore(file: temp.appending(path: "trusted_certificates.json"))
                return StandFactory { server, credentials, _ throws(RemoteError) in
                    let connection = try await FTPConnection.open(
                        server: server, password: credentials.password ?? "", certificates: certificates,
                        decide: { _, _ in true }, dataPort: { relay.port(for: $0) })
                    return (connection, { () async throws(RemoteError) in try await connection.keepAlive(timeout: .seconds(2)) })
                }
            }, body)
    }

    private nonisolated static let bigFiles = ResumeStand.Direction.allCases.flatMap { direction in
        TCPRelay.Outage.allCases.map { (direction, $0) }
    }

    @Test(arguments: StandServer.allCases, bigFiles)
    func aBigFileGoesOn(server: StandServer, how: (ResumeStand.Direction, TCPRelay.Outage)) async throws {
        try await run(server) { try await $0.bigFile(how.0, how.1) }
    }

    @Test(arguments: StandServer.allCases, ResumeStand.Direction.allCases)
    func finishedFilesOfAFolderStay(server: StandServer, direction: ResumeStand.Direction) async throws {
        try await run(server) { try await $0.folder(direction) }
    }

    @Test(arguments: StandServer.allCases) func aFileChangedByOthersStays(server: StandServer) async throws {
        try await run(server) { try await $0.changedByOthers() }
    }

    @Test(arguments: StandServer.allCases) func cancelledWhileWaiting(server: StandServer) async throws {
        try await run(server) { try await $0.cancelledWhileWaiting() }
    }
}

/// Only the TLS connection for the data is reset, without the `close_notify` that ends it properly (vsftpd).
@Suite("FTPS data connection reset (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(1)))
struct FTPSDataResetTests {
    @Test func aResetDownloadIsNotComplete() async throws {
        let stand = FTPStand(), dataPorts = 21100...21109
        let relay = try await TCPRelay.start(to: Array(dataPorts))
        let folder = FileManager.default.temporaryDirectory.appending(path: "hostdeck-ftps-reset-\(UUID().uuidString)")
        let connection = try await FTPConnection.open(
            server: StandServer.vsftpd.server(stand), password: stand.password,
            certificates: CertificateTrustStore(file: folder.appending(path: "trusted_certificates.json")),
            decide: { _, _ in true }, dataPort: { relay.port(for: $0) })
        let reader = try await connection.transferFileSystem().openRead("/config/fixtures/media/random-8m.bin")
        #expect(reader.size == 8_388_608)
        #expect(try await !reader.read(maxLength: 65_536).isEmpty)
        relay.reset(dataPorts)
        await #expect(throws: RemoteError.connectionLost) { () async throws in
            while try await !reader.read(maxLength: 65_536).isEmpty {}
        }
        await reader.close()
        let listed = try await connection.fileSystem().list("/config/fixtures/media")
        #expect(listed.contains { $0.name == "random-8m.bin" })
        await connection.close()
        await relay.stop()
        try? FileManager.default.removeItem(at: folder)
    }
}
