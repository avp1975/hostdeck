import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct SessionManagerTests {
    private let lostNotice = "Connection lost. The terminal session has ended."

    private func passwordKey(_ s: Server) -> CredentialKey {
        CredentialKey(serverID: s.id, kind: .password, identity: s.identity)
    }

    private func passphraseKey(_ s: Server) -> CredentialKey {
        CredentialKey(serverID: s.id, kind: .passphrase, identity: s.identity)
    }

    // MARK: Tabs

    @Test func connectTwiceSelectsExisting() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let a = keyServer("a"), b = keyServer("b")
        await manager.connect(a, forceNew: false)
        await manager.connect(b, forceNew: false)
        #expect(manager.selectedID == manager.sessions[1].id)

        await manager.connect(a, forceNew: false)
        #expect(manager.sessions.count == 2)
        #expect(factory.connectCount == 2)
        #expect(manager.selectedID == manager.sessions[0].id)
        #expect(manager.sessions[0].server == a)
    }

    @Test func newSessionStartsWithHiddenDefault() async throws {
        let manager = makeManager(FakeConnectionFactory())
        await manager.connect(keyServer("a"), forceNew: false)
        #expect(manager.sessions[0].showHidden == false)
        manager.showHiddenByDefault = true
        await manager.connect(keyServer("b"), forceNew: false)
        #expect(manager.sessions[1].showHidden == true)
    }

    @Test func newSessionUsesParallelLimit() async throws {
        let manager = makeManager(FakeConnectionFactory())
        await manager.connect(keyServer("a"), forceNew: false)
        #expect(manager.sessions[0].transfers.maxParallelFiles == 3)
        manager.maxParallelTransfers = 6
        await manager.connect(keyServer("b"), forceNew: false)
        #expect(manager.sessions[1].transfers.maxParallelFiles == 6)
        #expect(manager.sessions[0].transfers.maxParallelFiles == 3)
    }

    @Test func forceNewOpensSecondTab() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let a = keyServer("a")
        await manager.connect(a, forceNew: false)
        await manager.connect(a, forceNew: true)
        #expect(manager.sessions.count == 2)
        #expect(factory.connectCount == 2)
        #expect(manager.sessions.allSatisfy { $0.server == a && $0.state == .connected })
        #expect(manager.sessions[0].id != manager.sessions[1].id)
        #expect(manager.selectedID == manager.sessions[1].id)
    }

    @Test func closeSelectsNeighbor() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        for name in ["a", "b", "c"] { await manager.connect(keyServer(name), forceNew: false) }
        let ids = manager.sessions.map(\.id)
        manager.select(index: 1)

        await manager.close(ids[1])
        #expect(manager.sessions.map(\.id) == [ids[0], ids[2]])
        #expect(manager.selectedID == ids[2]) // next
        #expect(factory.connections[1].isClosed)
        #expect(!factory.connections[0].isClosed)

        await manager.close(ids[2])
        #expect(manager.selectedID == ids[0]) // no next → previous

        await manager.close(ids[0])
        #expect(manager.sessions.isEmpty)
        #expect(manager.selectedID == nil)
    }

    @Test func closeUnselectedKeepsSelection() async throws {
        let manager = makeManager(FakeConnectionFactory())
        for name in ["a", "b", "c"] { await manager.connect(keyServer(name), forceNew: false) }
        let ids = manager.sessions.map(\.id)
        await manager.close(ids[0])
        #expect(manager.selectedID == ids[2])
    }

    @Test func selectIndexOutOfRangeIgnored() async throws {
        let manager = makeManager(FakeConnectionFactory())
        for name in ["a", "b", "c"] { await manager.connect(keyServer(name), forceNew: false) }
        let ids = manager.sessions.map(\.id)

        manager.select(index: 0)
        #expect(manager.selectedID == ids[0])
        manager.select(index: 3)
        #expect(manager.selectedID == ids[0])
        manager.select(index: -1)
        #expect(manager.selectedID == ids[0])

        manager.selectPrevious()
        #expect(manager.selectedID == ids[2]) // wraps
        manager.selectNext()
        #expect(manager.selectedID == ids[0]) // wraps
        manager.selectNext()
        #expect(manager.selectedID == ids[1])
    }

    @Test func moveReordersSessions() async throws {
        let manager = makeManager(FakeConnectionFactory())
        for name in ["a", "b", "c", "d"] { await manager.connect(keyServer(name), forceNew: false) }
        let ids = manager.sessions.map(\.id)
        manager.move(from: IndexSet([0, 2]), to: 4)
        #expect(manager.sessions.map(\.id) == [ids[1], ids[3], ids[0], ids[2]])
        manager.move(from: IndexSet([3]), to: 0)
        #expect(manager.sessions.map(\.id) == [ids[2], ids[1], ids[3], ids[0]])
    }

    @Test func connectAllOpensEachOnce() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let a = keyServer("a"), b = keyServer("b")
        await manager.connect(a, forceNew: false)
        await manager.connectAll([a, b])
        #expect(manager.sessions.map(\.server) == [a, b])
        #expect(factory.connectCount == 2)
    }

    @Test func sessionVisibleWhileConnecting() async throws {
        let factory = FakeConnectionFactory()
        factory.connectDelay = .milliseconds(300)
        let manager = makeManager(factory)
        let task = Task { await manager.connect(keyServer(), forceNew: false) }
        #expect(await waitUntil { manager.sessions.count == 1 })
        #expect(manager.sessions[0].state == .connecting)
        #expect(manager.selectedID == manager.sessions[0].id)
        _ = await task.value
        #expect(manager.sessions[0].state == .connected)
    }

    @Test func closeWhileConnectingOpensNothing() async throws {
        let factory = FakeConnectionFactory()
        // Longer than the start of the whole test run can hold the main actor: `close` has to come first, and ends it.
        factory.connectDelay = .seconds(60)
        let manager = makeManager(factory)
        let task = Task { await manager.connect(keyServer(), forceNew: false) }
        #expect(await waitUntil(timeout: .seconds(60)) { manager.sessions.count == 1 })
        await manager.close(manager.sessions[0].id)
        _ = await task.value
        #expect(manager.sessions.isEmpty)
        #expect(factory.connections.isEmpty)
    }

    @Test func startFolderOpensInsteadOfInitialPath() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/srv", names: ["s"])
        factory.fileSystem.setListing("/var/log", names: ["syslog"])
        let manager = makeManager(factory)
        let server = keyServer(initialPath: "/srv")
        await manager.connect(server, forceNew: false, startFolder: "/var/log")
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)
        #expect(session.path == "/var/log")
        #expect(session.server == server)
        #expect(session.startFolderNotice == nil)
        #expect(factory.fileSystem.calls(.list) == ["list /var/log"])
    }

    @Test func folderShownCallback() async throws {
        let factory = FakeConnectionFactory()
        factory.fileSystem.setListing("/a", names: ["x"])
        factory.fileSystem.setListing("/b", names: ["y"])
        let manager = makeManager(factory)
        var shown: [String] = []
        manager.onFolderShown = { shown.append($0.path) }
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)

        try await session.open("/a")
        try await session.open("/b")
        try await session.refresh()

        #expect(shown == ["/home/tester", "/a", "/b"])
    }

    @Test func failedConnectKeepsFailedSessionAndRetryWorks() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.hostUnreachable("k.example")))
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .failed(.hostUnreachable("k.example")))

        await session.reconnect()
        #expect(session.state == .connected)
        #expect(session.path == "/home/tester")
    }

    @Test func hostKeyRejectedRemovesSession() async throws {
        let factory = FakeConnectionFactory()
        factory.hostKeyPrompt = (.unknown(fingerprint: "SHA256:x"), HostKey(algorithm: "ssh-ed25519", base64: "AAAA"))
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false) // default decideHostKey rejects
        #expect(manager.sessions.isEmpty)
        #expect(manager.selectedID == nil)

        manager.decideHostKey = { check, _ in check == .unknown(fingerprint: "SHA256:x") }
        await manager.connect(keyServer(), forceNew: false)
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func certificateRejectedRemovesSession() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let first = keyServer("first")
        await manager.connect(first, forceNew: false)
        let kept = try #require(manager.selectedID)

        var server = passwordServer()
        server.proto = .ftps
        server.port = 21
        try manager.credentials.setSecret("pw", for: passwordKey(server))
        factory.script(.fail(.certificateRejected))
        await manager.connect(server, forceNew: false)
        #expect(manager.sessions.map(\.server) == [first])
        #expect(manager.selectedID == kept)
    }

    /// Two tabs of one saved server (edited in between, say) are told apart.
    @Test func connectReturnsItsOwnTab() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let first = passwordServer()
        var edited = first
        edited.host = "other.example"
        edited.auth = .keyFile(path: "/keys/id_ed25519")
        var second: Session?
        manager.askSecret = { _ in
            second = await manager.connect(edited, forceNew: true)
            return nil
        }

        let returned = await manager.connect(first, forceNew: true)
        let other = try #require(second)
        #expect(returned !== other)
        #expect(returned.server == first)
        #expect(manager.session(returned.id) == nil)
        #expect(manager.sessions.map(\.id) == [other.id])
        // The person is on the second tab by now and stays there.
        #expect(!returned.closedWhileSelected)
        #expect(manager.selectedID == other.id)
        #expect(await manager.connect(edited, forceNew: false) === other)
    }

    @Test func cancelledSignInGoesBackToThePreviousTab() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let previous = await manager.connect(keyServer("a"), forceNew: true)
        await manager.connect(keyServer("b"), forceNew: true)
        manager.selectedID = previous.id
        let cancelled = await manager.connect(passwordServer(), forceNew: true)
        #expect(cancelled.closedWhileSelected)
        #expect(manager.selectedID == previous.id)
    }

    /// A tab that is still signing in gives way to a new one: that does not lead back to the servers.
    @Test(arguments: [false, true]) func aReplacedTabIsNotClosedByThePerson(forReplacement: Bool) async throws {
        let manager = makeManager(FakeConnectionFactory())
        manager.askSecret = { _ in
            try? await Task.sleep(for: .seconds(5))
            return nil
        }
        let connecting = Task { await manager.connect(passwordServer(), forceNew: true) }
        #expect(await waitUntil { manager.sessions.first?.state == .connecting })
        await manager.close(try #require(manager.sessions.first).id, forReplacement: forReplacement)
        #expect(await connecting.value.closedWhileSelected == !forReplacement)
    }

    // MARK: Secrets

    @Test func missingPasswordAsksAndCancelReturnsNoSession() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        let script = SecretScript([nil])
        script.install(on: manager)
        let server = passwordServer()

        await manager.connect(server, forceNew: false)
        #expect(script.requests == [.password(server: server, retry: false)])
        #expect(manager.sessions.isEmpty)
        #expect(manager.selectedID == nil)
        #expect(factory.connectCount == 0)
    }

    @Test func savedPasswordIsUsedWithoutAsking() async throws {
        let factory = FakeConnectionFactory()
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        try store.setSecret("saved", for: passwordKey(server))
        let manager = makeManager(factory, store: store)
        let script = SecretScript()
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.receivedCredentials.map(\.password) == ["saved"])
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func wrongSavedPasswordIsDeletedAndAskedWithRetry() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.authFailed), .succeed)
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        try store.setSecret("old", for: passwordKey(server))
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("new", false)])
        var storedDuringPrompt: [String?] = []
        script.onAsk = { _ in storedDuringPrompt.append(try? store.secret(self.passwordKey(server))) }
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests == [.password(server: server, retry: true)])
        #expect(storedDuringPrompt == [nil]) // deleted before asking
        #expect(try store.secret(passwordKey(server)) == nil) // remember: false → not saved
        #expect(factory.receivedCredentials.map(\.password) == ["old", "new"])
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test(arguments: [
        RemoteError.authMethodNotOffered(method: .password, offered: ["publickey"]),
        RemoteError.authMethodNotOffered(method: .password, offered: []),
        // The password was even accepted.
        RemoteError.nextStepNotSupported(offered: ["publickey"]),
        // A plain-FTP card on a server that takes logins only over TLS: the password is not the problem.
        RemoteError.tlsRequired,
    ])
    func passwordMethodNotOfferedKeepsSavedPasswordAndDoesNotAsk(_ error: RemoteError) async throws {
        let factory = FakeConnectionFactory()
        factory.fallback = .fail(error)
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        try store.setSecret("saved", for: passwordKey(server))
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("other", true)])
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.connectCount == 1)
        #expect(try store.secret(passwordKey(server)) == "saved")
        #expect(manager.sessions.first?.state == .failed(error))

        // «Try Again» uses the same saved password, still without asking.
        await manager.sessions.first?.reconnect()
        #expect(script.requests.isEmpty)
        #expect(factory.receivedCredentials.map(\.password) == ["saved", "saved"])
        #expect(try store.secret(passwordKey(server)) == "saved")
    }

    @Test(arguments: [
        RemoteError.keyRejected(path: "/keys/id_ed25519", user: "u"),
        RemoteError.authMethodNotOffered(method: .publicKey, offered: ["password"]),
        RemoteError.nextStepNotSupported(offered: ["publickey"]),
    ])
    func keyRefusedKeepsSavedPassphraseAndDoesNotAsk(_ error: RemoteError) async throws {
        let factory = FakeConnectionFactory()
        factory.fallback = .fail(error)
        let store = InMemoryCredentialStore()
        let server = keyServer()
        try store.setSecret("phrase", for: passphraseKey(server))
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("other", true)])
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.connectCount == 1)
        #expect(try store.secret(passphraseKey(server)) == "phrase")
        #expect(manager.sessions.first?.state == .failed(error))
    }

    @Test func agentServerAsksNoSecret() async throws {
        let factory = FakeConnectionFactory()
        let store = InMemoryCredentialStore()
        let server = Server(name: "ag", host: "ag.example", user: "u", auth: .agent(publicKey: Data([1, 2, 3])))
        // A stale secret under this server is not the agent's business.
        try store.setSecret("stale", for: passwordKey(server))
        let manager = makeManager(factory, store: store)
        manager.agentSocketPath = { "/tmp/agent.sock" }
        let script = SecretScript([("other", true)])
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.receivedCredentials.map(\.agentSocketPath) == ["/tmp/agent.sock"])
        #expect(factory.receivedCredentials.allSatisfy { $0.password == nil && $0.passphrase == nil })
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test(arguments: [
        RemoteError.agentKeyRejected(name: "work@laptop (ED25519)", user: "u"),
        RemoteError.agentUnavailable(path: "/tmp/agent.sock"),
        RemoteError.agentSignRefused,
    ])
    func agentFailureDoesNotAsk(_ error: RemoteError) async throws {
        let factory = FakeConnectionFactory()
        factory.fallback = .fail(error)
        let manager = makeManager(factory)
        manager.agentSocketPath = { "/tmp/agent.sock" }
        let script = SecretScript([("other", true)])
        script.install(on: manager)
        let server = Server(name: "ag", host: "ag.example", user: "u", auth: .agent(publicKey: nil))

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.connectCount == 1)
        #expect(manager.sessions.first?.state == .failed(error))
    }

    /// No agent socket is known (no `SSH_AUTH_SOCK`, or "Custom…" with an empty path): the
    /// connection fails with the reason before any network activity, naming a jump server.
    @Test func noAgentSocketFailsBeforeConnecting() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        manager.agentSocketPath = { nil }
        manager.agentSocketMissing = { .agentPathNotSet }
        let server = Server(name: "ag", host: "ag.example", user: "u", auth: .agent(publicKey: nil))
        await manager.connect(server, forceNew: false)
        #expect(factory.connectCount == 0)
        #expect(manager.sessions.first?.state == .failed(.agentPathNotSet))

        let jump = Server(name: "bastion", host: "b.example", user: "u", auth: .agent(publicKey: nil))
        var target = passwordServer("t")
        target.jumpServerID = jump.id
        useChain([jump, target], on: manager)
        await manager.connect(target, forceNew: false)
        #expect(factory.connectCount == 0)
        #expect(manager.sessions.last?.state
                == .failed(.jumpFailed(name: "bastion", serverID: jump.id, reason: .agentPathNotSet)))
    }

    @Test func agentSocketPathDefaultsToEnvironment() {
        let manager = makeManager(FakeConnectionFactory())
        #expect(manager.agentSocketPath() == ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"])
    }

    @Test func passphraseFlow() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.passphraseRequired), .fail(.wrongPassphrase), .succeed)
        let store = InMemoryCredentialStore()
        let server = Server(name: "enc", host: "enc.example", user: "u", auth: .keyFile(path: "/keys/id_enc"))
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("bad", false), ("good", true)])
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests == [
            .passphrase(server: server, keyPath: "/keys/id_enc", retry: false),
            .passphrase(server: server, keyPath: "/keys/id_enc", retry: true),
        ])
        #expect(manager.sessions.count == 1)
        #expect(manager.sessions.first?.state == .connected)
        #expect(try store.secret(passphraseKey(server)) == "good")
        #expect(factory.receivedCredentials.map(\.passphrase) == [nil, "bad", "good"])
        #expect(factory.receivedCredentials.allSatisfy { $0.password == nil })

        await manager.connect(server, forceNew: true)
        #expect(script.requests.count == 2)
        #expect(manager.sessions.count == 2)
        #expect(manager.sessions.last?.state == .connected)
        #expect(factory.receivedCredentials.last?.passphrase == "good")
    }

    @Test func passphraseCancelReturnsNoSession() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.passphraseRequired))
        let manager = makeManager(factory)
        let script = SecretScript([nil])
        script.install(on: manager)
        let server = keyServer()

        await manager.connect(server, forceNew: false)
        #expect(script.requests == [.passphrase(server: server, keyPath: "/keys/id_ed25519", retry: false)])
        #expect(manager.sessions.isEmpty)
        #expect(factory.connectCount == 1)
    }

    @Test func rememberedSecretSavedOnlyAfterSuccess() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.authFailed), .succeed)
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("wrong", true), ("right", true)])
        var storedDuringPrompt: [String?] = []
        script.onAsk = { _ in storedDuringPrompt.append(try? store.secret(self.passwordKey(server))) }
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests == [
            .password(server: server, retry: false),
            .password(server: server, retry: true),
        ])
        #expect(storedDuringPrompt == [nil, nil]) // the wrong one was never saved
        #expect(try store.secret(passwordKey(server)) == "right")
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func wrongPasswordThenCancelSavesNothing() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.authFailed))
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("wrong", true), nil])
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests.count == 2)
        #expect(try store.secret(passwordKey(server)) == nil)
        #expect(manager.sessions.isEmpty)
    }

    @Test func initialPasswordSkipsPrompt() async throws {
        let factory = FakeConnectionFactory()
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        let manager = makeManager(factory, store: store)
        let script = SecretScript()
        script.install(on: manager)

        await manager.connect(server, forceNew: false, initialPassword: "from-url")
        #expect(script.requests.isEmpty)
        #expect(factory.receivedCredentials.map(\.password) == ["from-url"])
        #expect(try store.secret(passwordKey(server)) == nil) // never saved to Keychain
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func wrongInitialPasswordAsksAgain() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.authFailed), .succeed)
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        let manager = makeManager(factory, store: store)
        let script = SecretScript([("typed", false)])
        script.install(on: manager)

        await manager.connect(server, forceNew: false, initialPassword: "wrong")
        #expect(script.requests == [.password(server: server, retry: true)])
        #expect(factory.receivedCredentials.map(\.password) == ["wrong", "typed"])
        #expect(try store.secret(passwordKey(server)) == nil)
        #expect(manager.sessions.first?.state == .connected)
    }

    // MARK: Jump servers

    /// A password target reached through the password jump server "bastion".
    private func jumpPair() -> (jump: Server, target: Server) {
        let jump = passwordServer("bastion")
        var target = passwordServer("t")
        target.jumpServerID = jump.id
        return (jump, target)
    }

    private func useChain(_ servers: [Server], on manager: SessionManager) {
        manager.jumpServers = { (target: Server) throws(RemoteError) -> [Server] in
            try JumpChain.resolve(target) { id in servers.first { $0.id == id } }
        }
    }

    private func jumpAuthFailed(_ jump: Server, _ reason: RemoteError = .authFailed) -> RemoteError {
        .jumpFailed(name: jump.displayName, serverID: jump.id, reason: reason)
    }

    @Test func targetSecretsStillWorkWithoutJump() async throws {
        let factory = FakeConnectionFactory()
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        try store.setSecret("saved", for: passwordKey(server))
        let manager = makeManager(factory, store: store)
        useChain([server], on: manager)
        let script = SecretScript()
        script.install(on: manager)

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.receivedHops.map(\.count) == [0])
        #expect(factory.receivedCredentials.map(\.password) == ["saved"])
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func jumpPasswordIsAskedNamingJump() async throws {
        let factory = FakeConnectionFactory()
        let store = InMemoryCredentialStore()
        let (jump, target) = jumpPair()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)
        let script = SecretScript([("jump-pw", false)])
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests == [.password(server: jump, retry: false)])
        #expect(factory.receivedCredentials.map(\.password) == ["target-pw"])
        let hops = try #require(factory.receivedHops.first)
        #expect(hops.map(\.server) == [jump])
        #expect(hops.map(\.credentials.password) == ["jump-pw"])
        #expect(manager.sessions.first?.state == .connected)
        #expect(try store.secret(passwordKey(jump)) == nil) // remember: false
    }

    @Test func bothMissingPasswordsAreAskedOutermostFirst() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        let manager = makeManager(factory)
        useChain([jump, target], on: manager)
        let script = SecretScript([("jump-pw", false), ("target-pw", false)])
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests == [.password(server: jump, retry: false), .password(server: target, retry: false)])
        #expect(factory.receivedHops.map { $0.map(\.credentials.password) } == [["jump-pw"]])
        #expect(factory.receivedCredentials.map(\.password) == ["target-pw"])
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func rejectedJumpPasswordIsDeletedAndAskedAgain() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        factory.script(.fail(jumpAuthFailed(jump)), .succeed)
        let store = InMemoryCredentialStore()
        try store.setSecret("old", for: passwordKey(jump))
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)
        let script = SecretScript([("new", false)])
        var storedDuringPrompt: [String?] = []
        script.onAsk = { _ in storedDuringPrompt.append(try? store.secret(self.passwordKey(jump))) }
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests == [.password(server: jump, retry: true)])
        #expect(storedDuringPrompt == [nil]) // deleted before asking
        #expect(try store.secret(passwordKey(jump)) == nil)
        #expect(try store.secret(passwordKey(target)) == "target-pw") // the target's own is untouched
        #expect(factory.receivedHops.map { $0.map(\.credentials.password) } == [["old"], ["new"]])
        #expect(factory.receivedCredentials.map(\.password) == ["target-pw", "target-pw"])
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func rejectedTargetPasswordKeepsJumpSecret() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.fail(.authFailed), .succeed)
        let (jump, target) = jumpPair()
        let store = InMemoryCredentialStore()
        try store.setSecret("jump-pw", for: passwordKey(jump))
        try store.setSecret("old", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)
        let script = SecretScript([("new", true)])
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests == [.password(server: target, retry: true)])
        #expect(try store.secret(passwordKey(jump)) == "jump-pw")
        #expect(try store.secret(passwordKey(target)) == "new")
        #expect(factory.receivedHops.map { $0.map(\.credentials.password) } == [["jump-pw"], ["jump-pw"]])
        #expect(factory.receivedCredentials.map(\.password) == ["old", "new"])
    }

    @Test func rememberedJumpSecretSavedOnlyAfterSuccess() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        factory.script(.fail(jumpAuthFailed(jump)), .succeed)
        let store = InMemoryCredentialStore()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)
        let script = SecretScript([("wrong", true), ("right", true)])
        var storedDuringPrompt: [String?] = []
        script.onAsk = { _ in storedDuringPrompt.append(try? store.secret(self.passwordKey(jump))) }
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests == [
            .password(server: jump, retry: false),
            .password(server: jump, retry: true),
        ])
        #expect(storedDuringPrompt == [nil, nil]) // the wrong one was never saved
        #expect(try store.secret(passwordKey(jump)) == "right")
        #expect(try store.secret(passwordKey(target)) == "target-pw")
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func encryptedJumpKeyIsTriedWithoutPassphraseFirst() async throws {
        let factory = FakeConnectionFactory()
        let jump = Server(name: "bastion", host: "b.example", user: "u", auth: .keyFile(path: "/keys/id_jump"))
        var target = keyServer("t")
        target.jumpServerID = jump.id
        factory.script(.fail(jumpAuthFailed(jump, .passphraseRequired)), .succeed)
        let store = InMemoryCredentialStore()
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)
        let script = SecretScript([("phrase", true)])
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests == [.passphrase(server: jump, keyPath: "/keys/id_jump", retry: false)])
        #expect(factory.receivedHops.map { $0.map(\.credentials.passphrase) } == [[nil], ["phrase"]])
        #expect(factory.receivedCredentials.map(\.passphrase) == [nil, nil])
        #expect(try store.secret(passphraseKey(jump)) == "phrase")
        #expect(try store.secret(passphraseKey(target)) == nil)
        #expect(manager.sessions.first?.state == .connected)
    }

    @Test func agentJumpGetsTheAgentSocket() async throws {
        let factory = FakeConnectionFactory()
        let jump = Server(name: "bastion", host: "b.example", user: "u", auth: .agent(publicKey: nil))
        var target = passwordServer("t")
        target.jumpServerID = jump.id
        let store = InMemoryCredentialStore()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        manager.agentSocketPath = { "/tmp/agent.sock" }
        useChain([jump, target], on: manager)
        let script = SecretScript()
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests.isEmpty)
        let hop = try #require(factory.receivedHops.first?.first)
        #expect(hop.credentials.agentSocketPath == "/tmp/agent.sock")
        #expect(hop.credentials.password == nil && hop.credentials.passphrase == nil)
        #expect(factory.receivedCredentials.map(\.password) == ["target-pw"])
        #expect(factory.receivedCredentials.map(\.agentSocketPath) == [nil])
    }

    @Test func reconnectNeverAsks() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        let store = InMemoryCredentialStore()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)
        let script = SecretScript([("jump-pw", false)])
        script.install(on: manager)

        let outcome = await manager.openConnection(server: target, memorySecrets: [:], rejected: [], interactive: false)
        guard case .failed(let error, let rejected, let refused) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(error == jumpAuthFailed(jump))
        #expect(rejected.isEmpty && refused.isEmpty)
        #expect(script.requests.isEmpty)
        #expect(factory.connectCount == 0)
    }

    @Test func autoReconnectReusesJumpSecretAndManualRetryAsksOnlyTheJump() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        factory.script(.succeed, .fail(jumpAuthFailed(jump)))
        let store = InMemoryCredentialStore()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store, autoReconnectDelay: .zero)
        useChain([jump, target], on: manager)
        let script = SecretScript([("jump-pw", false), ("jump-pw2", false)])
        script.install(on: manager)
        await manager.connect(target, forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)

        // The drop is followed by one automatic attempt with the in-memory jump password, which
        // the jump server now refuses: no prompt, the tab waits.
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .disconnected })
        try await Task.sleep(for: .milliseconds(100))
        #expect(script.requests == [.password(server: jump, retry: false)])
        #expect(factory.receivedHops.map { $0.map(\.credentials.password) } == [["jump-pw"], ["jump-pw"]])

        // «Try Again» asks only for the jump's password, saying the last one was wrong.
        await session.reconnect()
        #expect(script.requests == [.password(server: jump, retry: false), .password(server: jump, retry: true)])
        #expect(factory.receivedHops.last?.map(\.credentials.password) == ["jump-pw2"])
        #expect(factory.receivedCredentials.map(\.password) == ["target-pw", "target-pw", "target-pw"])
        #expect(session.state == .connected)
    }

    @Test func inMemoryJumpSecretIsNotSentToAMovedJumpServer() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        let store = InMemoryCredentialStore()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        var chain = [jump, target]
        manager.jumpServers = { (server: Server) throws(RemoteError) -> [Server] in
            try JumpChain.resolve(server) { id in chain.first { $0.id == id } }
        }
        let script = SecretScript([("jump-pw", false), ("moved-pw", false)])
        script.install(on: manager)
        await manager.connect(target, forceNew: false)
        let session = try #require(manager.sessions.first)

        // The jump server is edited to point elsewhere while the tab is open.
        chain[0].host = "elsewhere.example"
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(script.requests == [.password(server: jump, retry: false), .password(server: chain[0], retry: false)])
        #expect(factory.receivedHops.map { $0.map(\.credentials.password) } == [["jump-pw"], ["moved-pw"]])
        #expect(factory.receivedCredentials.map(\.password) == ["target-pw", "target-pw"])
        #expect(session.state == .connected)
    }

    @Test func missingJumpServerFails() async throws {
        let factory = FakeConnectionFactory()
        var target = passwordServer("t")
        target.jumpServerID = UUID()
        let store = InMemoryCredentialStore()
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([target], on: manager)
        let script = SecretScript([("x", false)])
        script.install(on: manager)

        await manager.connect(target, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.connectCount == 0)
        #expect(manager.sessions.first?.state == .failed(.jumpServerMissing(server: "t")))
    }

    @Test func rejectedJumpHostKeyRemovesSession() async throws {
        let factory = FakeConnectionFactory()
        let (jump, target) = jumpPair()
        factory.script(.fail(jumpAuthFailed(jump, .hostKeyRejected)))
        let store = InMemoryCredentialStore()
        try store.setSecret("jump-pw", for: passwordKey(jump))
        try store.setSecret("target-pw", for: passwordKey(target))
        let manager = makeManager(factory, store: store)
        useChain([jump, target], on: manager)

        await manager.connect(target, forceNew: false)
        #expect(manager.sessions.isEmpty)
        #expect(try store.secret(passwordKey(jump)) == "jump-pw")
    }

    // MARK: Disconnects

    @Test func disconnectMarksSessionAndStopsLoading() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/home/tester", names: ["f"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        fs.setDelay(.list, "/home/tester", .seconds(10))

        let refresh = spawn { try await session.refresh() }
        #expect(await waitUntil { session.loadingPath == "/home/tester" })
        factory.lastConnection?.simulateDisconnect()

        #expect(await waitUntil { session.state == .disconnected })
        #expect(session.loadingPath == nil)
        #expect(session.shell == nil)
        #expect(session.terminalNotice == lostNotice)
        #expect(await refresh.value == .cancelled)
        #expect(session.path == "/home/tester")
        #expect(session.items.map(\.name) == ["f"])
        #expect(session.state == .disconnected)
        await #expect(throws: RemoteError.connectionLost) { try await session.open("/") }
    }

    @Test func reconnectRestoresPath() async throws {
        let factory = FakeConnectionFactory()
        let fs = factory.fileSystem
        fs.setListing("/a", names: ["x"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        try await session.open("/a")

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        fs.clearCalls()
        await session.reconnect()

        #expect(session.state == .connected)
        #expect(factory.connectCount == 2)
        #expect(session.path == "/a")
        #expect(session.items.map(\.name) == ["x"])
        #expect(fs.calls(.list) == ["list /a"])
        #expect(session.history.canGoBack) // history survives the reconnect
    }

    @Test func staleConnectionDisconnectIgnored() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        let old = try #require(factory.lastConnection)
        old.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(session.state == .connected)

        old.replayDisconnectHandler()
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.state == .connected)
        #expect(session.fileSystem != nil)
        #expect(!factory.connections[1].isClosed)
    }

    @Test func autoReconnectOnceAfterDrop() async throws {
        // Success: back to .connected without a manual reconnect.
        do {
            let factory = FakeConnectionFactory()
            factory.fileSystem.setListing("/a", names: ["x"])
            let manager = makeManager(factory, autoReconnectDelay: .zero)
            await manager.connect(keyServer(initialPath: "/a"), forceNew: false)
            let session = try #require(manager.sessions.first)
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { factory.connectCount == 2 && session.state == .connected })
            #expect(session.path == "/a")
            #expect(session.terminalNotice == nil) // connected again, no terminal ever opened
        }
        // Failure every time: stays .disconnected after the whole schedule (5 attempts), no more.
        do {
            let factory = FakeConnectionFactory()
            factory.script(.succeed)
            factory.fallback = .fail(.hostUnreachable("k.example"))
            let manager = makeManager(factory, autoReconnectDelay: .zero, autoReconnectBackoff: shortBackoff)
            await manager.connect(keyServer(), forceNew: false)
            let session = try #require(manager.sessions.first)
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { factory.connectCount == 6 })
            try await Task.sleep(for: .milliseconds(300))
            #expect(factory.connectCount == 6)
            #expect(session.state == .disconnected)
            #expect(session.terminalNotice == lostNotice)
            #expect(session.connectionRestoredCount == 0)
        }
    }

    /// Attempt times after the drop for the backoff tests (the first is `autoReconnectDelay`).
    private let shortBackoff: [Duration] = [.milliseconds(20), .milliseconds(150), .milliseconds(300),
                                            .milliseconds(450), .milliseconds(600)]

    @Test func autoReconnectRetriesWithBackoff() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.succeed, .fail(.hostUnreachable("k.example")), .fail(.timeout), .succeed)
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(20), autoReconnectBackoff: shortBackoff)
        let gate = ReconnectGate()
        gate.install(on: manager)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)

        factory.lastConnection?.simulateDisconnect()
        // The first attempt waits for `autoReconnectDelay`; nothing is tried before its time.
        #expect(await waitUntil { gate.requested.count == 1 && session.state == .disconnected })
        #expect(gate.requested == [.milliseconds(20)])
        #expect(factory.connectCount == 1)

        gate.releaseNext()  // fails (host unreachable); the second waits for 150 ms after the drop
        #expect(await waitUntil { gate.requested.count == 2 })
        #expect(gate.requested == [.milliseconds(20), .milliseconds(150)])
        #expect(factory.connectCount == 2)
        #expect(session.state == .disconnected)

        gate.releaseNext()  // fails (timeout); the third waits for 300 ms
        #expect(await waitUntil { gate.requested.count == 3 })
        #expect(gate.requested == [.milliseconds(20), .milliseconds(150), .milliseconds(300)])
        #expect(factory.connectCount == 3)
        #expect(session.connectionRestoredCount == 0)

        gate.releaseNext()  // succeeds
        #expect(await waitUntil { session.connectionRestoredCount == 1 })
        #expect(factory.connectCount == 4)
        #expect(session.state == .connected)

        // Nothing more after the success: no further wait, no further attempt.
        try await Task.sleep(for: .milliseconds(200))
        #expect(gate.requested.count == 3)
        #expect(factory.connectCount == 4)
        #expect(!(factory.lastConnection?.isClosed ?? true))
    }

    @Test func closeDuringBackoffStopsRetries() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.succeed, .fail(.hostUnreachable("k.example")))
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(20), autoReconnectBackoff: shortBackoff)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .disconnected })

        await manager.close(session.id)
        try await Task.sleep(for: .milliseconds(800))
        #expect(factory.connectCount == 2)
        #expect(manager.sessions.isEmpty)
    }

    @Test func manualReconnectDuringBackoffKeepsOneConnection() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.succeed, .fail(.hostUnreachable("k.example")))
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(20), autoReconnectBackoff: shortBackoff)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .disconnected })

        await session.reconnect()
        #expect(session.state == .connected)
        try await Task.sleep(for: .milliseconds(800))
        #expect(factory.connectCount == 3)
        #expect(factory.connections.count == 2)
        #expect(!factory.connections[1].isClosed)
        #expect(session.state == .connected)
        #expect(session.connectionRestoredCount == 0)
    }

    @Test func autoReconnectSkippedWhenDisallowed() async throws {
        // Disallowed before the drop: nothing is scheduled.
        do {
            let factory = FakeConnectionFactory()
            let manager = makeManager(factory, autoReconnectDelay: .zero)
            await manager.connect(keyServer(), forceNew: false)
            let session = try #require(manager.sessions.first)
            session.allowsAutoReconnect = false
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { session.state == .disconnected })
            try await Task.sleep(for: .milliseconds(200))
            #expect(factory.connectCount == 1)
            #expect(session.state == .disconnected)
        }
        // Disallowed during the delay: the scheduled attempt does not run.
        do {
            let factory = FakeConnectionFactory()
            let manager = makeManager(factory, autoReconnectDelay: .milliseconds(200))
            await manager.connect(keyServer(), forceNew: false)
            let session = try #require(manager.sessions.first)
            factory.lastConnection?.simulateDisconnect()
            #expect(await waitUntil { session.state == .disconnected })
            session.allowsAutoReconnect = false
            try await Task.sleep(for: .milliseconds(400))
            #expect(factory.connectCount == 1)
            #expect(session.state == .disconnected)
        }
    }

    @Test func closeDuringAutoReconnectDelayOpensNothing() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(200))
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })

        try await Task.sleep(for: .milliseconds(50))
        await manager.close(session.id)
        try await Task.sleep(for: .milliseconds(400))
        #expect(factory.connectCount == 1)
        #expect(manager.sessions.isEmpty)
    }

    @Test func manualReconnectDuringScheduledAutoKeepsOneConnection() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(200))
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })

        try await Task.sleep(for: .milliseconds(50))
        await session.reconnect()
        try await Task.sleep(for: .milliseconds(400))
        #expect(factory.connectCount == 2)
        #expect(factory.connections.count == 2)
        #expect(!factory.connections[1].isClosed)
        #expect(session.state == .connected)
    }

    @Test func autoReconnectDoesNotAskSecret() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.succeed, .fail(.authFailed))
        let store = InMemoryCredentialStore()
        let server = passwordServer()
        let manager = makeManager(factory, store: store, autoReconnectDelay: .zero)
        let script = SecretScript([("pw", false)])
        script.install(on: manager)
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        #expect(session.state == .connected)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { factory.connectCount == 2 && session.state == .disconnected })
        try await Task.sleep(for: .milliseconds(100))
        #expect(script.requests.count == 1)
        #expect(factory.receivedCredentials.map(\.password) == ["pw", "pw"]) // in-memory secret reused
        #expect(session.state == .disconnected)
    }

    @Test func manualReconnectUsesInMemorySecretWithoutAsking() async throws {
        let factory = FakeConnectionFactory()
        let server = passwordServer()
        let manager = makeManager(factory)
        let script = SecretScript([("pw", false)])
        script.install(on: manager)
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)

        factory.lastConnection?.simulateDisconnect()
        #expect(await waitUntil { session.state == .disconnected })
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(script.requests.count == 1)
        #expect(factory.receivedCredentials.map(\.password) == ["pw", "pw"])
    }

    @Test func closeClosesShellAndConnection() async throws {
        let factory = FakeConnectionFactory()
        let manager = makeManager(factory)
        await manager.connect(keyServer(), forceNew: false)
        let session = try #require(manager.sessions.first)
        let connection = try #require(factory.lastConnection)
        let shell = try await connection.openShell(cols: 80, rows: 24)
        session.shell = shell

        await manager.close(session.id)
        #expect(connection.isClosed)
        #expect(try #require(shell as? FakeShell).isClosed)
        #expect(session.shell == nil)
    }
}
