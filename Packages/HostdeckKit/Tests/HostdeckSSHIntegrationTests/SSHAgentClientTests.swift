import Crypto
import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// The agent client against a real `ssh-agent` started per test; needs no stand.
@Suite("SSHAgentClient", .english, .serialized)
final class SSHAgentClientTests {
    let agent: TestAgent
    var dir: URL { agent.dir }

    init() throws {
        agent = try TestAgent()
    }

    private func run(_ tool: String, _ args: [String], socket: String? = nil) throws -> String {
        try TestAgent.run(tool, args, socket: socket)
    }

    @discardableResult
    private func startAgent(in folder: URL? = nil) throws -> String {
        try agent.start(in: folder)
    }

    /// Generates a key, adds it to the agent and returns its public-key file path.
    private func addKey(_ name: String, _ args: [String], comment: String, socket: String) throws -> String {
        try agent.addNewKey(name, args, comment: comment, socket: socket)
    }

    @Test func listsIdentities() throws {
        let socket = try startAgent()
        let edPub = try addKey("ed", ["-t", "ed25519"], comment: "test@hostdeck", socket: socket)
        let rsaPub = try addKey("rsa", ["-t", "rsa", "-b", "2048"], comment: "rsa-key", socket: socket)
        let keys = try SSHAgentClient(socketPath: socket).identities()
        #expect(keys.count == 2)
        let ed = try #require(keys.first { $0.type == "ssh-ed25519" })
        let rsa = try #require(keys.first { $0.type == "ssh-rsa" })
        #expect(ed.comment == "test@hostdeck")
        #expect(ed.displayName == "test@hostdeck (ED25519)")
        #expect(rsa.comment == "rsa-key")
        #expect(rsa.displayName == "rsa-key (RSA)")
        for (key, pub) in [(ed, edPub), (rsa, rsaPub)] {
            let line = try run("/usr/bin/ssh-keygen", ["-lf", pub, "-E", "sha256"])
            let field = line.split(separator: " ").map(String.init)[1]
            #expect(key.fingerprint == field)
        }
    }

    @Test func emptyAgent() throws {
        let socket = try startAgent()
        #expect(try SSHAgentClient(socketPath: socket).identities().isEmpty)
    }

    @Test func missingSocket() {
        let path = dir.appendingPathComponent("none.sock").path
        #expect(throws: RemoteError.agentUnavailable(path: path)) {
            try SSHAgentClient(socketPath: path).identities()
        }
    }

    @Test func overlongSocketPathIsUnavailable() {
        let path = "/tmp/" + String(repeating: "a", count: 200) + ".sock"
        #expect(throws: RemoteError.agentUnavailable(path: path)) {
            try SSHAgentClient(socketPath: path).identities()
        }
    }

    @Test func socketPathWithSpace() throws {
        // Short enough for sun_path, with a space like "Group Containers".
        let socket = try startAgent(in: dir.appendingPathComponent("Group Containers"))
        _ = try addKey("ed", ["-t", "ed25519"], comment: "c", socket: socket)
        #expect(try SSHAgentClient(socketPath: socket).identities().count == 1)
    }

    @Test func signsWithEd25519() throws {
        let socket = try startAgent()
        _ = try addKey("ed", ["-t", "ed25519"], comment: "c", socket: socket)
        let client = SSHAgentClient(socketPath: socket)
        let key = try #require(client.identities().first)
        let message = Array("hostdeck".utf8)
        let blob = try client.sign(message, key: key, flags: 0, timeout: .seconds(10))
        var reader = Reader(blob)
        #expect(try reader.string() == Array("ssh-ed25519".utf8))
        let signature = try reader.string()
        // The key blob: string "ssh-ed25519", string public key.
        var keyReader = Reader(Array(key.blob))
        _ = try keyReader.string()
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyReader.string())
        #expect(publicKey.isValidSignature(signature, for: message))
    }

    @Test func signsRSAWithSHA256() throws {
        let socket = try startAgent()
        _ = try addKey("rsa", ["-t", "rsa", "-b", "2048"], comment: "c", socket: socket)
        let client = SSHAgentClient(socketPath: socket)
        let key = try #require(client.identities().first)
        let blob = try client.sign(Array("x".utf8), key: key, flags: 2, timeout: .seconds(10))
        var reader = Reader(blob)
        #expect(try reader.string() == Array("rsa-sha2-256".utf8))
    }

    @Test func signingWithAForeignKeyIsRefused() throws {
        let socket = try startAgent()
        _ = try addKey("ed", ["-t", "ed25519"], comment: "c", socket: socket)
        let client = SSHAgentClient(socketPath: socket)
        let key = try #require(client.identities().first)
        let foreign = SSHAgentKey(blob: key.blob.dropLast() + [0], comment: "x")
        #expect(throws: RemoteError.agentSignRefused) {
            try client.sign([1], key: foreign, flags: 0, timeout: .seconds(10))
        }
    }

    /// Minimal SSH wire reader for the assertions.
    private struct Reader {
        let bytes: [UInt8]
        var offset = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        mutating func string() throws -> [UInt8] {
            let length = try #require(bytes.count >= offset + 4 ? bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) } : nil)
            offset += 4
            try #require(bytes.count >= offset + length)
            defer { offset += length }
            return Array(bytes[offset..<offset + length])
        }
    }
}
