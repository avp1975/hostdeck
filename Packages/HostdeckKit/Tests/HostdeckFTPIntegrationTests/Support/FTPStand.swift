import Foundation
import HostdeckCore
@testable import HostdeckFTP

/// Shared environment for the FTP stand tests (stand from `scripts/it-up.sh`).
let itEnv = ProcessInfo.processInfo.environment
let itEnabled = itEnv["HOSTDECK_IT"] == "1"

/// Repo root, resolved from this file's location
/// (Tests/HostdeckFTPIntegrationTests/Support/ -> Packages/HostdeckKit -> repo).
let repoRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func resolvePath(_ p: String) -> URL {
    p.hasPrefix("/") ? URL(fileURLWithPath: p) : repoRoot.appendingPathComponent(p)
}

/// `hostdeck-it-ftpd` (vsftpd, TLS session reuse required) and `hostdeck-it-pureftpd`.
struct FTPStand {
    let host = itEnv["HOSTDECK_IT_HOST"] ?? "127.0.0.1"
    let vsftpdPort = Int(itEnv["HOSTDECK_IT_FTP_PORT"] ?? "2121") ?? 2121
    let pureFTPdPort = Int(itEnv["HOSTDECK_IT_PUREFTP_PORT"] ?? "2122") ?? 2122
    let user = itEnv["HOSTDECK_IT_USER"] ?? "tester"
    let password = itEnv["HOSTDECK_IT_PASSWORD"] ?? "secret"
    let certificatePath = itEnv["HOSTDECK_IT_FTP_CERT"] ?? "docker/ftpd/certs/stand.pem"

    /// DER bytes of the stand certificate (the first PEM block of the file).
    func certificateDER() throws -> Data {
        let pem = try String(contentsOf: resolvePath(certificatePath), encoding: .utf8)
        let body = pem.components(separatedBy: "-----BEGIN CERTIFICATE-----")[1]
            .components(separatedBy: "-----END CERTIFICATE-----")[0]
        guard let der = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else {
            throw StandError("bad PEM in \(certificatePath)")
        }
        return der
    }
}

struct StandError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Reply {
    let code: Int
    let text: String
}

/// Minimal FTP reply reader over an `FTPByteStream` (multi-line replies `123-…` / `123 …`).
final class ReplyReader: @unchecked Sendable {
    let stream: any FTPByteStream
    private var buffer = Data()

    init(_ stream: any FTPByteStream) { self.stream = stream }

    func send(_ line: String) async throws {
        try await stream.send(Data((line + "\r\n").utf8))
    }

    func command(_ line: String) async throws -> Reply {
        try await send(line)
        return try await reply()
    }

    func reply() async throws -> Reply {
        var lines = [try await readLine()]
        let prefix = String(lines[0].prefix(3))
        guard let code = Int(prefix) else { throw StandError("not an FTP reply: \(lines[0])") }
        if lines[0].dropFirst(3).first == "-" {
            repeat { lines.append(try await readLine()) } while !lines.last!.hasPrefix(prefix + " ")
        }
        return Reply(code: code, text: lines.joined(separator: "\n"))
    }

    private func readLine() async throws -> String {
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                var line = buffer[buffer.startIndex..<end]
                if line.last == 0x0D { line = line.dropLast() }
                buffer = Data(buffer[(end + 1)...])
                return String(decoding: line, as: UTF8.self)
            }
            let chunk = try await stream.receive(maxLength: 4096)
            if chunk.isEmpty { throw StandError("control connection closed; got: \(String(decoding: buffer, as: UTF8.self))") }
            buffer.append(chunk)
        }
    }
}

/// Reads a stream to its end.
func readAll(_ stream: any FTPByteStream) async throws -> Data {
    var all = Data()
    while true {
        let chunk = try await stream.receive(maxLength: 65536)
        if chunk.isEmpty { return all }
        all.append(chunk)
    }
}

/// Port from `227 Entering Passive Mode (h1,h2,h3,h4,p1,p2)`.
func pasvPort(_ reply: Reply) throws -> Int {
    guard let open = reply.text.firstIndex(of: "("), let close = reply.text.firstIndex(of: ")") else {
        throw StandError("bad PASV reply: \(reply.text)")
    }
    let numbers = reply.text[reply.text.index(after: open)..<close].split(separator: ",").compactMap { Int($0) }
    guard numbers.count == 6 else { throw StandError("bad PASV reply: \(reply.text)") }
    return numbers[4] * 256 + numbers[5]
}
