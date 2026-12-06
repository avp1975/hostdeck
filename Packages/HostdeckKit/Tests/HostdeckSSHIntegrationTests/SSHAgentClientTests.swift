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

    // MARK: The key offered without a chosen one

    /// Without a chosen key, the first key of a type Hostdeck signs with: a DSA key or a
    /// certificate listed before it is passed over.
    @Test func firstUsableKeyIsOffered() throws {
        let socket = try startAgent()
        _ = try addKey("dsa", ["-t", "dsa"], comment: "old", socket: socket)
        let edPub = try addKey("ed", ["-t", "ed25519"], comment: "new", socket: socket)
        _ = try addKey("rsa", ["-t", "rsa", "-b", "2048"], comment: "rsa", socket: socket)
        let login = try AgentLogin(socketPath: socket, publicKey: nil)
        #expect(login.key.blob == (try TestAgent.publicKeyBlob(edPub)))
    }

    @Test func certificateIsPassedOver() throws {
        let socket = try startAgent()
        let ca = dir.appendingPathComponent("ca").path, signed = dir.appendingPathComponent("signed").path
        _ = try run("/usr/bin/ssh-keygen", ["-q", "-N", "", "-t", "ed25519", "-f", ca])
        _ = try run("/usr/bin/ssh-keygen", ["-q", "-N", "", "-t", "ed25519", "-f", signed])
        _ = try run("/usr/bin/ssh-keygen", ["-q", "-s", ca, "-I", "test", "-n", "u", signed + ".pub"])
        try agent.add(signed, socket: socket)  // the key and its certificate
        // Only the certificate stays: the plain key is removed through a copy of its public half.
        let plain = dir.appendingPathComponent("plain.pub").path
        try FileManager.default.copyItem(atPath: signed + ".pub", toPath: plain)
        _ = try run("/usr/bin/ssh-add", ["-d", plain], socket: socket)
        let edPub = try addKey("ed", ["-t", "ed25519"], comment: "new", socket: socket)
        let types = try SSHAgentClient(socketPath: socket).identities().map(\.type)
        try #require(types == ["ssh-ed25519-cert-v01@openssh.com", "ssh-ed25519"])
        let login = try AgentLogin(socketPath: socket, publicKey: nil)
        #expect(login.key.blob == (try TestAgent.publicKeyBlob(edPub)))
    }

    @Test func agentWithOnlyUnusableKeys() throws {
        let socket = try startAgent()
        _ = try addKey("dsa", ["-t", "dsa"], comment: "old", socket: socket)
        #expect(throws: RemoteError.agentHasNoUsableKeys) { try AgentLogin(socketPath: socket, publicKey: nil) }
        // A chosen key of an unsupported type is named, never replaced by another.
        let dsa = try #require(try SSHAgentClient(socketPath: socket).identities().first)
        #expect(throws: RemoteError.unsupportedKeyType("DSA")) {
            try AgentLogin(socketPath: socket, publicKey: dsa.blob)
        }
    }

    @Test func noSocketIsTheSystemAgent() {
        #expect(throws: RemoteError.agentUnavailable(path: "$SSH_AUTH_SOCK")) {
            try AgentLogin(socketPath: nil, publicKey: nil)
        }
    }

    /// A connection that fails after the agent was asked (nothing listens on the port) lets go
    /// of its own event loop.
    @Test func agentLoopReleasedAfterFailedConnect() async throws {
        let socket = try startAgent()
        _ = try addKey("ed", ["-t", "ed25519"], comment: "new", socket: socket)
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)  // a free port nobody listens on
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(listener, address, length) == 0 && getsockname(listener, address, &length) == 0
            }
        } ? Int(UInt16(bigEndian: address.sin_port)) : 0
        close(listener)
        try #require(port > 0)

        let server = Server(name: "x", host: "127.0.0.1", port: port, user: "u", auth: .agent(publicKey: nil))
        let knownHosts = KnownHostsStore(appFile: dir.appendingPathComponent("known_hosts"), userFile: nil)
        let watcher = LoopWatcher()
        await #expect(throws: RemoteError.self) {
            try await watcher.watch {
                try await SSHConnection.open(server: server, credentials: Credentials(agentSocketPath: socket),
                                             knownHosts: knownHosts, decide: { _, _ in true }, timeout: .seconds(5))
            }
        }
        #expect(watcher.made == 1)
        try await watcher.waitUntilReleased()
        #expect(watcher.alive == 0)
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
