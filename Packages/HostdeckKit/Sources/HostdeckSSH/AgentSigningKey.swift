import Foundation
import HostdeckCore
import NIOCore
import NIOSSH

// Signing in with a key held by an SSH agent.
//
// NIOSSH asks a private key for its signature synchronously, on the connection's event loop, so
// `AgentSigningKey` waits for the agent's answer right there. That is why a connection that signs
// in with the agent runs on its own event loop (`DedicatedEventLoop`): while the agent asks for
// Touch ID or a hardware key's touch, nothing else waits. The wait is bounded by
// `AgentLogin.signTimeout` and is not counted against the connect timeout.
//
// NIOSSH writes the algorithm name from the types' static prefixes, so each algorithm is a type
// (`AgentAlgorithm`). RSA is announced as `rsa-sha2-256` with a standard `ssh-rsa` blob, as for
// key files (`RSASHA256PublicKey`).

/// The agent key offered for one connection, looked up before any network activity.
struct AgentLogin {
    /// How long the agent may take to sign (the user confirming on their device).
    static let signTimeout: Duration = .seconds(120)

    /// Algorithms whose keys can be offered from an agent. Security-key (`sk-`) types are passed
    /// on as the agent signs them.
    private static let algorithms: [any AgentAlgorithm.Type] = [
        AgentEd25519.self, AgentRSASHA256.self, AgentECDSAP256.self, AgentECDSAP384.self, AgentECDSAP521.self,
        AgentSKEd25519.self, AgentSKECDSAP256.self,
    ]

    let agent: SSHAgentClient
    let key: SSHAgentKey
    private let algorithm: any AgentAlgorithm.Type
    private let publicKey: NIOSSHPublicKeyProtocol

    /// Asks the agent at `socketPath` for its keys and picks `publicKey` (a key blob), or the
    /// first key of a supported type when it is nil. Exactly one key is ever offered: never
    /// another one in its place.
    init(socketPath: String?, publicKey wanted: Data?) throws(RemoteError) {
        guard let socketPath, !socketPath.isEmpty else {
            throw .agentUnavailable(path: SSHAgentChoice.systemSocketName)
        }
        let agent = SSHAgentClient(socketPath: socketPath)
        let keys = try agent.identities()
        guard !keys.isEmpty else { throw .agentHasNoKeys }
        let key: SSHAgentKey
        if let wanted {
            guard let match = keys.first(where: { $0.blob == wanted }) else {
                throw .agentKeyMissing(name: SSHAgentKey(blob: wanted, comment: "").displayName)
            }
            key = match
        } else {
            // The first key Hostdeck can sign in with: certificates and DSA keys are passed over.
            guard let usable = keys.first(where: { key in Self.algorithms.contains { $0.keyType == key.type } }) else {
                throw .agentHasNoUsableKeys
            }
            key = usable
        }
        guard let algorithm = Self.algorithms.first(where: { $0.keyType == key.type }) else {
            throw .unsupportedKeyType(key.type == "ssh-dss" ? "DSA" : key.type)
        }
        do { publicKey = try algorithm.publicKey(blob: key.blob) } catch {
            throw .other(loc("The SSH agent listed a key that could not be read."))
        }
        self.agent = agent
        self.key = key
        self.algorithm = algorithm
    }

    /// `init` run on `eventLoop`, the connection's own loop: the agent is asked over a blocking
    /// socket, which must not hold up a thread of Swift's shared pool.
    static func lookUp(socketPath: String?, publicKey: Data?, on eventLoop: EventLoop) async throws(RemoteError) -> AgentLogin {
        let lookup = eventLoop.submit { () -> Result<UncheckedSendable<AgentLogin>, RemoteError> in
            do throws(RemoteError) {
                return .success(UncheckedSendable(try AgentLogin(socketPath: socketPath, publicKey: publicKey)))
            } catch {
                return .failure(error)
            }
        }
        let result: Result<UncheckedSendable<AgentLogin>, RemoteError>
        do {
            result = try await lookup.get()
        } catch {
            throw .other(loc("Could not connect to the server."))  // the loop is gone (never while it is held)
        }
        return try result.get().value
    }

    /// The key NIOSSH signs the login with; waiting for the agent pauses `attempt`'s clock.
    func privateKey(attempt: ConnectAttempt) -> NIOSSHPrivateKey {
        func make<Algorithm: AgentAlgorithm>(_: Algorithm.Type) -> NIOSSHPrivateKey {
            NIOSSHPrivateKey(custom: AgentSigningKey<Algorithm>(
                agent: agent, key: key, attempt: attempt, publicKey: publicKey))
        }
        return make(algorithm)
    }
}

/// One public-key algorithm of agent keys.
protocol AgentAlgorithm {
    /// The algorithm name in the login request and in the signature.
    static var name: String { get }
    /// The type at the start of the key blob.
    static var keyType: String { get }
    /// Flags of the agent's sign request.
    static var signFlags: UInt32 { get }
    static func publicKey(blob: Data) throws -> NIOSSHPublicKeyProtocol
}

extension AgentAlgorithm {
    static var keyType: String { name }
    static var signFlags: UInt32 { 0 }
    static func publicKey(blob: Data) throws -> NIOSSHPublicKeyProtocol { AgentPublicKey<Self>(blob: blob) }
}

enum AgentEd25519: AgentAlgorithm { static let name = "ssh-ed25519" }
enum AgentECDSAP256: AgentAlgorithm { static let name = "ecdsa-sha2-nistp256" }
enum AgentECDSAP384: AgentAlgorithm { static let name = "ecdsa-sha2-nistp384" }
enum AgentECDSAP521: AgentAlgorithm { static let name = "ecdsa-sha2-nistp521" }
enum AgentSKEd25519: AgentAlgorithm { static let name = "sk-ssh-ed25519@openssh.com" }
enum AgentSKECDSAP256: AgentAlgorithm { static let name = "sk-ecdsa-sha2-nistp256@openssh.com" }

enum AgentRSASHA256: AgentAlgorithm {
    static let name = RSASHA256PublicKey.publicKeyPrefix
    static let keyType = "ssh-rsa"
    /// SSH_AGENT_RSA_SHA2_256.
    static let signFlags: UInt32 = 2
    static func publicKey(blob: Data) throws -> NIOSSHPublicKeyProtocol { try RSASHA256PublicKey(blob: blob) }
}

/// An agent key's public half, sent as the agent listed it.
struct AgentPublicKey<Algorithm: AgentAlgorithm>: NIOSSHPublicKeyProtocol {
    static var publicKeyPrefix: String { Algorithm.name }

    /// The whole blob, its type included.
    let blob: Data

    var rawRepresentation: Data { blob }

    /// NIOSSH writes `string(publicKeyPrefix)` (the blob's own type) before calling this, so only
    /// the rest of the blob follows.
    func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeBytes(blob.dropFirst(4 + Algorithm.keyType.utf8.count))
    }

    /// A client only sends its own key and never checks signatures made with it.
    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool { false }

    /// Never registered with NIOSSH, so never read from the wire.
    static func read(from buffer: inout ByteBuffer) throws -> Self { throw KeyFileError.malformed }
}

/// The agent's signature: everything after the algorithm name, written as the agent made it.
struct AgentSignature<Algorithm: AgentAlgorithm>: NIOSSHSignatureProtocol {
    static var signaturePrefix: String { Algorithm.name }

    let rawRepresentation: Data

    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeBytes(rawRepresentation) }

    /// Never registered with NIOSSH, so never read from the wire.
    static func read(from buffer: inout ByteBuffer) throws -> Self { throw KeyFileError.malformed }
}

/// Signs by asking the agent, blocking the (dedicated) event loop until it answers.
struct AgentSigningKey<Algorithm: AgentAlgorithm>: NIOSSHPrivateKeyProtocol {
    static var keyPrefix: String { Algorithm.name }

    let agent: SSHAgentClient
    let key: SSHAgentKey
    let attempt: ConnectAttempt
    let publicKey: NIOSSHPublicKeyProtocol

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        attempt.pauseClock()
        defer { attempt.resumeClock() }
        let blob = try agent.sign([UInt8](data), key: key, flags: Algorithm.signFlags, timeout: AgentLogin.signTimeout)
        // string(algorithm), then the signature itself.
        guard blob.count >= 4 else { throw RemoteError.agentSignRefused }
        let length = blob[0..<4].reduce(0) { $0 << 8 | Int($1) }
        guard blob.count >= 4 + length,
              blob[4..<(4 + length)].elementsEqual(Algorithm.name.utf8) else {
            // E.g. an old agent answering an RSA request with SHA-1 `ssh-rsa`.
            throw RemoteError.agentSignRefused
        }
        return AgentSignature<Algorithm>(rawRepresentation: Data(blob[(4 + length)...]))
    }
}
