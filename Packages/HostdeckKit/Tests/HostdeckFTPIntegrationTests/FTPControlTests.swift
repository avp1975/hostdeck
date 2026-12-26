import Foundation
import HostdeckCore
import HostdeckTestSupport
import Synchronization
import Testing
@testable import HostdeckFTP

/// A trust store in a fresh temporary folder.
private func temporaryTrustStore() -> CertificateTrustStore {
    CertificateTrustStore(file: FileManager.default.temporaryDirectory
        .appending(path: "hostdeck-ftp-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        .appending(path: "trusted_certificates.json"))
}

private let trustAll: CertificateDecision = { _, _ in true }

/// Reads a data channel to its end.
private func readAll(_ channel: FTPDataChannel) async throws -> Data {
    var all = Data()
    while true {
        let chunk = try await channel.read(maxLength: 65536)
        if chunk.isEmpty { return all }
        all.append(chunk)
    }
}

private func lines(_ data: Data) -> [Data] {
    data.split(separator: 0x0A).map { Data($0) }
}

/// `FTPControl` against the FTP stand (vsftpd 2121 with required TLS session reuse, Pure-FTPd 2122).
@Suite("FTP control connection on stand", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(2)))
struct FTPControlTests {
    let stand = FTPStand()

    private func server(_ proto: ServerProtocol, port: Int? = nil, encoding: NameEncoding? = nil) -> Server {
        Server(proto: proto, host: stand.host, port: port ?? stand.vsftpdPort, user: stand.user, nameEncoding: encoding)
    }

    private func open(_ server: Server, password: String? = nil, certificates: CertificateTrustStore = temporaryTrustStore(),
                      decide: @escaping CertificateDecision = trustAll) async throws -> FTPControl {
        try await FTPControl.open(server: server, password: password ?? stand.password,
                                  certificates: certificates, decide: decide)
    }

    @Test func ftpLoginAndHome() async throws {
        let control = try await open(server(.ftp))
        #expect(await control.home == "/config")
        #expect(await control.features.mlsd == false)
        await control.close()
    }

    @Test func ftpsAsksAboutCertificateOnce() async throws {
        let store = temporaryTrustStore()
        let asked = Mutex<[CertificateCheck]>([])
        let decide: CertificateDecision = { check, _ in
            asked.withLock { $0.append(check) }
            return true
        }
        let first = try await open(server(.ftps), certificates: store, decide: decide)
        await first.close()
        let checks = asked.withLock { $0 }
        try #require(checks.count == 1)
        guard case let .unknown(problems) = checks[0] else {
            Issue.record("expected .unknown, got \(checks[0])")
            return
        }
        #expect(problems.contains(.selfSigned))

        let second = try await open(server(.ftps), certificates: store, decide: decide)
        #expect(await second.home == "/config")
        await second.close()
        #expect(asked.withLock { $0.count } == 1)
    }

    @Test func declinedCertificateFails() async throws {
        let file = FileManager.default.temporaryDirectory
            .appending(path: "hostdeck-ftp-tests-\(UUID().uuidString)/trusted_certificates.json")
        let store = CertificateTrustStore(file: file)
        await #expect(throws: RemoteError.certificateRejected) {
            _ = try await open(server(.ftps), certificates: store, decide: { _, _ in false })
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func wrongPasswordIsAuthFailed() async throws {
        await #expect(throws: RemoteError.authFailed) {
            _ = try await open(server(.ftp), password: "wrong")
        }
    }

    /// The SSH stand's banner is not an FTP greeting: reported at once, not after a timeout.
    @Test func notFTPPortIsReported() async throws {
        let sshPort = Int(itEnv["HOSTDECK_IT_PORT"] ?? "2222") ?? 2222
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: RemoteError.notFTP) {
            _ = try await open(server(.ftp, port: sshPort))
        }
        #expect(clock.now - start < .seconds(5))
    }

    /// Plain and FTPS (vsftpd refuses a data channel that does not resume the control session),
    /// EPSV and then PASV, whose container address is replaced by the stand host.
    @Test(arguments: [ServerProtocol.ftp, .ftps])
    func listOverDataChannel(proto: ServerProtocol) async throws {
        let control = try await open(server(proto))
        for forcePASV in [false, true] {
            if forcePASV { await control.forcePASV() }
            let channel = try await control.openData("LIST", "-a /config/fixtures")
            let text = String(decoding: try await readAll(channel), as: UTF8.self)
            let reply = try await channel.finish()
            #expect(reply.code == 226)
            #expect(text.contains(".hidden"))
            #expect(text.contains("my file.txt"))
            #expect(channel.host == "127.0.0.1")
        }
        await control.close()
    }

    @Test func pureFTPdFeatures() async throws {
        let control = try await open(server(.ftps, port: stand.pureFTPdPort))
        let features = await control.features
        #expect(features.mlsd && features.utf8)
        let channel = try await control.openData("MLSD", "/config/fixtures")
        let text = String(decoding: try await readAll(channel), as: UTF8.self)
        #expect(try await channel.finish().code == 226)
        #expect(text.contains("my file.txt"))
        await control.close()
    }

    /// vsftpd announces UTF8 but serves the cp1251 bytes as they are on disk.
    @Test func cp1251NamesDecode() async throws {
        let control = try await open(server(.ftp, encoding: .auto))
        let channel = try await control.openData("LIST", "/config/ftp/cp1251")
        let listing = lines(try await readAll(channel))
        #expect(try await channel.finish().code == 226)
        await control.settleCodec(sample: listing)
        let items = FTPListing.parseLIST(listing, folder: "/config/ftp/cp1251", codec: control.codec, now: Date()).items
        #expect(items.map(\.name) == ["\u{41E}\u{442}\u{447}\u{451}\u{442}.txt"])
        let size = try await control.command("SIZE", "/config/ftp/cp1251/\u{41E}\u{442}\u{447}\u{451}\u{442}.txt")
        #expect(size.code == 213)
        #expect(size.text == "2")
        await control.close()
    }

    @Test func refusedDownloadIsServerRefused() async throws {
        let control = try await open(server(.ftps))
        await #expect(throws: RemoteError.serverRefused(action: .read, path: "/config/missing.txt",
                                                        reply: "Failed to open file.")) {
            _ = try await control.openData("RETR", "/config/missing.txt")
        }
        try await control.noop()
        await control.close()
    }

    /// Pure-FTPd reads `ABOR` during a transfer together with whatever follows it on the control connection and
    /// drops the rest: the marker command must go only after `ABOR` was answered, or the abort waits out the timeout.
    @Test(arguments: [false, true])
    func abortMidTransferIsQuickOnPureFTPd(upload: Bool) async throws {
        let control = try await open(server(.ftp, port: stand.pureFTPdPort))
        let path = "/config/ftp/rw/abort-\(UUID().uuidString).bin"
        let channel = upload ? try await control.openData("STOR", path)
            : try await control.openData("RETR", "/config/fixtures/media/random-8m.bin")
        if upload {
            try await channel.write(Data(count: 4 * 1024 * 1024))
        } else {
            #expect(try await channel.read(maxLength: 65536).isEmpty == false)
        }
        let clock = ContinuousClock()
        let start = clock.now
        await channel.abort()
        #expect(clock.now - start < .seconds(3))
        #expect(try await control.command("PWD").code == 257)
        _ = try? await control.command("DELE", path)
        await control.close()
    }

    @Test func abortedDownloadLeavesControlUsable() async throws {
        let control = try await open(server(.ftps))
        let channel = try await control.openData("RETR", "/config/fixtures/media/random-8m.bin")
        #expect(try await channel.read(maxLength: 65536).isEmpty == false)
        await channel.abort()
        #expect(try await control.command("PWD").code == 257)
        // The next transfer works.
        let next = try await control.openData("RETR", "/config/fixtures/media/random-8m.sha256")
        #expect(try await readAll(next).count > 64)
        #expect(try await next.finish().code == 226)
        await control.close()
    }
}

/// `FTPControl` against scripted servers (no stand).
@Suite("FTP control connection (scripted server)", .english, .timeLimit(.minutes(1)))
struct FTPControlScriptedTests {
    /// Login and setup replies; other lines go to `rest`.
    private static func script(_ rest: @escaping @Sendable (String) -> String?) -> @Sendable (String) -> String? {
        { line in
            switch line {
            case _ where line.hasPrefix("USER "): "331 Password\r\n"
            case _ where line.hasPrefix("PASS "): "230 Logged in\r\n"
            case "FEAT": "211-Features:\r\n EPSV\r\n PASV\r\n211 End\r\n"
            case "TYPE I": "200 Binary\r\n"
            case "PWD": "257 \"/home/a \"\"q\"\"\" is the current directory\r\n"
            default: rest(line)
            }
        }
    }

    private func open(_ scripted: ScriptedTCPServer, proto: ServerProtocol = .ftp,
                      timeout: Duration = .seconds(15)) async throws -> FTPControl {
        try await FTPControl.open(server: Server(proto: proto, host: "127.0.0.1", port: scripted.port, user: "u"),
                                  password: "p", certificates: temporaryTrustStore(), decide: trustAll,
                                  timeout: timeout)
    }

    @Test func ftpsOnPlainOnlyServerIsRefused() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Plain only\r\n",
                                                         respond: Self.script { _ in "500 Unknown command\r\n" })
        await #expect(throws: RemoteError.ftpsNotSupported) {
            _ = try await open(scripted, proto: .ftps)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(scripted.received.first == "AUTH TLS")
        #expect(!scripted.received.contains { $0.hasPrefix("USER") || $0.hasPrefix("PASS") })
        await scripted.stop()
    }

    @Test func pasvFallback() async throws {
        let data = try await ScriptedTCPServer.start(reply: "-rw-r--r-- 1 u u 2 Nov 21 10:00 a.txt\r\n")
        let (p1, p2) = (data.port / 256, data.port % 256)
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "500 EPSV not understood\r\n"
            case "PASV": "227 Entering Passive Mode (10,0,0,1,\(p1),\(p2))\r\n"
            case _ where line.hasPrefix("LIST"): "150 Here it comes\r\n226 Done\r\n"
            default: "500 ?\r\n"
            }
        })
        let control = try await open(scripted)
        for _ in 0..<2 {
            let channel = try await control.openData("LIST", "/x")
            #expect(channel.host == "127.0.0.1")
            #expect(String(decoding: try await readAll(channel), as: UTF8.self).contains("a.txt"))
            #expect(try await channel.finish().code == 226)
        }
        // EPSV is not asked again once refused.
        #expect(scripted.received.filter { $0 == "EPSV" }.count == 1)
        #expect(scripted.received.filter { $0 == "PASV" }.count == 2)
        await control.close()
        await scripted.stop()
        await data.stop()
    }

    @Test func homeQuotesAreUnescaped() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { _ in "200 OK\r\n" })
        let control = try await open(scripted)
        #expect(await control.home == "/home/a \"q\"")
        await control.close()
        await scripted.stop()
    }

    @Test func tooManyConnectionsAtGreeting() async throws {
        let scripted = try await ScriptedTCPServer.start(
            reply: "421 There are too many connections from your internet address.\r\n")
        await #expect(throws: RemoteError.tooManyConnections) {
            _ = try await open(scripted)
        }
        await scripted.stop()
    }

    /// Some servers refuse the extra connection at login, with `530` and words saying so.
    @Test func tooManyConnectionsAtLogin() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n") { line in
            line.hasPrefix("USER") ? "331 Password\r\n" : "530 Sorry, too many connections from your IP\r\n"
        }
        await #expect(throws: RemoteError.tooManyConnections) {
            _ = try await open(scripted)
        }
        await scripted.stop()
    }

    /// Servers that take logins only over TLS refuse plain FTP in their own words: vsftpd and ProFTPD at `USER`,
    /// Pure-FTPd with `421` (at the greeting or at `USER`). Not a wrong password, not too many connections.
    @Test(arguments: [
        ("220 Hi\r\n", "530 Non-anonymous sessions must use encryption.\r\n"),
        ("220 Hi\r\n", "550 SSL/TLS required on the control channel\r\n"),
        ("220 Hi\r\n", "421 Sorry, cleartext sessions and weak ciphers are not accepted on this server.\r\n"),
        ("421 Sorry, cleartext sessions and weak ciphers are not accepted on this server.\r\n", "500 ?\r\n"),
    ])
    func tlsRequiredIsSaid(greeting: String, userReply: String) async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: greeting) { line in
            line.hasPrefix("USER") ? userReply : "500 ?\r\n"
        }
        await #expect(throws: RemoteError.tlsRequired) {
            _ = try await open(scripted)
        }
        #expect(!scripted.received.contains { $0.hasPrefix("PASS") })
        await scripted.stop()
    }

    /// `421` that does not say "too many" is the server's refusal in its own words.
    @Test(arguments: [
        ("421 Service not available, closing control connection.\r\n", "500 ?\r\n"),
        ("220 Hi\r\n", "421 Service not available, closing control connection.\r\n"),
    ])
    func otherRefusalAtGreetingOrLoginIsNotTooManyConnections(greeting: String, userReply: String) async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: greeting) { line in
            line.hasPrefix("USER") ? userReply : "500 ?\r\n"
        }
        await #expect(throws: RemoteError.other("The server refused: Service not available, closing control connection.")) {
            _ = try await open(scripted)
        }
        await scripted.stop()
    }

    @Test(arguments: [
        "421 Too many connections (5) from this IP\r\n",
        "421 There are too many connected users, please try later.\r\n",
        "421 Sorry, the maximum number of clients (3) from your host are already connected.\r\n",
        "421 10 users (the maximum) are already logged in, sorry\r\n",
        "421 I can't accept more than 3 connections as the same user\r\n",
    ])
    func tooManyConnectionsWordings(greeting: String) async throws {
        let scripted = try await ScriptedTCPServer.start(reply: greeting)
        await #expect(throws: RemoteError.tooManyConnections) {
            _ = try await open(scripted)
        }
        await scripted.stop()
    }

    @Test func serverDropIsConnectionLostOnce() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            line == "NOOP" ? nil : "200 OK\r\n"
        })
        let control = try await open(scripted)
        let closes = Mutex(0)
        await control.setOnClose { closes.withLock { $0 += 1 } }
        await #expect(throws: RemoteError.connectionLost) { try await control.noop() }
        await #expect(throws: RemoteError.connectionLost) { _ = try await control.command("PWD") }
        #expect(closes.withLock { $0 } == 1)
        await control.close()
        await scripted.stop()
    }

    @Test func unansweredCommandTimesOut() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            line == "NOOP" ? "" : "200 OK\r\n"
        })
        let control = try await open(scripted, timeout: .seconds(1))
        let closes = Mutex(0)
        await control.setOnClose { closes.withLock { $0 += 1 } }
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: RemoteError.timeout) { try await control.noop() }
        #expect(clock.now - start < .seconds(3))
        #expect(closes.withLock { $0 } == 0)
        await control.close()
        await scripted.stop()
    }

    /// CR/LF would end the command early and smuggle in another one.
    @Test func lineBreakInArgumentIsRefused() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { _ in "250 OK\r\n" })
        let control = try await open(scripted)
        await #expect(throws: RemoteError.self) { _ = try await control.command("DELE", "a\r\nRMD /b") }
        #expect(try await control.command("CWD", "/x").code == 250)
        #expect(!scripted.received.contains { $0.hasPrefix("RMD") || $0.hasPrefix("DELE") })
        await control.close()
        await scripted.stop()
    }

    /// A transfer holds the connection's turn: `close()` must not slip `QUIT` (and a second reader) in.
    @Test func closeDuringOpenDataChannel() async throws {
        let data = try await ScriptedTCPServer.start(reply: "")
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("RETR"): "150 Here it comes\r\n"
            case "QUIT": "221 Bye\r\n"
            default: "200 OK\r\n"
            }
        })
        let control = try await open(scripted)
        let channel = try await control.openData("RETR", "/big.bin")
        let clock = ContinuousClock()
        let start = clock.now
        await control.close()
        #expect(clock.now - start < .seconds(3))
        await #expect(throws: RemoteError.connectionLost) { _ = try await channel.finish() }
        #expect(!scripted.received.contains("QUIT"))
        await scripted.stop()
        await data.stop()
    }

    /// `close()` also closes the open data connection: a download in progress stops at once instead of running on
    /// (or, with a silent server, waiting out the stall timeout).
    @Test func closeStopsOpenDataChannel() async throws {
        let data = try await ScriptedTCPServer.start(greeting: "", respond: { _ in "" })
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("RETR"): "150 Here it comes\r\n"
            default: "200 OK\r\n"
            }
        })
        let control = try await open(scripted)
        let channel = try await control.openData("RETR", "/big.bin")
        let reading = Task { try await channel.read(maxLength: 65536) }
        try await Task.sleep(for: .milliseconds(100))
        let clock = ContinuousClock()
        let start = clock.now
        await control.close()
        // The read ends (with an error, or as if the data had ended); either way the transfer is not complete.
        let ended = try? await reading.value
        #expect(clock.now - start < .seconds(3))
        #expect(ended?.isEmpty ?? true)
        await #expect(throws: RemoteError.connectionLost) { _ = try await channel.finish() }
        await scripted.stop()
        await data.stop()
    }

    /// The reply to a command that timed out comes late, just before the next command's own.
    @Test func lateReplyIsNotTakenAsNextAnswer() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "NOOP": ""
            case "CWD /x": "200 late\r\n250 CWD ok\r\n"
            default: "200 OK\r\n"
            }
        })
        let control = try await open(scripted, timeout: .seconds(1))
        await #expect(throws: RemoteError.timeout) { try await control.noop() }
        let reply = try await control.command("CWD", "/x")
        #expect(reply.code == 250)
        #expect(reply.text == "CWD ok")
        await control.close()
        await scripted.stop()
    }

    /// Some servers answer a listing of an empty folder with `226` at once, without a `150` or data.
    @Test func emptyListingWithoutDataIsSuccess() async throws {
        let data = try await ScriptedTCPServer.start(reply: "")
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n", respond: Self.script { line in
            switch line {
            case "EPSV": "229 Entering Extended Passive Mode (|||\(data.port)|)\r\n"
            case _ where line.hasPrefix("LIST"): "226 No files\r\n"
            case _ where line.hasPrefix("RETR"): "120 Wait a minute\r\n"
            default: "250 OK\r\n"
            }
        })
        let control = try await open(scripted)
        let channel = try await control.openData("LIST", "/empty")
        #expect(try await channel.read(maxLength: 100).isEmpty)
        #expect(try await channel.finish().code == 226)
        // Only 125/150 open a transfer.
        await #expect(throws: RemoteError.self) { _ = try await control.openData("RETR", "/a") }
        #expect(try await control.command("CWD", "/x").code == 250)
        await control.close()
        await scripted.stop()
        await data.stop()
    }

    /// `421` during login (after `USER`/`PASS`) is the server going away, not a refusal of the step.
    @Test func connectionLostDuringLogin() async throws {
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n") { line in
            switch line {
            case _ where line.hasPrefix("USER"): "331 Password\r\n"
            case _ where line.hasPrefix("PASS"): "230 OK\r\n"
            case "TYPE I": "421 Service not available, closing control connection\r\n"
            default: "500 ?\r\n"
            }
        }
        await #expect(throws: RemoteError.connectionLost) { _ = try await open(scripted) }
        await scripted.stop()
    }
}
