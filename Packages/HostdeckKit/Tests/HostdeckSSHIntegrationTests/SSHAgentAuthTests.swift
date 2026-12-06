import Foundation
import HostdeckCore
import NIOCore
import NIOPosix
import Testing
@testable import HostdeckSSH

/// Signing in with a key from a real `ssh-agent` (started per test, loaded with the stand keys).
@Suite("SSH agent sign-in", .english, .enabled(if: itEnabled), .serialized)
final class SSHAgentAuthTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()
    let agent: TestAgent

    init() throws {
        agent = try TestAgent()
    }

    deinit { knownHosts.remove() }

    private func open(
        publicKey: Data?, socket: String?, timeout: Duration = .seconds(15), user: String? = nil
    ) async throws(RemoteError) -> SSHConnection {
        var server = stand.server(auth: .agent(publicKey: publicKey))
        if let user { server.user = user }
        return try await SSHConnection.open(
            server: server, credentials: Credentials(agentSocketPath: socket), knownHosts: knownHosts.store,
            decide: { _, _ in true }, timeout: timeout)
    }

    private func blob(_ keyPath: String) throws -> Data {
        try TestAgent.publicKeyBlob(resolvePath(keyPath).path + ".pub")
    }

    /// An agent holding the stand's ed25519, RSA and ECDSA keys, in that order.
    private func standAgent() throws -> String {
        let socket = try agent.start()
        for path in [stand.keyPath, stand.rsaKeyPath, stand.ecdsaKeyPath] {
            try agent.add(resolvePath(path).path, socket: socket)
        }
        return socket
    }

    private func proxy(to socket: String) throws -> AgentProxy {
        try AgentProxy(path: agent.dir.appendingPathComponent("proxy.sock").path, target: socket)
    }

    private func expectLists(_ connection: SSHConnection) async throws {
        let entries = try await connection.fileSystem().list("/config/fixtures")
        #expect(entries.contains { $0.name == "my file.txt" })
    }

    // MARK: Key types

    @Test func agentEd25519() async throws {
        let proxy = try proxy(to: standAgent())
        let connection = try await open(publicKey: blob(stand.keyPath), socket: proxy.path)
        try await expectLists(connection)
        await connection.close()
        #expect(proxy.signFlags == [0])
        #expect(proxy.signAlgorithms == ["ssh-ed25519"])
    }

    @Test func agentRSA() async throws {
        // Not the agent's first key: the chosen one is offered.
        let proxy = try proxy(to: standAgent())
        let connection = try await open(publicKey: blob(stand.rsaKeyPath), socket: proxy.path)
        try await expectLists(connection)
        await connection.close()
        #expect(proxy.signFlags == [2])
        #expect(proxy.signAlgorithms == ["rsa-sha2-256"])
    }

    @Test func agentECDSA() async throws {
        let proxy = try proxy(to: standAgent())
        let connection = try await open(publicKey: blob(stand.ecdsaKeyPath), socket: proxy.path)
        try await expectLists(connection)
        await connection.close()
        #expect(proxy.signAlgorithms == ["ecdsa-sha2-nistp256"])
    }

    @Test func agentFirstKeyWhenNoneChosen() async throws {
        let socket = try agent.start()
        try agent.add(resolvePath(stand.keyPath).path, socket: socket)
        let connection = try await open(publicKey: nil, socket: socket)
        try await expectLists(connection)
        await connection.close()
    }

    // MARK: Errors

    @Test func chosenKeyNotInAgent() async throws {
        let socket = try agent.start()
        try agent.add(resolvePath(stand.keyPath).path, socket: socket)
        let rsa = try blob(stand.rsaKeyPath)
        let name = SSHAgentKey(blob: rsa, comment: "").displayName
        await #expect(throws: RemoteError.agentKeyMissing(name: name)) {
            try await self.open(publicKey: rsa, socket: socket)
        }
    }

    @Test func agentWithoutKeys() async throws {
        let socket = try agent.start()
        await #expect(throws: RemoteError.agentHasNoKeys) {
            try await self.open(publicKey: nil, socket: socket)
        }
    }

    @Test func noAgentSocket() async throws {
        let path = agent.dir.appendingPathComponent("none.sock").path
        await #expect(throws: RemoteError.agentUnavailable(path: path)) {
            try await self.open(publicKey: nil, socket: path)
        }
        await #expect(throws: RemoteError.agentUnavailable(path: "$SSH_AUTH_SOCK")) {
            try await self.open(publicKey: nil, socket: nil)
        }
    }

    @Test func keyNotAuthorized() async throws {
        let socket = try agent.start()
        _ = try agent.addNewKey("stranger", ["-t", "ed25519"], comment: "stranger@hostdeck", socket: socket)
        await #expect(throws: RemoteError.agentKeyRejected(name: "stranger@hostdeck (ED25519)", user: stand.user)) {
            try await self.open(publicKey: nil, socket: socket)
        }
    }

    @Test func agentRefusesToSign() async throws {
        let proxy = try proxy(to: standAgent())
        proxy.refuseSign = true
        await #expect(throws: RemoteError.agentSignRefused) {
            try await self.open(publicKey: nil, socket: proxy.path)
        }
    }

    // MARK: Waiting for the agent

    @Test func slowAgentDoesNotTimeOut() async throws {
        let proxy = try proxy(to: standAgent())
        proxy.signDelay = 4
        let started = ContinuousClock.now
        let connection = try await open(publicKey: nil, socket: proxy.path, timeout: .seconds(2))
        #expect(ContinuousClock.now - started >= .seconds(4))
        try await expectLists(connection)
        await connection.close()
    }

    @Test func slowAgentDoesNotBlockOtherConnections() async throws {
        let proxy = try proxy(to: standAgent())
        proxy.signDelay = 4
        let server = stand.server(auth: .agent(publicKey: nil)), store = knownHosts.store, socket = proxy.path
        let agentConnection = Task {
            try await SSHConnection.open(server: server, credentials: Credentials(agentSocketPath: socket),
                                         knownHosts: store, decide: { _, _ in true })
        }
        for _ in 0..<100 where proxy.pendingSigns == 0 { try await Task.sleep(for: .milliseconds(50)) }
        try #require(proxy.pendingSigns == 1)

        let other = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        try await other.keepAlive(timeout: .seconds(1))
        #expect(proxy.answeredSigns == 0)  // the agent connection is still waiting
        await other.close()

        let connection = try await agentConnection.value
        try await expectLists(connection)
        await connection.close()
    }

    // MARK: Event loop

    /// A sign-in the server refuses (after the handshake ran on the loop) lets go of the loop.
    @Test func agentLoopReleasedAfterRejectedKey() async throws {
        let socket = try agent.start()
        _ = try agent.addNewKey("stranger", ["-t", "ed25519"], comment: "stranger@hostdeck", socket: socket)
        let watcher = LoopWatcher()
        await #expect(throws: RemoteError.agentKeyRejected(name: "stranger@hostdeck (ED25519)", user: stand.user)) {
            try await watcher.watch { try await self.open(publicKey: nil, socket: socket) }
        }
        #expect(watcher.made == 1)
        try await watcher.waitUntilReleased()
        #expect(watcher.alive == 0)
    }

    @Test func agentConnectionRunsOnItsOwnLoop() async throws {
        let socket = try agent.start()
        try agent.add(resolvePath(stand.keyPath).path, socket: socket)
        let shared = Array(MultiThreadedEventLoopGroup.singleton.makeIterator())

        var connection: SSHConnection? = try await open(publicKey: nil, socket: socket)
        weak let released = connection?.dedicatedLoop
        #expect(released != nil)
        #expect(!shared.contains { $0 === connection?.eventLoop })
        #expect(released?.group.makeIterator().contains { $0 === connection?.eventLoop } == true)
        await connection?.close()
        connection = nil
        // Released once nothing can schedule work on it (the channel's teardown runs on it).
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(released == nil)

        let other = try await SSHConnection.open(
            server: stand.server(), credentials: Credentials(password: stand.password),
            knownHosts: knownHosts.store, decide: { _, _ in true })
        #expect(other.dedicatedLoop == nil)
        #expect(shared.contains { $0 === other.eventLoop })
        await other.close()
    }
}
