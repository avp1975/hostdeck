import CryptoKit
import Foundation
import HostdeckCore
import HostdeckTestSupport
import Testing
@testable import HostdeckFTP

/// The byte transport against the FTP stand: plain FTP, `AUTH TLS` on the open connection and
/// data channels that resume the control connection's TLS session (vsftpd `require_ssl_reuse`).
@Suite("FTP transport on stand", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(1)))
struct FTPTransportTests {
    let stand = FTPStand()

    private func connect(port: Int) async throws -> (any FTPByteStream, ReplyReader) {
        let stream = try await FTPTransport.connect(host: stand.host, port: port, timeout: .seconds(10))
        return (stream, ReplyReader(stream))
    }

    private struct Listing {
        var controlPeer: TLSPeer
        var dataPeer: TLSPeer?
        var dataError: (any Error)?
        var text: String
        /// The reply after `150`: `226`, or `522` when the server refused the data channel's TLS.
        var final: Reply
    }

    /// `AUTH TLS` → TLS → login → `PBSZ 0`/`PROT P` → `PASV` → data connection to the stand host
    /// (not the container address in the reply) → `LIST` → TLS on the data channel.
    private func ftpsList(port: Int, path: String, resumeSession: Bool) async throws -> Listing {
        let (stream, control) = try await connect(port: port)
        try #require(try await control.reply().code == 220)
        try #require(try await control.command("AUTH TLS").code == 234)
        let controlPeer = try await stream.startTLS(serverName: stand.host, resuming: nil)
        #expect(try await control.command("USER \(stand.user)").code == 331)
        #expect(try await control.command("PASS \(stand.password)").code == 230)
        #expect(try await control.command("PBSZ 0").code == 200)
        #expect(try await control.command("PROT P").code == 200)
        let pasv = try await control.command("PASV")
        try #require(pasv.code == 227)

        let data = try await FTPTransport.connect(host: stand.host, port: try pasvPort(pasv), timeout: .seconds(10))
        // The servers accept the data connection, and start its TLS, only once the command is in.
        try await control.send("LIST \(path)")
        var listing = Listing(controlPeer: controlPeer, text: "", final: Reply(code: 0, text: ""))
        do {
            listing.dataPeer = try await data.startTLS(serverName: stand.host, resuming: resumeSession ? stream : nil)
            listing.text = String(decoding: try await readAll(data), as: UTF8.self)
        } catch {
            listing.dataError = error
        }
        await data.close()
        var reply = try await control.reply()
        if reply.code == 150 || reply.code == 125 { reply = try await control.reply() }
        listing.final = reply
        _ = try? await control.command("QUIT")
        await stream.close()
        return listing
    }

    @Test func plainFTPLogin() async throws {
        let (stream, control) = try await connect(port: stand.vsftpdPort)
        try #require(try await control.reply().code == 220)
        #expect(try await control.command("USER \(stand.user)").code == 331)
        #expect(try await control.command("PASS \(stand.password)").code == 230)
        _ = try? await control.command("QUIT")
        await stream.close()
    }

    @Test func ftpsDataChannelReusesSession() async throws {
        let listing = try await ftpsList(port: stand.vsftpdPort, path: "/config/fixtures", resumeSession: true)
        #expect(listing.dataError == nil)
        #expect(listing.text.contains("my file.txt"))
        #expect(listing.final.code == 226)
        #expect(listing.controlPeer.resumedSession == false)
        #expect(listing.dataPeer?.resumedSession == true)
        #expect(listing.dataPeer?.certificate == listing.controlPeer.certificate)
    }

    @Test func standRequiresSessionReuse() async throws {
        let listing = try await ftpsList(port: stand.vsftpdPort, path: "/config/fixtures", resumeSession: false)
        #expect(listing.final.code == 522)
        #expect(listing.dataPeer?.resumedSession != true)
        #expect(!listing.text.contains("my file.txt"))
    }

    @Test func selfSignedCertificateIsReported() async throws {
        let (stream, control) = try await connect(port: stand.vsftpdPort)
        try #require(try await control.reply().code == 220)
        try #require(try await control.command("AUTH TLS").code == 234)
        let peer = try await stream.startTLS(serverName: stand.host, resuming: nil)
        #expect(try await stream.receive(maxLength: 0).isEmpty)
        await stream.close()

        #expect(peer.systemTrusted == false)
        #expect(peer.problems.contains(.selfSigned))
        #expect(peer.problems.contains(.hostnameMismatch(names: ["hostdeck-it-ftpd"])))
        #expect(!peer.problems.contains(.untrustedIssuer))
        #expect(peer.certificate.subject == "hostdeck-it-ftpd")
        #expect(peer.certificate.issuer == "hostdeck-it-ftpd")
        #expect(peer.certificate.dnsNames == ["hostdeck-it-ftpd"])
        #expect(peer.certificate.notBefore < Date() && Date() < peer.certificate.notAfter)
        let expected = SHA256.hash(data: try stand.certificateDER())
            .map { String(format: "%02X", $0) }.joined(separator: ":")
        #expect(peer.certificate.sha256 == expected)
    }

    /// Many TLS records each way: 8 MiB down (`RETR`), the same bytes up (`STOR`, ended by
    /// close_notify + FIN).
    @Test func ftpsLargeFileBothWays() async throws {
        let (stream, control) = try await connect(port: stand.vsftpdPort)
        try #require(try await control.reply().code == 220)
        try #require(try await control.command("AUTH TLS").code == 234)
        _ = try await stream.startTLS(serverName: stand.host, resuming: nil)
        #expect(try await control.command("USER \(stand.user)").code == 331)
        #expect(try await control.command("PASS \(stand.password)").code == 230)
        #expect(try await control.command("PBSZ 0").code == 200)
        #expect(try await control.command("PROT P").code == 200)
        #expect(try await control.command("TYPE I").code == 200)

        func dataChannel(_ command: String) async throws -> any FTPByteStream {
            let pasv = try await control.command("PASV")
            try #require(pasv.code == 227)
            let data = try await FTPTransport.connect(host: stand.host, port: try pasvPort(pasv), timeout: .seconds(10))
            try await control.send(command)
            _ = try await data.startTLS(serverName: stand.host, resuming: stream)
            #expect(try await control.reply().code == 150)
            return data
        }

        let download = try await dataChannel("RETR /config/fixtures/media/random-8m.bin")
        let bytes = try await readAll(download)
        await download.close()
        #expect(try await control.reply().code == 226)
        let sums = try await dataChannel("RETR /config/fixtures/media/random-8m.sha256")
        let expected = String(decoding: try await readAll(sums), as: UTF8.self).prefix(64)
        await sums.close()
        #expect(try await control.reply().code == 226)
        #expect(bytes.count == 8_388_608)
        #expect(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == expected)

        let upload = try await dataChannel("STOR /config/ftp/rw/transport-upload.bin")
        for offset in stride(from: 0, to: bytes.count, by: 1 << 20) {
            try await upload.send(bytes.subdata(in: offset..<min(offset + (1 << 20), bytes.count)))
        }
        await upload.close()
        #expect(try await control.reply().code == 226)
        #expect(try await control.command("SIZE /config/ftp/rw/transport-upload.bin").text == "213 8388608")
        #expect(try await control.command("DELE /config/ftp/rw/transport-upload.bin").code == 250)
        _ = try? await control.command("QUIT")
        await stream.close()
    }

    @Test func pureFTPdAlsoWorks() async throws {
        let listing = try await ftpsList(port: stand.pureFTPdPort, path: "/config/fixtures", resumeSession: true)
        #expect(listing.dataError == nil)
        #expect(listing.text.contains("my file.txt"))
        #expect(listing.final.code == 226)
        #expect(listing.dataPeer?.resumedSession == true)
    }
}

/// Connection errors and misuse without the stand.
@Suite("FTP transport errors (no stand)", .english, .timeLimit(.minutes(1)))
struct FTPTransportErrorTests {
    @Test func zeroLengthReceiveIsEmpty() async throws {
        let server = try await ScriptedTCPServer.start(greeting: "220 hi\r\n") { _ in "" }
        let stream = try await FTPTransport.connect(host: "127.0.0.1", port: server.port, timeout: .seconds(5))
        #expect(try await stream.receive(maxLength: 0).isEmpty)
        #expect(try await stream.receive(maxLength: 100) == Data("220 hi\r\n".utf8))
        await stream.close()
        await server.stop()
    }

    /// A data channel must resume the control session; a stream without TLS has none to give.
    @Test func resumingAStreamWithoutTLSThrows() async throws {
        let server = try await ScriptedTCPServer.start(greeting: "220 hi\r\n") { _ in "" }
        let plain = try await FTPTransport.connect(host: "127.0.0.1", port: server.port, timeout: .seconds(5))
        let data = try await FTPTransport.connect(host: "127.0.0.1", port: server.port, timeout: .seconds(5))
        await #expect(throws: RemoteError.self) {
            _ = try await data.startTLS(serverName: "127.0.0.1", resuming: plain)
        }
        await plain.close()
        await data.close()
        await server.stop()
    }

    @Test func closedPortIsHostUnreachable() async throws {
        // Bind and release a port so that, most likely, nothing listens on it.
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(socket, $0, length)
                _ = getsockname(socket, $0, &length)
            }
        }
        close(socket)
        let port = Int(UInt16(bigEndian: address.sin_port))

        await #expect(throws: RemoteError.hostUnreachable("127.0.0.1")) {
            _ = try await FTPTransport.connect(host: "127.0.0.1", port: port, timeout: .seconds(5))
        }
    }
}
