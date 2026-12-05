import Foundation
import HostdeckCore
import Testing
@testable import HostdeckFTP

@Suite(.english) struct FTPConnectionFactoryTests {
    /// FTP has no jump servers: refused before anything is sent (port 1 would fail otherwise).
    @Test func jumpServersRefused() async {
        let store = CertificateTrustStore(file: FileManager.default.temporaryDirectory
            .appending(path: "hostdeck-ftp-factory-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "trusted_certificates.json"))
        let factory = FTPConnectionFactory(certificates: store, decideCertificate: { _, _ in true })
        let server = Server(name: "files", proto: .ftp, host: "127.0.0.1", port: 1, user: "u")
        let jump = ConnectionHop(server: Server(host: "bastion.example", user: "u"), credentials: Credentials(password: "p"),
                                 decide: { _, _ in true })
        let knownHosts = KnownHostsStore(appFile: URL(filePath: "/dev/null/known_hosts"),
                                         userFile: URL(filePath: "/dev/null/user_known_hosts"))
        await #expect(throws: RemoteError.other("FTP connections cannot go through a jump server.")) {
            try await factory.connect(server, credentials: Credentials(password: "p"), via: [jump],
                                      knownHosts: knownHosts, decide: { _, _ in false })
        }
    }
}
