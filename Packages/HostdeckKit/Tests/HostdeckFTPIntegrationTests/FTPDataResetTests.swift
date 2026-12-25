import Foundation
import HostdeckCore
import HostdeckTestSupport
import Synchronization
import Testing
@testable import HostdeckFTP

/// The connection for the data ends with a TCP reset while the one for the commands is in order: the server's final
/// reply, not the reset, says what happened (scripted server).
@Suite("FTP data connection reset (scripted server)", .english, .timeLimit(.minutes(1)))
struct FTPDataResetTests {
    private static let file = Data((0..<3000).map { UInt8(truncatingIfNeeded: $0) })
    private static let folder = "type=file;size=1; a.txt\r\ntype=file;size=1; b.txt\r\n"

    /// Runs `body` on a connection to a server that has `/f`, a file of 3000 bytes, and `/d`, a folder. The data
    /// connections go to `data` in turn, the last one again and again; `final`: the replies after `150` likewise.
    /// Fails if the connection for the commands was replaced, or reported as lost.
    private func with(
        data: [ScriptedTCPServer], final: [String], size: Bool = true, timeout: Duration = .seconds(15),
        _ body: (FTPConnection, ScriptedTCPServer) async throws -> Void
    ) async throws {
        let turn = Mutex((data: 0, final: 0))
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n") { line in
            switch line {
            case _ where line.hasPrefix("USER "): return "331 Password\r\n"
            case _ where line.hasPrefix("PASS "): return "230 Logged in\r\n"
            case "FEAT": return "211-Features:\r\n EPSV\r\n MLSD\r\n REST STREAM\r\n211 End\r\n"
            case "TYPE I", "NOOP": return "200 OK\r\n"
            case "PWD": return "257 \"/\" is the current directory\r\n"
            case "SIZE /f": return size ? "213 3000\r\n" : "550 No idea\r\n"
            case "CWD /d", "CWD /": return "250 OK\r\n"
            case _ where line.hasPrefix("REST "): return "350 Go on\r\n"
            case "ABOR": return "226 Nothing to abort\r\n"
            case "EPSV":
                let port = turn.withLock { turn in
                    defer { turn.data += 1 }
                    return data[min(turn.data, data.count - 1)].port
                }
                return "229 Entering Extended Passive Mode (|||\(port)|)\r\n"
            case _ where line.hasPrefix("RETR ") || line.hasPrefix("MLSD ") || line.hasPrefix("LIST"):
                let reply = turn.withLock { turn in
                    defer { turn.final += 1 }
                    return final[min(turn.final, final.count - 1)]
                }
                return "150 Here it comes\r\n" + (reply.isEmpty ? "" : reply + "\r\n")
            default: return "500 ?\r\n"
            }
        }
        // Never written: nothing here has a certificate.
        let certificates = CertificateTrustStore(file: FileManager.default.temporaryDirectory
            .appending(path: "hostdeck-ftp-reset-\(UUID().uuidString)/trusted_certificates.json"))
        let connection = try await FTPConnection.open(
            server: Server(proto: .ftp, host: "127.0.0.1", port: scripted.port, user: "u"), password: "p",
            certificates: certificates, decide: { _, _ in true }, timeout: timeout)
        let isLost = Mutex(false)
        connection.setOnDisconnect { isLost.withLock { $0 = true } }
        var failure: Error?
        do { try await body(connection, scripted) } catch { failure = error }
        #expect(!isLost.withLock { $0 })
        await connection.close()
        await scripted.stop()
        for server in data { await server.stop() }
        if let failure { throw failure }
    }

    // MARK: Files

    /// Reads `/f` and resets the data connection once `count` bytes have come; the result of the next read.
    private func download(_ count: Int, final: String, from offset: UInt64 = 0, size: Bool = true,
                          timeout: Duration = .seconds(15)) async throws -> Result<Data, RemoteError> {
        let part = Self.file.dropFirst(Int(offset)).prefix(count)
        let data = try await ScriptedTCPServer.start(held: Data(part))
        var result: Result<Data, RemoteError>?
        try await with(data: [data], final: [final], size: size, timeout: timeout) { connection, scripted in
            let fs = try await connection.transferFileSystem()
            let reader = try await fs.openRead("/f", from: offset)
            var got = Data()
            while got.count < count { got.append(try await reader.read(maxLength: 1000)) }
            #expect(got == Data(part))
            data.reset()
            do {
                result = .success(try await reader.read(maxLength: 1000))
            } catch {
                result = .failure(try #require(error as? RemoteError))
            }
            await reader.close()
            // A refusal, or the whole file, leaves the connection in step for the next command.
            guard result != .failure(.connectionLost) else { return }
            #expect(!scripted.received.contains("ABOR"))
            if size { #expect(try await fs.stat("/f").size == 3000) }
            #expect(scripted.received.filter { $0.hasPrefix("USER ") }.count == 2)
        }
        return try #require(result)
    }

    @Test(arguments: ["451 Disk read error", "550 No permission", "450 Busy"])
    func aRefusalIsSaidInTheServersWords(final: String) async throws {
        let result = try await download(1500, final: final)
        guard case .failure(.serverRefused(.read, "/f", let reply, _)) = result else {
            Issue.record("\(result)")
            return
        }
        #expect(reply == String(final.dropFirst(4)))
    }

    /// `426` and `425` only say that the connection failed.
    @Test(arguments: ["426 Connection closed; transfer aborted", "425 No data connection"])
    func aBrokenTransferIsTheFilesOwn(final: String) async throws {
        let error = RemoteError.dataConnectionFailed(reply: String(final.dropFirst(4)))
        #expect(try await download(1500, final: final) == .failure(error))
        #expect(try await download(3000, final: final) == .failure(error))
    }

    /// The server closes the connection for the commands as well.
    @Test func aServerThatLeaves() async throws {
        #expect(try await download(1500, final: "421 Timeout") == .failure(.connectionLost))
    }

    @Test func halfAFileIsNotComplete() async throws {
        #expect(try await download(1500, final: "226 Done") == .failure(.dataConnectionFailed(reply: nil)))
        #expect(try await download(1000, final: "226 Done", from: 1000) == .failure(.dataConnectionFailed(reply: nil)))
    }

    @Test(arguments: ["226 Done", "250 Done"]) func aWholeFileIsComplete(final: String) async throws {
        #expect(try await download(3000, final: final) == .success(Data()))
        #expect(try await download(2000, final: final, from: 1000) == .success(Data()))
    }

    /// Nothing says whether that is all of it.
    @Test func aFileOfUnknownSizeIsNotComplete() async throws {
        #expect(try await downloadOfUnknownSize() == .failure(.dataConnectionFailed(reply: nil)))
    }

    /// Without `SIZE` only the listing of its folder says that `/f` is a file; here it says nothing about the size.
    private func downloadOfUnknownSize() async throws -> Result<Data, RemoteError> {
        let listing = try await ScriptedTCPServer.start(reply: "type=file; f\r\n")
        let data = try await ScriptedTCPServer.start(held: Self.file)
        var result: Result<Data, RemoteError>?
        try await with(data: [listing, data], final: ["226 Done"], size: false) { connection, _ in
            let fs = try await connection.transferFileSystem()
            // `CWD /f` is refused (500), so `/f` is looked for in `/`.
            let reader = try await fs.openRead("/f")
            #expect(reader.size == nil)
            var got = Data()
            while got.count < 3000 { got.append(try await reader.read(maxLength: 1000)) }
            data.reset()
            do {
                result = .success(try await reader.read(maxLength: 1000))
            } catch {
                result = .failure(try #require(error as? RemoteError))
            }
            await reader.close()
        }
        return try #require(result)
    }

    /// The final reply never comes: the wait for it ends.
    @Test func noFinalReply() async throws {
        #expect(try await download(3000, final: "", timeout: .milliseconds(500)) == .failure(.connectionLost))
    }

    // MARK: Folders

    private func names(_ connection: FTPConnection) async throws -> [String] {
        try await connection.fileSystem().list("/d").map(\.name)
    }

    /// What came before the reset is not shown; the folder is asked for once more on the same connection. `final`
    /// empty: the first transfer gets no reply at all.
    @Test(arguments: ["226 Done", "426 Connection closed", ""])
    func aResetListingIsAskedForAgain(final: String) async throws {
        let cut = try await ScriptedTCPServer.start(reply: "type=file;size=1; a.txt\r\n", reset: true)
        let whole = try await ScriptedTCPServer.start(reply: Self.folder)
        try await with(data: [cut, whole], final: [final, "226 Done"],
                       timeout: final.isEmpty ? .milliseconds(500) : .seconds(15)) { connection, scripted in
            let listed = try await names(connection)
            #expect(listed == ["a.txt", "b.txt"])
            #expect(scripted.received.filter { $0 == "MLSD /d" }.count == 2)
            #expect(scripted.received.filter { $0.hasPrefix("USER ") }.count == 1)
        }
    }

    /// Two tries, then an error that is the folder's; the connection stays. A folder is not deleted by such a list.
    @Test func everyListingIsReset() async throws {
        let cut = try await ScriptedTCPServer.start(reply: Self.folder, reset: true)
        try await with(data: [cut], final: ["226 Done"]) { connection, scripted in
            let message = "The connection for the list of files was cut off, so the list may be incomplete."
            await #expect(throws: RemoteError.other(message)) { () async throws in _ = try await names(connection) }
            #expect(scripted.received.filter { $0 == "MLSD /d" }.count == 2)
            let fs = try await connection.fileSystem()
            await #expect(throws: RemoteError.other(message)) {
                try await fs.delete(RemoteItem(path: "/d", name: "d", kind: .directory))
            }
            #expect(!scripted.received.contains { $0.hasPrefix("DELE") || $0.hasPrefix("RMD") })
            try await connection.keepAlive()
            #expect(scripted.received.filter { $0.hasPrefix("USER ") }.count == 1)
        }
    }

    @Test(arguments: ["550 No permission", "451 Disk read error"])
    func aRefusedListingIsSaidInTheServersWords(final: String) async throws {
        let cut = try await ScriptedTCPServer.start(reply: "type=file;size=1; a.txt\r\n", reset: true)
        try await with(data: [cut], final: [final]) { connection, scripted in
            await #expect(throws: RemoteError.serverRefused(action: .list, path: "/d", reply: String(final.dropFirst(4)))) { () async throws in
                _ = try await names(connection)
            }
            #expect(scripted.received.filter { $0 == "MLSD /d" }.count == 1)
            try await connection.keepAlive()
            #expect(scripted.received.filter { $0.hasPrefix("USER ") }.count == 1)
        }
    }

    /// The connection for the commands is gone as well: that is the tab's.
    @Test func bothConnectionsAreLost() async throws {
        let cut = try await ScriptedTCPServer.start(reply: "type=file;size=1; a.txt\r\n", reset: true)
        let scripted = try await ScriptedTCPServer.start(greeting: "220 Hi\r\n") { line in
            switch line {
            case _ where line.hasPrefix("USER "): "331 Password\r\n"
            case _ where line.hasPrefix("PASS "): "230 Logged in\r\n"
            case "FEAT": "211-Features:\r\n EPSV\r\n MLSD\r\n211 End\r\n"
            case "TYPE I": "200 OK\r\n"
            case "PWD": "257 \"/\" is the current directory\r\n"
            case "EPSV": "229 Entering Extended Passive Mode (|||\(cut.port)|)\r\n"
            case "MLSD /d": "150 Here it comes\r\n421 Going down\r\n"
            default: nil
            }
        }
        let (fs, pool) = try await makeFileSystem(
            Server(proto: .ftp, host: "127.0.0.1", port: scripted.port, user: "u"), password: "p")
        await #expect(throws: RemoteError.connectionLost) { try await fs.list("/d") }
        await pool.close()
        await scripted.stop()
        await cut.stop()
    }
}
