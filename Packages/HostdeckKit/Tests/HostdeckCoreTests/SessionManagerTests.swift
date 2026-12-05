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
        await task.value
        #expect(manager.sessions[0].state == .connected)
    }

    @Test func closeWhileConnectingOpensNothing() async throws {
        let factory = FakeConnectionFactory()
        factory.connectDelay = .seconds(5)
        let manager = makeManager(factory)
        let task = Task { await manager.connect(keyServer(), forceNew: false) }
        #expect(await waitUntil { manager.sessions.count == 1 })
        await manager.close(manager.sessions[0].id)
        await task.value
        #expect(manager.sessions.isEmpty)
        #expect(factory.connections.isEmpty)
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
        let script = SecretScript([("other", true)])
        script.install(on: manager)
        let server = Server(name: "ag", host: "ag.example", user: "u", auth: .agent(publicKey: nil))

        await manager.connect(server, forceNew: false)
        #expect(script.requests.isEmpty)
        #expect(factory.connectCount == 1)
        #expect(manager.sessions.first?.state == .failed(error))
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

    /// Steps the automatic attempts by hand: each wait for an attempt's time is recorded and
    /// held until the test releases it, so the order "wait for its time, then try" is checked
    /// without wall-clock windows (which failed under a fully loaded parallel `swift test`).
    @MainActor private final class ReconnectGate {
        /// The times (after the drop) that the attempts have waited for so far.
        private(set) var requested: [Duration] = []
        private var released = 0

        func wait(_ time: Duration) async throws {
            requested.append(time)
            let index = requested.count
            while released < index { try await Task.sleep(for: .milliseconds(1)) }
        }

        func releaseNext() { released += 1 }
    }

    @Test func autoReconnectRetriesWithBackoff() async throws {
        let factory = FakeConnectionFactory()
        factory.script(.succeed, .fail(.hostUnreachable("k.example")), .fail(.timeout), .succeed)
        let manager = makeManager(factory, autoReconnectDelay: .milliseconds(20), autoReconnectBackoff: shortBackoff)
        let gate = ReconnectGate()
        manager.autoReconnectWait = { time, _ in try await gate.wait(time) }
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
