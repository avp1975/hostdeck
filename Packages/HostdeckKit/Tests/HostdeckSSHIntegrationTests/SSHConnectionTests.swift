import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// Host key and authentication behaviour of `SSHConnection.open` against the stand.
@Suite("SSHConnection", .english, .enabled(if: itEnabled), .serialized)
final class SSHConnectionTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private func open(
        _ server: Server,
        _ credentials: Credentials,
        store: KnownHostsStore? = nil,
        decide: @escaping HostKeyDecision = { _, _ in true },
        timeout: Duration = .seconds(15),
        authAttempted: (@Sendable () -> Void)? = nil
    ) async throws(RemoteError) -> SSHConnection {
        try await SSHConnection.open(
            server: server, credentials: credentials, knownHosts: store ?? knownHosts.store,
            decide: decide, timeout: timeout, authAttempted: authAttempted)
    }

    /// The stand's host key, captured without authenticating (the key is rejected).
    private func standHostKey() async throws -> HostKey {
        let scratch = TempKnownHosts()
        defer { scratch.remove() }
        let seen = Recorder<HostKey>()
        _ = try? await open(stand.server(), Credentials(password: stand.password), store: scratch.store,
                            decide: { _, key in seen.append(key); return false })
        return try #require(seen.all.first)
    }

    /// A syntactically valid key blob of the same algorithm with random key material.
    private func fakeKey(like key: HostKey) -> HostKey {
        var blob = Data()
        func string(_ bytes: Data) {
            withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { blob.append(contentsOf: $0) }
            blob.append(bytes)
        }
        string(Data(key.algorithm.utf8))
        string(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
        return HostKey(algorithm: key.algorithm, base64: blob.base64EncodedString())
    }

    private var knownHostsName: String { "[\(stand.host)]:\(stand.port)" }

    // MARK: Authentication

    @Test func passwordAuthSucceeds() async throws {
        let connection = try await open(stand.server(), Credentials(password: stand.password))
        await connection.close()
    }

    @Test func wrongPasswordIsAuthFailed() async {
        let asker = QuestionAsker()
        await #expect(throws: RemoteError.authFailed) {
            try await self.open(self.stand.server(),
                                Credentials(password: "definitely-wrong", questions: asker.questions))
        }
        #expect(asker.asked.count == 0)
        // With nobody to ask, the server's questions stay unseen, so the password is not blamed.
        await #expect(throws: RemoteError.signInNeedsAnswer) {
            try await self.open(self.stand.server(), Credentials(password: "definitely-wrong"))
        }
    }

    @Test func keyAuthSucceeds() async throws {
        let connection = try await open(stand.keyServer(stand.keyPath), Credentials())
        await connection.close()
    }

    @Test func keyNotAuthorizedForUserIsKeyRejected() async {
        // `sftponly` has no authorized_keys: the server offers publickey but refuses this key.
        let path = resolvePath(stand.keyPath).path
        let server = Server(name: "stand", host: stand.host, port: stand.port, user: stand.sftpOnlyUser,
                            auth: .keyFile(path: path))
        do {
            let connection = try await open(server, Credentials())
            await connection.close()
            Issue.record("logged in with a key that is not authorized")
        } catch {
            #expect(error.userMessage == "The server did not accept the key \(path) for user \(stand.sftpOnlyUser).")
        }
    }

    @Test func rsaKeyAuthSucceeds() async throws {
        let connection = try await open(stand.keyServer(stand.rsaKeyPath), Credentials())
        await connection.close()
    }

    @Test(arguments: [0, 1, 2])
    func connectsWithECDSAKey(curve: Int) async throws {
        let path = [stand.ecdsaKeyPath, stand.ecdsa384KeyPath, stand.ecdsa521KeyPath][curve]
        let connection = try await open(stand.keyServer(path), Credentials())
        let items = try await connection.fileSystem().list("/config/fixtures")
        #expect(items.contains { $0.name == "sub" })
        await connection.close()
    }

    @Test func encryptedKeyWithoutPassphraseIsPassphraseRequired() async {
        let asked = Recorder<HostKeyCheck>()
        await #expect(throws: RemoteError.passphraseRequired) {
            try await self.open(self.stand.keyServer(self.stand.encKeyPath), Credentials(),
                                decide: { check, _ in asked.append(check); return true })
        }
        #expect(asked.count == 0, "the key must be checked before any network activity")
    }

    @Test func encryptedKeyWrongPassphraseIsWrongPassphrase() async {
        await #expect(throws: RemoteError.wrongPassphrase) {
            try await self.open(self.stand.keyServer(self.stand.encKeyPath), Credentials(passphrase: "wrong phrase"))
        }
    }

    @Test func encryptedKeyWithPassphraseSucceeds() async throws {
        let connection = try await open(stand.keyServer(stand.encKeyPath),
                                        Credentials(passphrase: stand.encKeyPassphrase))
        await connection.close()
    }

    // MARK: Network

    @Test func unreachablePortIsHostUnreachable() async {
        let server = Server(host: "127.0.0.1", port: 1, user: stand.user)
        await #expect(throws: RemoteError.hostUnreachable("127.0.0.1")) {
            try await self.open(server, Credentials(password: self.stand.password))
        }
    }

    @Test func silentServerIsTimeout() async throws {
        let silent = try await SilentTCPServer.start()
        let server = Server(host: "127.0.0.1", port: silent.port, user: stand.user)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: RemoteError.timeout) {
            try await self.open(server, Credentials(password: self.stand.password), timeout: .seconds(1))
        }
        #expect(clock.now - start < .seconds(3))
        await silent.stop()
    }

    @Test func userThinkTimeDoesNotCountTowardsTimeout() async throws {
        // Longer than the timeout and than Citadel's own 10 s login timer (not used on our path).
        let connection = try await open(stand.server(), Credentials(password: stand.password),
                                        decide: { _, _ in
                                            try? await Task.sleep(for: .seconds(11))
                                            return true
                                        },
                                        timeout: .seconds(2))
        await connection.close()
    }

    @Test func cancelDuringConnectReturnsPromptly() async throws {
        // TEST-NET-1 (RFC 5737): not routed, so the TCP connect hangs until it is aborted.
        let server = Server(host: "192.0.2.1", port: 22, user: stand.user)
        let store = knownHosts.store, password = stand.password
        let task = Task {
            try await SSHConnection.open(server: server, credentials: Credentials(password: password),
                                         knownHosts: store, decide: { _, _ in true }, timeout: .seconds(15))
        }
        try await Task.sleep(for: .milliseconds(300))
        let clock = ContinuousClock()
        let start = clock.now
        task.cancel()
        let result = await task.result
        let elapsed = clock.now - start
        guard case .failure(let error) = result else {
            Issue.record("connected to a black-holed address?")
            return
        }
        #expect(error as? RemoteError == .cancelled)
        #expect(elapsed < .seconds(1))
    }

    // MARK: Host key

    @Test func unknownHostAsksBeforeAuthAndTrusts() async throws {
        let attempts = Recorder<Bool>()
        let asked = Recorder<HostKeyCheck>()
        let attemptsWhenAsked = Recorder<Int>()
        let connection = try await open(
            stand.server(), Credentials(password: stand.password),
            decide: { check, _ in
                asked.append(check)
                attemptsWhenAsked.append(attempts.count)
                return true
            },
            authAttempted: { attempts.append(true) })
        await connection.close()

        #expect(asked.count == 1)
        guard case .unknown? = asked.all.first else {
            Issue.record("expected .unknown, got \(String(describing: asked.all.first))")
            return
        }
        #expect(attemptsWhenAsked.all == [0], "decide must run before any authentication attempt")
        #expect(attempts.count >= 1)

        let askedAgain = Recorder<HostKeyCheck>()
        let second = try await open(stand.server(), Credentials(password: stand.password),
                                    decide: { check, _ in askedAgain.append(check); return false })
        await second.close()
        #expect(askedAgain.count == 0, "an accepted key is trusted on the next connection")
    }

    @Test func rejectedHostKeyFailsWithoutAuth() async {
        let attempts = Recorder<Bool>()
        await #expect(throws: RemoteError.hostKeyRejected) {
            try await self.open(self.stand.server(), Credentials(password: self.stand.password),
                                decide: { _, _ in false },
                                authAttempted: { attempts.append(true) })
        }
        #expect(attempts.count == 0)
        #expect(!FileManager.default.fileExists(atPath: knownHosts.appFile.path), "a rejected key is not saved")
    }

    @Test func mismatchedHostKeyAsksAndAcceptancePersists() async throws {
        let real = try await standHostKey()
        let fake = fakeKey(like: real)
        try knownHosts.write("\(knownHostsName) \(fake.algorithm) \(fake.base64)\n", to: knownHosts.appFile)

        let asked = Recorder<HostKeyCheck>()
        let connection = try await open(stand.server(), Credentials(password: stand.password),
                                        decide: { check, _ in asked.append(check); return true })
        await connection.close()
        #expect(asked.all == [.mismatch(expected: fake.fingerprintSHA256, got: real.fingerprintSHA256)])

        let askedAgain = Recorder<HostKeyCheck>()
        let second = try await open(stand.server(), Credentials(password: stand.password),
                                    decide: { check, _ in askedAgain.append(check); return false })
        await second.close()
        #expect(askedAgain.count == 0)
    }

    @Test func revokedHostKeyBlocksWithoutAsking() async throws {
        let real = try await standHostKey()
        try knownHosts.write("@revoked \(knownHostsName) \(real.algorithm) \(real.base64)\n", to: knownHosts.userFile)

        let asked = Recorder<HostKeyCheck>()
        let attempts = Recorder<Bool>()
        await #expect(throws: RemoteError.hostKeyRevoked(fingerprint: real.fingerprintSHA256)) {
            try await self.open(self.stand.server(), Credentials(password: self.stand.password),
                                decide: { check, _ in asked.append(check); return true },
                                authAttempted: { attempts.append(true) })
        }
        #expect(asked.count == 0)
        #expect(attempts.count == 0)
    }

    // MARK: Lifecycle

    @Test func closeIsIdempotentAndDoesNotReportDisconnect() async throws {
        let connection = try await open(stand.server(), Credentials(password: stand.password))
        let disconnects = Recorder<Bool>()
        connection.setOnDisconnect { disconnects.append(true) }
        await connection.close()
        await connection.close()
        try await Task.sleep(for: .milliseconds(300))
        #expect(disconnects.count == 0)
    }

    @Test func serverSideDisconnectIsReportedOnce() async throws {
        let connection = try await open(stand.server(), Credentials(password: stand.password))
        let disconnects = Recorder<Bool>()
        connection.setOnDisconnect { disconnects.append(true) }
        // Kill this login's sshd session process from the server side.
        _ = try? await connection.client.executeCommand("kill -9 $PPID")
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while disconnects.count == 0, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        await connection.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(disconnects.count == 1)
    }
}
