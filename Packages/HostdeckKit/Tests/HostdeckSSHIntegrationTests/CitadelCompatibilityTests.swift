import Citadel
import Crypto
import Foundation
import NIO
import NIOSSH
import Testing

extension Stand {
    func connect(_ auth: SSHAuthenticationMethod, group: MultiThreadedEventLoopGroup = .singleton) async throws -> SSHClient {
        try await SSHClient.connect(
            host: host, port: port,
            authenticationMethod: auth,
            hostKeyValidator: .acceptAnything(),  // allowed in integration tests only
            reconnect: .never,
            group: group
        )
    }
}

@Suite("Citadel compatibility", .english, .enabled(if: itEnabled), .serialized)
struct CitadelCompatibilityTests {
    let stand = Stand()

    @Test func passwordLogin() async throws {
        let client = try await stand.connect(.passwordBased(username: stand.user, password: stand.password))
        try await client.close()
    }

    @Test func ed25519Login() async throws {
        let key = try Curve25519.Signing.PrivateKey(sshEd25519: stand.keyData(stand.keyPath))
        let client = try await stand.connect(.ed25519(username: stand.user, privateKey: key))
        try await client.close()
    }

    /// GATE FAILURE (Citadel 0.12.1): RSA keys sign only with legacy `ssh-rsa` (SHA-1); the stand,
    /// like current OpenSSH, accepts only `rsa-sha2-256/512`, so auth fails with
    /// `allAuthenticationOptionsFailed`. Recorded as a known issue so the suite stays green;
    /// when Citadel gains rsa-sha2 signing this will report an unexpected pass - remove the wrapper then.
    ///
    /// Citadel leaves the connection open when the login fails, and gives nothing to close it by. sshd
    /// counts that against this Mac's address and soon refuses it. So the connection has threads of its
    /// own: their end closes it.
    @Test func rsaLogin() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        await withKnownIssue("Citadel signs RSA only with ssh-rsa (SHA-1); server requires rsa-sha2-*") {
            let key = try Insecure.RSA.PrivateKey(sshRsa: stand.keyData(stand.rsaKeyPath))
            let client = try await stand.connect(.rsa(username: stand.user, privateKey: key), group: group)
            try await client.close()
        }
        try await group.shutdownGracefully()
    }

    @Test func encryptedEd25519Login() async throws {
        let key = try Curve25519.Signing.PrivateKey(
            sshEd25519: stand.keyData(stand.encKeyPath),
            decryptionKey: Data("pass phrase".utf8))
        let client = try await stand.connect(.ed25519(username: stand.user, privateKey: key))
        try await client.close()
    }

    @Test func sftpListAndRoundTrip() async throws {
        let client = try await stand.connect(.passwordBased(username: stand.user, password: stand.password))
        let sftp = try await client.openSFTP()
        let names = try await sftp.listDirectory(atPath: "/config/fixtures")
            .flatMap { $0.components.map(\.filename) }
        #expect(names.contains("my file.txt"))
        #expect(names.contains("\u{41E}\u{442}\u{447}\u{451}\u{442}.txt"))

        let payload = Data("\u{43F}\u{440}\u{438}\u{432}\u{435}\u{442}".utf8)
        let path = "/config/rw/hostdeck-rt.txt"
        let file = try await sftp.openFile(filePath: path, flags: [.write, .create, .truncate])
        try await file.write(ByteBuffer(data: payload))
        try await file.close()

        let back = try await sftp.openFile(filePath: path, flags: .read)
        let buf = try await back.readAll()
        try await back.close()
        #expect(Data(buf.readableBytesView) == payload)

        try await sftp.close()
        try await client.close()
    }

    @Test func ptyOnSameClient() async throws {
        let client = try await stand.connect(.passwordBased(username: stand.user, password: stand.password))
        let sftp = try await client.openSFTP()  // stays open while the PTY runs
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm-256color",
            terminalCharacterWidth: 80, terminalRowHeight: 24,
            terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:]))

        let box = UncheckedBox(client)  // SSHClient is not Sendable; test-only hop into a child task
        let found = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await box.value.withPTY(request) { inbound, outbound in
                    try await outbound.write(ByteBuffer(string: "echo HOSTDECK_$((40+2))\n"))
                    var seen = ""
                    for try await chunk in inbound {
                        switch chunk {
                        case .stdout(let b), .stderr(let b): seen += String(buffer: b)
                        }
                        // The echoed command line contains "HOSTDECK_$((", so match the result alone.
                        if seen.contains("HOSTDECK_42") { return }
                    }
                }
                return true
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                return false
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
        #expect(found, "HOSTDECK_42 not seen within 5 s")
        try await sftp.close()
        try await client.close()
    }
}
