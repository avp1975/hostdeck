import Foundation
import HostdeckCore
import NIOCore
import NIOPosix
import Testing
@testable import HostdeckSSH

/// Connections through jump servers: the stand's sshd is the jump server, and the second sshd of
/// the stand (`hostdeck-it-sshd-inner`, reachable only on the stand's own network) the target.
@Suite("SSH jump servers", .english, .enabled(if: itEnabled), .serialized)
final class SSHJumpTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()
    let asker = QuestionAsker()

    deinit { knownHosts.remove() }

    private let accept: HostKeyDecision = { _, _ in true }

    /// The stand's sshd, as seen from this machine.
    private func bastion(_ auth: AuthKind = .password) -> Server {
        Server(name: "bastion", host: stand.host, port: stand.port, user: stand.user, auth: auth)
    }

    /// The inner sshd, by its name on the stand's network.
    private func inner(_ auth: AuthKind = .password, name: String = "inner") -> Server {
        Server(name: name, host: stand.innerHost, port: stand.innerPort, user: stand.user, auth: auth)
    }

    private var passwordCredentials: Credentials { Credentials(password: stand.password) }

    private func hop(_ server: Server, _ credentials: Credentials, decide: HostKeyDecision? = nil) -> ConnectionHop {
        ConnectionHop(server: server, credentials: credentials, decide: decide ?? accept)
    }

    private func open(
        _ target: Server, _ credentials: Credentials, via jumps: [ConnectionHop],
        decide: HostKeyDecision? = nil
    ) async throws(RemoteError) -> SSHConnection {
        try await SSHConnection.open(server: target, credentials: credentials, via: jumps,
                                     knownHosts: knownHosts.store, decide: decide ?? accept)
    }

    private func hostname(_ connection: SSHConnection) async throws -> String {
        let output = try await connection.client.executeCommand("hostname")
        return String(buffer: output).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: Sign-in methods per link

    @Test func passwordJumpKeyTarget() async throws {
        let target = inner(.keyFile(path: resolvePath(stand.keyPath).path))
        let factory: ConnectionFactory = SSHConnectionFactory()
        let opened = try await factory.connect(
            target, credentials: Credentials(), via: [hop(bastion(), passwordCredentials)],
            knownHosts: knownHosts.store, decide: accept)
        let connection = try #require(opened as? SSHConnection)
        #expect(try await hostname(connection) == stand.innerHost)
        // Files and the terminal work through the jump server as usual.
        #expect(try await connection.fileSystem().list("/").contains { $0.name == "config" })
        let shell = try await connection.openShell(cols: 80, rows: 24)
        let output = ShellOutput(shell.output)
        try await shell.write(Array("echo HOSTDECK_$((40+2))\n".utf8))
        #expect(await output.wait { $0.text.contains("HOSTDECK_42") })
        await shell.close()
        // Nothing of the chain runs on a loop of its own.
        let shared = Array(MultiThreadedEventLoopGroup.singleton.makeIterator())
        #expect(connection.dedicatedLoop == nil)
        #expect(shared.contains { $0 === connection.eventLoop })
        await connection.close()
    }

    @Test func keyJumpAgentTarget() async throws {
        let agent = try TestAgent()
        let socket = try agent.start()
        try agent.add(resolvePath(stand.keyPath).path, socket: socket)
        let shared = Array(MultiThreadedEventLoopGroup.singleton.makeIterator())

        var connection: SSHConnection? = try await open(
            inner(.agent(publicKey: nil)), Credentials(agentSocketPath: socket),
            via: [hop(bastion(.keyFile(path: resolvePath(stand.rsaKeyPath).path)), Credentials())])
        #expect(try await hostname(#require(connection)) == stand.innerHost)
        weak let released = connection?.dedicatedLoop
        do {
            let jump = try #require(connection?.jumps.first)
            let loop = try #require(released)
            // The whole chain — the jump server's TCP connection and the target's channel over
            // it — runs on the one dedicated loop, which every link holds.
            #expect(jump.dedicatedLoop === loop)
            #expect(loop.group.makeIterator().contains { $0 === jump.eventLoop })
            #expect(jump.eventLoop === connection?.eventLoop)
            #expect(!shared.contains { $0 === jump.eventLoop })
        }

        await connection?.close()
        connection = nil
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(released == nil)
    }

    @Test func chainOfTwo() async throws {
        // This machine → bastion (the stand) → inner → the stand again, by its name inside.
        let target = Server(name: "outer-again", host: "hostdeck-it-sshd", port: stand.innerPort, user: stand.user)
        let connection = try await open(target, passwordCredentials, via: [
            hop(bastion(), passwordCredentials),
            hop(inner(.keyFile(path: resolvePath(stand.ecdsaKeyPath).path)), Credentials()),
        ])
        #expect(connection.jumps.count == 2)
        #expect(try await hostname(connection.jumps[1]) == stand.innerHost)
        let entries = try await connection.fileSystem().list("/config/fixtures")
        #expect(entries.contains { $0.name == "my file.txt" })
        await connection.close()
    }

    @Test func targetNameResolvedOnJump() async throws {
        // The name does not resolve here…
        await #expect(throws: RemoteError.hostUnreachable(stand.innerHost)) {
            try await self.open(self.inner(), self.passwordCredentials, via: [])
        }
        // …but does on the jump server.
        let connection = try await open(inner(), passwordCredentials, via: [hop(bastion(), passwordCredentials)])
        #expect(try await hostname(connection) == stand.innerHost)
        await connection.close()
        // A name the jump server cannot reach either is the target's error.
        let nowhere = Server(name: "nowhere", host: "nowhere.invalid", port: 22, user: stand.user)
        await #expect(throws: RemoteError.hostUnreachable("nowhere.invalid")) {
            try await self.open(nowhere, self.passwordCredentials, via: [self.hop(self.bastion(), self.passwordCredentials)])
        }
    }

    // MARK: Errors and host keys

    @Test func jumpAuthFailureNamesJump() async throws {
        let jump = bastion()
        let error = await #expect(throws: RemoteError.self) {
            try await self.open(self.inner(), self.passwordCredentials,
                                via: [self.hop(jump, Credentials(password: "definitely-wrong"))])
        }
        #expect(error == .jumpFailed(name: "bastion", serverID: jump.id, reason: .authFailed))
        #expect(error?.userMessage == "Couldn't connect to the jump server “bastion”: Incorrect user name or password.")

        // A wrong password of the target is the target's own error.
        await #expect(throws: RemoteError.authFailed) {
            try await self.open(self.inner(), Credentials(password: "definitely-wrong"),
                                via: [self.hop(jump, self.passwordCredentials)])
        }
        // In a chain the failing link is named, here the second jump server.
        let second = inner(name: "middle")
        let target = Server(name: "outer-again", host: "hostdeck-it-sshd", port: stand.innerPort, user: stand.user)
        await #expect(throws: RemoteError.jumpFailed(name: "middle", serverID: second.id, reason: .authFailed)) {
            try await self.open(target, self.passwordCredentials, via: [
                self.hop(jump, self.passwordCredentials), self.hop(second, Credentials(password: "definitely-wrong")),
            ])
        }
    }

    @Test func forwardingRefusedNamesJump() async throws {
        // The stand's sftponly user may sign in but not forward (AllowTcpForwarding no).
        let jump = Server(name: "no-forwarding", host: stand.host, port: stand.port, user: stand.sftpOnlyUser)
        let error = await #expect(throws: RemoteError.self) {
            try await self.open(self.inner(), self.passwordCredentials,
                                via: [self.hop(jump, Credentials(password: self.stand.sftpOnlyPassword))])
        }
        #expect(error == .jumpFailed(
            name: "no-forwarding", serverID: jump.id,
            reason: .other("The server does not allow connections through it (AllowTcpForwarding).")))
    }

    @Test func hostKeyAskedPerLink() async throws {
        let jumpKeys = Recorder<HostKey>(), targetKeys = Recorder<HostKey>()
        let connection = try await open(
            inner(), passwordCredentials,
            via: [hop(bastion(), passwordCredentials, decide: { _, key in jumpKeys.append(key); return true })],
            decide: { _, key in targetKeys.append(key); return true })
        await connection.close()
        #expect(jumpKeys.count == 1)
        #expect(targetKeys.count == 1)
        let jumpKey = try #require(jumpKeys.all.first), targetKey = try #require(targetKeys.all.first)
        #expect(jumpKey != targetKey)
        // Each key is saved for its own server.
        #expect(knownHosts.store.check(host: stand.host, port: stand.port, key: jumpKey) == .trusted)
        #expect(knownHosts.store.check(host: stand.innerHost, port: stand.innerPort, key: targetKey) == .trusted)

        // Refusing the target's key stops at the target, after the jump server was accepted.
        let scratch = TempKnownHosts()
        defer { scratch.remove() }
        await #expect(throws: RemoteError.hostKeyRejected) {
            try await SSHConnection.open(
                server: self.inner(), credentials: self.passwordCredentials,
                via: [self.hop(self.bastion(), self.passwordCredentials)],
                knownHosts: scratch.store, decide: { _, _ in false })
        }
        // Refusing the jump server's key is the jump server's error.
        let fresh = TempKnownHosts()
        defer { fresh.remove() }
        let jump = bastion()
        await #expect(throws: RemoteError.jumpFailed(name: "bastion", serverID: jump.id, reason: .hostKeyRejected)) {
            try await SSHConnection.open(
                server: self.inner(), credentials: self.passwordCredentials,
                via: [self.hop(jump, self.passwordCredentials, decide: { _, _ in false })],
                knownHosts: fresh.store, decide: self.accept)
        }
    }

    // MARK: A jump server that asks questions

    /// The stand's sshd with one-time codes, as a jump server: its user asks for the password and a
    /// code, and the saved password answers the first.
    private func codeJump() -> Server {
        Server(name: "code-jump", host: stand.twoFactorHost, port: stand.twoFactorPort, user: "pwcode")
    }

    @Test func jumpServerAsksForCode() async throws {
        // The question is the jump link's own: the target's credentials have an asker of their own,
        // and it must stay unasked.
        let targetAsker = QuestionAsker()
        let jumpCredentials = Credentials(password: stand.pwcodePassword, questions: asker.questions)
        let target = inner(), store = knownHosts.store
        let credentials = Credentials(password: stand.password, questions: targetAsker.questions)
        let jumps = [hop(codeJump(), jumpCredentials)], accept = self.accept
        let opening = Task {
            try await SSHConnection.open(server: target, credentials: credentials, via: jumps,
                                         knownHosts: store, decide: accept)
        }
        try await eventually { asker.asked.count == 1 }
        #expect(asker.asked.all[0].prompts[0].text.lowercased().contains("code"))
        try await asker.answer([TOTP.code(base32Secret: stand.twoFactorSecret)])
        let connection = try await opening.value
        #expect(connection.signInNeededAnswer)
        #expect(asker.asked.count == 1)
        #expect(targetAsker.asked.count == 0)
        #expect(targetAsker.waiting.count == 0)
        #expect(try await hostname(connection) == stand.innerHost)
        #expect(asker.waiting.all.contains(true))
        #expect(asker.waiting.all.last == false)
        await connection.close()
    }

    @Test func jumpServerAsksButNobodyCanAnswer() async throws {
        let jump = codeJump()
        let error = await #expect(throws: RemoteError.self) {
            try await self.open(self.inner(), self.passwordCredentials,
                                via: [self.hop(jump, Credentials(password: self.stand.pwcodePassword))])
        }
        #expect(error == .jumpFailed(name: "code-jump", serverID: jump.id, reason: .signInNeedsAnswer))
    }

    /// The jump server's password changed: the connection says whose it was.
    @Test func jumpServerTakesAnotherPassword() async throws {
        let jump = Server(name: "late-jump", host: stand.twoFactorHost, port: stand.twoFactorPort, user: "pwlate")
        let jumps = [hop(jump, Credentials(password: "old password", questions: asker.questions))]
        let target = inner(), credentials = passwordCredentials, store = knownHosts.store, accept = self.accept
        let opening = Task {
            try await SSHConnection.open(server: target, credentials: credentials, via: jumps,
                                         knownHosts: store, decide: accept)
        }
        let code = TOTP.code(base32Secret: stand.twoFactorSecret)
        for answer in [code, code, stand.pwlatePassword, code] { try await asker.answer([answer]) }
        let connection = try await opening.value
        #expect(connection.savedPasswordsRefused == [jump.id])
        await connection.close()
    }

    /// The target ends a sign-in after 5 seconds; behind a jump server only the end of its
    /// output is heard.
    @Test func targetGivesUpWhileAsking() async throws {
        let target = Server(name: "impatient", host: stand.twoFactorInnerHost, port: stand.twoFactorGracePort, user: "pwcode")
        let credentials = Credentials(password: stand.pwcodePassword, questions: asker.questions)
        let jumps = [hop(bastion(), passwordCredentials)], store = knownHosts.store, accept = self.accept
        let ended = Recorder<RemoteError?>()
        let opening = Task {
            do throws(RemoteError) {
                let connection = try await SSHConnection.open(server: target, credentials: credentials, via: jumps,
                                                              knownHosts: store, decide: accept)
                await connection.close()
                ended.append(nil)
            } catch {
                ended.append(error)
            }
        }
        defer { opening.cancel() }
        try await eventually { asker.asked.count == 1 }
        // Within the five seconds and some more.
        for _ in 0..<100 where ended.count == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(ended.all == [.answerTimedOut])
        try await eventually { asker.withdrawn.count == 1 }
        try await asker.answer(["too late"])
    }

    // MARK: Lifetime

    @Test func closeClosesJump() async throws {
        let connection = try await open(inner(), passwordCredentials, via: [hop(bastion(), passwordCredentials)])
        let disconnects = Recorder<Bool>()
        connection.setOnDisconnect { disconnects.append(true) }
        let jump = try #require(connection.jumps.first)
        #expect(jump.channel.isActive)
        await connection.close()
        try await waitUntil { !jump.channel.isActive }
        #expect(!jump.channel.isActive)
        #expect(!connection.channel.isActive)
        try await Task.sleep(for: .milliseconds(200))
        #expect(disconnects.count == 0)
    }

    @Test func jumpDropDisconnectsTarget() async throws {
        let connection = try await open(inner(), passwordCredentials, via: [hop(bastion(), passwordCredentials)])
        let disconnects = Recorder<Bool>()
        connection.setOnDisconnect { disconnects.append(true) }
        let jump = try #require(connection.jumps.first)
        // The jump server's connection goes away without the target being closed.
        try await jump.channel.close()
        try await waitUntil { disconnects.count > 0 }
        #expect(disconnects.count == 1)
        #expect(!connection.channel.isActive)
        await connection.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(disconnects.count == 1)
    }
}
