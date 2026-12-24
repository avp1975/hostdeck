import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// Tabs on servers that ask questions while signing in: what happens to the passwords, who is
/// asked, and when a tab reconnects by itself.
@MainActor @Suite(.english) struct SessionSignInTests {
    private let code = ServerQuestion(
        message: "", prompts: [.init(text: "Verification code:", isVisible: false)], isRetry: false)

    private func key(_ server: Server) -> CredentialKey {
        CredentialKey(serverID: server.id, kind: .password, identity: server.identity)
    }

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

    private func failed(_ jump: Server, _ reason: RemoteError) -> RemoteError {
        .jumpFailed(name: jump.displayName, serverID: jump.id, reason: reason)
    }

    /// A connected tab of a server with a saved password, and what is needed to drive it.
    private struct Stand {
        let factory = FakeConnectionFactory()
        let store = InMemoryCredentialStore()
        let gate = ReconnectGate()
        let secrets: SecretScript
        let manager: SessionManager
        let server: Server

        @MainActor init(_ server: Server = passwordServer(), saved: String? = "saved",
                        answers: [(value: String, remember: Bool)?] = []) throws {
            self.server = server
            manager = makeManager(factory, store: store)
            secrets = SecretScript(answers)
            secrets.install(on: manager)
            gate.install(on: manager)
            if let saved {
                try store.setSecret(saved, for: CredentialKey(
                    serverID: server.id, kind: .password, identity: server.identity))
            }
        }

        /// Opens a new tab.
        @MainActor @discardableResult func connect() async throws -> Session {
            await manager.connect(server, forceNew: true)
            return try #require(manager.sessions.last)
        }

        var passwords: [String?] { factory.receivedCredentials.map(\.password) }
    }

    /// Drops the tab's connection and waits for the tab to notice.
    private func drop(_ session: Session, _ factory: FakeConnectionFactory) async {
        factory.lastConnection?.simulateDisconnect()
        #expect(await eventually { session.state == .disconnected })
    }

    /// `waitUntil` with room for a fully loaded parallel `swift test`, whose start alone can hold
    /// the main actor for several seconds.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        await waitUntil(timeout: .seconds(60), condition)
    }

    // MARK: Stored passwords

    @Test(arguments: [RemoteError.answerRefused, .signInRefused, .answerTimedOut, .signInNeedsAnswer])
    func wrongCodeKeepsTheStoredPassword(_ error: RemoteError) async throws {
        let stand = try Stand()
        stand.factory.script(.fail(error))
        let session = try await stand.connect()
        #expect(session.state == .failed(error))
        #expect(try stand.store.secret(key(stand.server)) == "saved")
        #expect(stand.secrets.requests.isEmpty)
        #expect(stand.factory.connectCount == 1)
    }

    @Test func wrongPasswordStillDeletesIt() async throws {
        let stand = try Stand(answers: [("new", false)])
        stand.factory.script(.fail(.authFailed))
        let session = try await stand.connect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests == [.password(server: stand.server, retry: true)])
        #expect(try stand.store.secret(key(stand.server)) == nil)
        #expect(stand.passwords == ["saved", "new"])
    }

    /// A password typed without "remember" lives only in the tab: these errors leave it there.
    @Test(arguments: [RemoteError.answerTimedOut, .signInNeedsAnswer])
    func theTabsOwnPasswordSurvivesAMissedAnswer(_ error: RemoteError) async throws {
        let stand = try Stand(saved: nil, answers: [("typed", false)])
        let session = try await stand.connect()
        session.allowsAutoReconnect = false
        await drop(session, stand.factory)
        stand.factory.script(.fail(error))
        await session.reconnect()
        #expect(session.state == .failed(error))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests.count == 1)
        #expect(stand.passwords == ["typed", "typed", "typed"])
    }

    @Test(arguments: [RemoteError.answerRefused, .signInRefused, .answerTimedOut, .signInNeedsAnswer])
    func aTypedPasswordIsNotSavedWhenTheAnswerFails(_ error: RemoteError) async throws {
        let stand = try Stand(saved: nil, answers: [("typed", true)])
        stand.factory.script(.fail(error))
        try await stand.connect()
        #expect(try stand.store.secret(key(stand.server)) == nil)
    }

    // MARK: A refused answer puts the password in doubt

    @Test(arguments: [RemoteError.answerRefused, .signInRefused])
    func passwordIsAskedAfterARefusedAnswer(_ refusal: RemoteError) async throws {
        let stand = try Stand(answers: [("typed", true), ("unused", false)])
        stand.factory.script(.fail(refusal))
        let first = try await stand.connect()
        #expect(stand.secrets.requests.isEmpty)

        // Another tab of the server asks too, and does not claim that the password was wrong.
        let second = try await stand.connect()
        #expect(stand.secrets.requests == [.password(server: stand.server, retry: false)])
        #expect(stand.passwords == ["saved", "typed"])
        #expect(second.state == .connected)
        #expect(try stand.store.secret(key(stand.server)) == "typed")

        // It signed in: nothing is in doubt any more.
        await first.reconnect()
        #expect(first.state == .connected)
        #expect(stand.secrets.requests.count == 1)
        #expect(stand.passwords == ["saved", "typed", "typed"])
    }

    @Test func changedPasswordIsNotAskedAfterARefusedAnswer() async throws {
        let stand = try Stand(answers: [("unused", false)])
        stand.factory.script(.fail(.answerRefused))
        let session = try await stand.connect()
        try stand.store.setSecret("changed", for: key(stand.server))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests.isEmpty)
        #expect(stand.passwords == ["saved", "changed"])
    }

    @Test func cancellingTheDoubtfulPasswordsPromptKeepsTheDoubt() async throws {
        let stand = try Stand(answers: [nil, ("typed", false)])
        stand.factory.script(.fail(.answerRefused))
        let session = try await stand.connect()
        await session.reconnect()
        #expect(session.state == .failed(.answerRefused))
        #expect(stand.factory.connectCount == 1)
        await session.reconnect()
        #expect(stand.secrets.requests.count == 2)
        #expect(stand.passwords == ["saved", "typed"])
        #expect(session.state == .connected)
    }

    /// The same password typed again is used; another refusal puts it in doubt again.
    @Test func aPasswordRefusedAgainIsAskedAgain() async throws {
        let stand = try Stand(answers: [("saved", false), ("typed", false)])
        stand.factory.script(.fail(.answerRefused), .fail(.answerRefused))
        let session = try await stand.connect()
        await session.reconnect()
        #expect(session.state == .failed(.answerRefused))
        await session.reconnect()
        #expect(session.state == .connected)
        let request = SecretRequest.password(server: stand.server, retry: false)
        #expect(stand.secrets.requests == [request, request])
        #expect(stand.passwords == ["saved", "saved", "typed"])
        #expect(try stand.store.secret(key(stand.server)) == "saved")
    }

    /// Typing ends the doubt even if that attempt fails for another reason.
    @Test func typingAPasswordEndsTheDoubt() async throws {
        let stand = try Stand(answers: [("saved", false), ("unused", false)])
        stand.factory.script(.fail(.answerRefused), .fail(.timeout))
        let session = try await stand.connect()
        await session.reconnect()
        #expect(session.state == .failed(.timeout))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests.count == 1)
        #expect(stand.passwords == ["saved", "saved", "saved"])
    }

    /// Found wrong after all, the password is deleted; the same one saved anew is used as usual.
    @Test func deletingThePasswordEndsTheDoubt() async throws {
        let stand = try Stand(answers: [("unused", false)])
        let connected = try await stand.connect()
        let connection = stand.factory.lastConnection
        stand.factory.script(.fail(.answerRefused), .fail(.authFailed))
        let refused = try await stand.connect()
        connection?.simulateDisconnect()
        stand.gate.releaseNext()
        #expect(await eventually { stand.gate.requested.count == 2 && connected.state == .disconnected })
        #expect(try stand.store.secret(key(stand.server)) == nil)

        try stand.store.setSecret("saved", for: key(stand.server))
        await refused.reconnect()
        #expect(refused.state == .connected)
        #expect(stand.secrets.requests.isEmpty)
    }

    /// Another password being refused too says nothing in favour of the stored one.
    @Test func theStoredPasswordStaysInDoubtWhenATypedOneIsRefused() async throws {
        let stand = try Stand(saved: "stale", answers: [("right", true), ("right", true)])
        stand.factory.script(.fail(.answerRefused), .fail(.answerRefused))
        let session = try await stand.connect()
        await session.reconnect()
        #expect(session.state == .failed(.answerRefused))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests.count == 2)
        #expect(stand.passwords == ["stale", "right", "right"])
        #expect(try stand.store.secret(key(stand.server)) == "right")
    }

    @Test func theStoredPasswordStaysInDoubtWhenAnotherOneSignsIn() async throws {
        let stand = try Stand(saved: "stale", answers: [("right", false), ("right", false), ("right", false)])
        stand.factory.script(.fail(.answerRefused))
        try await stand.connect()
        for tab in 1...3 {
            #expect(try await stand.connect().state == .connected)
            #expect(stand.secrets.requests.count == tab)
        }
        #expect(stand.passwords == ["stale", "right", "right", "right"])
        #expect(try stand.store.secret(key(stand.server)) == "stale")
    }

    /// A connected and dropped tab that holds "stale" in memory, refused once since.
    private func tabWithADoubtfulPassword(_ stand: Stand) async throws -> Session {
        let session = try await stand.connect()
        session.allowsAutoReconnect = false
        await drop(session, stand.factory)
        stand.factory.script(.fail(.answerRefused))
        await session.reconnect()
        #expect(session.state == .failed(.answerRefused))
        return session
    }

    @Test func aTabTakesThePasswordSavedInAnotherTab() async throws {
        let stand = try Stand(saved: "stale", answers: [("right", true), ("unused", false)])
        let first = try await tabWithADoubtfulPassword(stand)
        #expect(try await stand.connect().state == .connected)
        await first.reconnect()
        #expect(first.state == .connected)
        #expect(stand.secrets.requests.count == 1)
        #expect(stand.passwords == ["stale", "stale", "right", "right"])
    }

    @Test func aTabTakesThePasswordChangedInTheServerForm() async throws {
        let stand = try Stand(saved: "stale", answers: [("unused", false)])
        let session = try await tabWithADoubtfulPassword(stand)
        try stand.store.setSecret("changed", for: key(stand.server))
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests.isEmpty)
        #expect(stand.passwords == ["stale", "stale", "changed"])
    }

    @Test func aTabAsksWhenItsOwnAndTheStoredPasswordAreInDoubt() async throws {
        let stand = try Stand(saved: "stale", answers: [("typed", false)])
        let session = try await tabWithADoubtfulPassword(stand)
        try stand.store.setSecret("changed", for: key(stand.server))
        stand.factory.script(.fail(.answerRefused))
        await session.reconnect()
        #expect(stand.secrets.requests.isEmpty)
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests == [.password(server: stand.server, retry: false)])
        #expect(stand.passwords == ["stale", "stale", "changed", "typed"])
    }

    /// Two tabs can hold different passwords of one server, and both can be in doubt.
    @Test func everyTabsPasswordIsDoubtedByItself() async throws {
        let stand = try Stand(saved: nil, answers: [("one", false), ("two", false), ("1", false)])
        let first = try await stand.connect()
        first.allowsAutoReconnect = false
        await drop(first, stand.factory)
        let second = try await stand.connect()
        second.allowsAutoReconnect = false
        await drop(second, stand.factory)
        stand.factory.script(.fail(.answerRefused), .fail(.answerRefused))
        await first.reconnect()
        await second.reconnect()
        #expect(stand.passwords == ["one", "two", "one", "two"])
        await first.reconnect()
        #expect(stand.secrets.requests.count == 3)
        #expect(stand.passwords.last == "1")
    }

    /// The first password was wrong; about the second nobody knows, so its prompt does not say so.
    @Test func aRefusedAnswerAfterAWrongPasswordIsNotCalledWrong() async throws {
        let stand = try Stand(answers: [("second", false), ("third", false)])
        stand.factory.script(.fail(.authFailed), .fail(.answerRefused))
        let session = try await stand.connect()
        #expect(session.state == .failed(.answerRefused))
        await session.reconnect()
        #expect(stand.secrets.requests == [
            .password(server: stand.server, retry: true), .password(server: stand.server, retry: false),
        ])
        #expect(stand.passwords == ["saved", "second", "third"])
    }

    /// A password known to be wrong is gone from the tab, though the one typed next is in doubt.
    @Test func aWrongPasswordIsForgottenWhenTheNextOnesAnswerIsRefused() async throws {
        let stand = try Stand(saved: nil, answers: [("first", false), ("second", false), ("third", false)])
        let session = try await stand.connect()
        session.allowsAutoReconnect = false
        await drop(session, stand.factory)
        stand.factory.script(.fail(.authFailed), .fail(.answerRefused))
        await session.reconnect()
        #expect(session.state == .failed(.answerRefused))
        await session.reconnect()
        #expect(stand.secrets.requests.map(isRetry) == [false, true, false])
        #expect(stand.passwords == ["first", "first", "second", "third"])
    }

    /// The prompt says "wrong" only about the tab's last password, not about an earlier one.
    @Test(arguments: [RemoteError.answerRefused, .timeout])
    func anEarlierWrongPasswordIsNotHeldAgainstTheNextOne(_ error: RemoteError) async throws {
        let stand = try Stand(saved: nil, answers: [("first", false), ("second", false), ("third", false)])
        let session = try await stand.connect()
        stand.factory.script(.fail(.authFailed), .fail(error))
        await drop(session, stand.factory)
        stand.gate.releaseNext()  // the automatic attempt finds "first" wrong
        #expect(await eventually { stand.gate.requested.count == 2 && session.state == .disconnected })
        await session.reconnect()
        #expect(session.state == .failed(error))
        await session.reconnect()
        #expect(stand.secrets.requests.map(isRetry) == [false, true, false])
        #expect(stand.passwords == ["first", "first", "second", "third"])
    }

    @Test func anotherTabsDoubtDoesNotHideAWrongPassword() async throws {
        let stand = try Stand(saved: nil, answers: [("first", false), ("other", false), ("new", false)])
        let session = try await stand.connect()
        let connection = stand.factory.lastConnection
        stand.factory.script(.fail(.answerRefused), .fail(.authFailed))
        try await stand.connect()
        connection?.simulateDisconnect()
        stand.gate.releaseNext()
        #expect(await eventually { stand.gate.requested.count == 2 && session.state == .disconnected })
        await session.reconnect()
        #expect(stand.secrets.requests.map(isRetry) == [false, false, true])
    }

    private func isRetry(_ request: SecretRequest) -> Bool {
        switch request {
        case .password(_, let retry), .passphrase(_, _, let retry): retry
        }
    }

    @Test func closingTheLastTabKeepsOnlyTheStoredPasswordsDoubt() async throws {
        let stand = try Stand(saved: "stale", answers: [("typed", false)])
        stand.factory.script(.fail(.answerRefused), .fail(.answerRefused))
        let first = try await stand.connect()
        let second = try await stand.connect()
        #expect(stand.manager.doubtfulPasswords == [key(stand.server): ["stale", "typed"]])
        await stand.manager.close(first.id)
        #expect(stand.manager.doubtfulPasswords == [key(stand.server): ["stale", "typed"]])
        await stand.manager.close(second.id)
        #expect(stand.manager.doubtfulPasswords == [key(stand.server): ["stale"]])
    }

    /// Quick connect: every tab is a server of its own, with nothing stored.
    @Test func aQuickConnectLeavesNoDoubtBehind() async throws {
        let stand = try Stand(saved: nil)
        stand.factory.script(.fail(.answerRefused))
        await stand.manager.connect(stand.server, forceNew: true, initialPassword: "typed")
        #expect(stand.manager.doubtfulPasswords == [key(stand.server): ["typed"]])
        await stand.manager.close(try #require(stand.manager.sessions.first).id)
        #expect(stand.manager.doubtfulPasswords.isEmpty)
    }

    /// The server's refusal can arrive when its tab is gone already.
    @Test func aRefusalAfterTheTabClosedLeavesNoDoubtBehind() async throws {
        let stand = try Stand(saved: nil, answers: [("typed", false)])
        var asking = false, ended = false
        stand.manager.askServerQuestion = { _, _ in
            asking = true
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            return nil
        }
        stand.factory.signIn = { [code] links throws(RemoteError) in
            _ = try? await links[0].ask(code)
            throw .answerRefused
        }
        Task {
            await stand.manager.connect(stand.server, forceNew: true)
            ended = true
        }
        #expect(await eventually { asking })
        await stand.manager.close(try #require(stand.manager.sessions.first).id)
        #expect(await eventually { ended })
        #expect(stand.manager.doubtfulPasswords.isEmpty)
    }

    /// A jump server's password is in use as long as a tab goes through it.
    @Test func aJumpServersDoubtLastsWhileATabGoesThroughIt() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target, answers: [("jump-pw", false)])
        useChain([jump, target], on: stand.manager)
        stand.factory.script(.fail(failed(jump, .answerRefused)))
        let session = try await stand.connect()
        await stand.manager.connect(keyServer("other"), forceNew: false)
        await stand.manager.close(try #require(stand.manager.sessions.last).id)
        #expect(stand.manager.doubtfulPasswords == [key(jump): ["jump-pw"]])
        await stand.manager.close(session.id)
        #expect(stand.manager.doubtfulPasswords.isEmpty)
    }

    @Test func onlyTheJumpServersPasswordIsInDoubt() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target, saved: "target-pw", answers: [("typed", false)])
        try stand.store.setSecret("jump-pw", for: key(jump))
        useChain([jump, target], on: stand.manager)
        stand.factory.script(.fail(failed(jump, .answerRefused)))
        let session = try await stand.connect()
        #expect(session.state == .failed(failed(jump, .answerRefused)))
        #expect(try stand.store.secret(key(jump)) == "jump-pw")
        await session.reconnect()
        #expect(stand.secrets.requests == [.password(server: jump, retry: false)])
        #expect(stand.factory.receivedLinkCredentials.map { $0.map(\.password) } == [
            ["jump-pw", "target-pw"], ["typed", "target-pw"],
        ])
        #expect(session.state == .connected)
    }

    /// A key's passphrase is checked on this Mac, so a refused answer says nothing about it.
    @Test func aPassphraseIsNeverInDoubt() async throws {
        let server = keyServer()
        let stand = try Stand(server, saved: nil, answers: [("unused", false)])
        let passphrase = CredentialKey(serverID: server.id, kind: .passphrase, identity: server.identity)
        try stand.store.setSecret("phrase", for: passphrase)
        stand.factory.script(.fail(.answerRefused))
        let session = try await stand.connect()
        await session.reconnect()
        #expect(session.state == .connected)
        #expect(stand.secrets.requests.isEmpty)
        #expect(stand.factory.receivedCredentials.map(\.passphrase) == ["phrase", "phrase"])
    }

    @Test func anAutomaticAttemptUsesADoubtfulPasswordWithoutAsking() async throws {
        let stand = try Stand()
        let connected = try await stand.connect()
        let connection = stand.factory.lastConnection
        stand.factory.script(.fail(.answerRefused))
        try await stand.connect()
        connection?.simulateDisconnect()
        stand.gate.releaseNext()
        #expect(await eventually { connected.connectionRestoredCount == 1 })
        #expect(stand.secrets.requests.isEmpty)
        #expect(stand.passwords == ["saved", "saved", "saved"])
    }

    // MARK: A saved password that a typed one replaced

    @Test func aReplacedPasswordIsForgottenAndTheOthersKept() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target, saved: nil, answers: [("target-pw", false), ("new-jump-pw", false)])
        try stand.store.setSecret("old", for: key(jump))
        useChain([jump, target], on: stand.manager)
        stand.factory.savedPasswordsRefused = [jump.id]
        let session = try await stand.connect()
        #expect(session.state == .connected)
        #expect(try stand.store.secret(key(jump)) == nil)

        session.allowsAutoReconnect = false
        await drop(session, stand.factory)
        stand.factory.savedPasswordsRefused = []
        await session.reconnect()
        #expect(stand.secrets.requests == [
            .password(server: target, retry: false), .password(server: jump, retry: false),
        ])
        #expect(stand.factory.receivedLinkCredentials.map { $0.map(\.password) } == [
            ["old", "target-pw"], ["new-jump-pw", "target-pw"],
        ])
    }

    @Test func aReplacedPasswordIsNotSaved() async throws {
        let stand = try Stand(saved: nil, answers: [("wrong", true)])
        stand.factory.savedPasswordsRefused = [stand.server.id]
        let session = try await stand.connect()
        #expect(session.state == .connected)
        #expect(try stand.store.secret(key(stand.server)) == nil)
    }

    @Test func aPasswordChangedDuringTheSignInStaysSaved() async throws {
        let stand = try Stand()
        let store = stand.store, key = key(stand.server)
        stand.factory.savedPasswordsRefused = [stand.server.id]
        stand.factory.signIn = { _ throws(RemoteError) in try? store.setSecret("changed", for: key) }
        try await stand.connect()
        #expect(try store.secret(key) == "changed")
    }

    // MARK: Who is asked

    @Test func questionNamesTheJumpServer() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target, saved: "target-pw")
        try stand.store.setSecret("jump-pw", for: key(jump))
        useChain([jump, target], on: stand.manager)
        let answers = AnswerScript([["111"], ["222"]])
        answers.install(on: stand.manager)
        let received = Mutex<[[String]]>([])
        stand.factory.signIn = { [code] links throws(RemoteError) in
            for link in links {
                let answer = try await link.ask(code)
                received.withLock { $0.append(answer) }
            }
        }
        let session = try await stand.connect()
        #expect(session.state == .connected)
        #expect(answers.asked.map(\.server) == [jump, target])
        #expect(answers.asked.map(\.question) == [code, code])
        #expect(received.withLock { $0 } == [["111"], ["222"]])
    }

    @Test func cancellingTheQuestionClosesTheNewTab() async throws {
        let stand = try Stand()
        stand.factory.signIn = { [code] links throws(RemoteError) in _ = try await links[0].ask(code) }
        await stand.manager.connect(stand.server, forceNew: false)  // nobody answers by default
        #expect(stand.manager.sessions.isEmpty)
        #expect(try stand.store.secret(key(stand.server)) == "saved")
    }

    @Test func automaticAttemptsMayAskNobody() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target)
        try stand.store.setSecret("jump-pw", for: key(jump))
        useChain([jump, target], on: stand.manager)
        let session = try await stand.connect()
        await drop(session, stand.factory)
        stand.gate.releaseNext()
        #expect(await eventually { session.connectionRestoredCount == 1 })
        #expect(stand.factory.receivedLinkCredentials.map { $0.map { $0.questions != nil } } == [
            [true, true], [false, false],
        ])
    }

    @Test func closingTheTabWithdrawsTheQuestion() async throws {
        let stand = try Stand()
        var asking = false, withdrawn = false
        stand.manager.askServerQuestion = { _, _ in
            asking = true
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
            withdrawn = true
            return ["late"]
        }
        stand.factory.signIn = { [code] links throws(RemoteError) in _ = try await links[0].ask(code) }
        let connecting = Task { await stand.manager.connect(stand.server, forceNew: true) }
        #expect(await eventually { asking })
        let session = try #require(stand.manager.sessions.first)
        await stand.manager.close(session.id)
        #expect(await eventually { withdrawn })
        _ = await connecting.value
        #expect(stand.factory.connections.isEmpty)
        #expect(stand.manager.sessions.isEmpty)
        #expect(!session.isAwaitingConfirmation)
    }

    // MARK: Waiting for a confirmation

    @Test func waitingFlagFollowsTheServer() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target)
        try stand.store.setSecret("jump-pw", for: key(jump))
        useChain([jump, target], on: stand.manager)
        let step = Mutex(0)
        stand.factory.signIn = { links throws(RemoteError) in
            func reached(_ wanted: Int) async {
                while step.withLock({ $0 }) < wanted { try? await Task.sleep(for: .milliseconds(1)) }
            }
            links[0].credentials.questions?.waiting(true)
            await reached(1)
            links[0].credentials.questions?.waiting(false)
            await reached(2)
            links[1].credentials.questions?.waiting(true)
            await reached(3)
            // Back and forth from a background thread: only the last call may stay.
            for _ in 0..<500 {
                links[1].credentials.questions?.waiting(false)
                links[1].credentials.questions?.waiting(true)
            }
            links[1].credentials.questions?.waiting(false)
            await reached(4)
        }
        let connecting = Task { try await stand.connect() }
        #expect(await eventually { stand.manager.sessions.first?.isAwaitingConfirmation == true })
        let session = try #require(stand.manager.sessions.first)
        step.withLock { $0 = 1 }
        #expect(await eventually { !session.isAwaitingConfirmation })
        step.withLock { $0 = 2 }
        #expect(await eventually { session.isAwaitingConfirmation })
        step.withLock { $0 = 3 }
        #expect(await eventually { !session.isAwaitingConfirmation })
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(1))
            #expect(!session.isAwaitingConfirmation)
        }
        #expect(session.state == .connecting)
        step.withLock { $0 = 4 }
        _ = try await connecting.value
        #expect(session.state == .connected)
    }

    /// One server's reaction does not end the wait for another one.
    @Test func overlappingWaitsEndWithTheLast() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target)
        try stand.store.setSecret("jump-pw", for: key(jump))
        useChain([jump, target], on: stand.manager)
        let step = Mutex(0)
        stand.factory.signIn = { links throws(RemoteError) in
            links[0].credentials.questions?.waiting(true)
            links[1].credentials.questions?.waiting(true)
            links[0].credentials.questions?.waiting(false)
            while step.withLock({ $0 }) < 1 { try? await Task.sleep(for: .milliseconds(1)) }
            links[1].credentials.questions?.waiting(false)
            // The attempt goes on, so only the call above can end the wait.
            while step.withLock({ $0 }) < 2 { try? await Task.sleep(for: .milliseconds(1)) }
        }
        let connecting = Task { try await stand.connect() }
        #expect(await eventually { stand.factory.connectCount == 1 })
        let session = try #require(stand.manager.sessions.first)
        #expect(await eventually { session.isAwaitingConfirmation })
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(1))
            #expect(session.isAwaitingConfirmation)
        }
        step.withLock { $0 = 1 }
        #expect(await eventually { !session.isAwaitingConfirmation })
        #expect(session.state == .connecting)
        step.withLock { $0 = 2 }
        _ = try await connecting.value
    }

    /// However an attempt ends, nothing waits afterwards, also when the server's last word comes
    /// late or never.
    @Test(arguments: [FakeConnectResult.succeed, .fail(.timeout), .fail(.cancelled), .fail(.answerRefused)])
    func nothingWaitsAfterTheAttempt(_ result: FakeConnectResult) async throws {
        let stand = try Stand()
        let session = try await stand.connect()
        session.allowsAutoReconnect = false
        await drop(session, stand.factory)

        let release = Mutex(false)
        stand.factory.script(result)
        stand.factory.signIn = { links throws(RemoteError) in
            links[0].credentials.questions?.waiting(true)
            while !release.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
        }
        let reconnecting = Task { await session.reconnect() }
        #expect(await eventually { session.isAwaitingConfirmation })
        release.withLock { $0 = true }
        await reconnecting.value
        #expect(!session.isAwaitingConfirmation)
        #expect(session.state != .connecting)

        stand.factory.receivedCredentials.last?.questions?.waiting(true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!session.isAwaitingConfirmation)
    }

    @Test func aRetryDoesNotInheritTheWait() async throws {
        let stand = try Stand(answers: [("new", false)])
        var waitingDuringPrompt: [Bool] = []
        stand.secrets.onAsk = { _ in
            waitingDuringPrompt.append(stand.manager.sessions[0].isAwaitingConfirmation)
        }
        stand.factory.script(.fail(.authFailed))
        let manager = stand.manager
        stand.factory.signIn = { links throws(RemoteError) in
            guard links[0].credentials.password == "saved" else { return }
            links[0].credentials.questions?.waiting(true)
            let seen = await Task { @MainActor in await eventually { manager.sessions[0].isAwaitingConfirmation } }.value
            #expect(seen)
        }
        let session = try await stand.connect()
        #expect(waitingDuringPrompt == [false])
        #expect(session.state == .connected)
        #expect(!session.isAwaitingConfirmation)
    }

    @Test func closingTheTabEndsTheWait() async throws {
        let stand = try Stand()
        stand.factory.signIn = { links throws(RemoteError) in
            links[0].credentials.questions?.waiting(true)
            try await fakeDelay(.seconds(3600))
        }
        var ended = false
        Task {
            await stand.manager.connect(stand.server, forceNew: true)
            ended = true
        }
        #expect(await eventually { stand.manager.sessions.first?.isAwaitingConfirmation == true })
        let session = try #require(stand.manager.sessions.first)
        await stand.manager.close(session.id)
        #expect(!session.isAwaitingConfirmation)
        #expect(await eventually { ended })  // cancelled, not waited out
        #expect(!session.isAwaitingConfirmation)
    }

    // MARK: What the server says without a question

    private let locked = "The account is locked."

    @Test func messageIsShownWhileWaiting() async throws {
        let (jump, target) = jumpPair()
        let stand = try Stand(target)
        try stand.store.setSecret("jump-pw", for: key(jump))
        useChain([jump, target], on: stand.manager)
        let step = Mutex(0)
        stand.factory.signIn = { links throws(RemoteError) in
            for (index, link) in links.enumerated() {
                link.credentials.questions?.unseenMessage("Enter 4\(index)")
                link.credentials.questions?.waiting(true)
                while step.withLock({ $0 }) < 2 * index + 1 { try? await Task.sleep(for: .milliseconds(1)) }
                link.credentials.questions?.waiting(false)
                link.credentials.questions?.unseenMessage("")
                while step.withLock({ $0 }) < 2 * index + 2 { try? await Task.sleep(for: .milliseconds(1)) }
            }
        }
        let connecting = Task { try await stand.connect() }
        #expect(await eventually { stand.manager.sessions.first?.isAwaitingConfirmation == true })
        let session = try #require(stand.manager.sessions.first)
        // Whose it is: the tab itself only names the target.
        #expect(session.serverMessage == ServerMessage(text: "Enter 40", jumpServer: "bastion"))
        step.withLock { $0 = 1 }
        #expect(await eventually { session.serverMessage == nil })
        step.withLock { $0 = 2 }
        #expect(await eventually { session.isAwaitingConfirmation })
        #expect(session.serverMessage == ServerMessage(text: "Enter 41", jumpServer: nil))
        step.withLock { $0 = 4 }
        _ = try await connecting.value
        #expect(session.state == .connected)
        #expect(session.serverMessage == nil)
    }

    /// The last word may come right before the end, and is there together with the error.
    @Test func messageStaysWithTheError() async throws {
        let stand = try Stand(answers: [nil, ("typed", false)])
        stand.factory.script(.fail(.signInRefused))
        stand.factory.signIn = { [locked] links throws(RemoteError) in
            links[0].credentials.questions?.unseenMessage("earlier")
            links[0].credentials.questions?.waiting(true)
            links[0].credentials.questions?.unseenMessage(locked)
            links[0].credentials.questions?.waiting(false)
        }
        let session = try await stand.connect()
        #expect(session.state == .failed(.signInRefused))
        #expect(session.serverMessage?.text == locked)
        #expect(!session.isAwaitingConfirmation)

        // Too late to change anything.
        stand.factory.receivedCredentials.last?.questions?.unseenMessage("late")
        try await Task.sleep(for: .milliseconds(30))
        #expect(session.serverMessage?.text == locked)

        // Gone with the next attempt, also while it runs.
        var duringPrompt: [ServerMessage?] = []
        stand.secrets.onAsk = { _ in duringPrompt.append(session.serverMessage) }
        stand.factory.signIn = nil
        stand.factory.script(.fail(.timeout))
        await session.reconnect()
        // Cancelled: the old error is back, and its reason with it.
        #expect(session.state == .failed(.signInRefused))
        #expect(session.serverMessage?.text == locked)
        await session.reconnect()
        #expect(duringPrompt == [nil, nil])
        #expect(session.state == .failed(.timeout))
        #expect(session.serverMessage == nil)
    }

    /// A success and a cancelled attempt leave nothing, whatever the server last said.
    @Test(arguments: [FakeConnectResult.succeed, .fail(.cancelled)])
    func messageEndsWithTheAttempt(_ result: FakeConnectResult) async throws {
        let stand = try Stand()
        let session = try await stand.connect()
        session.allowsAutoReconnect = false
        await drop(session, stand.factory)
        stand.factory.script(result)
        stand.factory.signIn = { [locked] links throws(RemoteError) in
            links[0].credentials.questions?.unseenMessage(locked)
            links[0].credentials.questions?.waiting(true)
        }
        await session.reconnect()
        #expect(session.state != .connecting)
        #expect(session.serverMessage == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(session.serverMessage == nil)
    }

    /// The password is asked for again and a second connection made: it says nothing.
    @Test func aRetryDoesNotInheritTheMessage() async throws {
        let stand = try Stand(answers: [("new", false)])
        stand.factory.script(.fail(.authFailed), .fail(.timeout))
        stand.factory.signIn = { [locked] links throws(RemoteError) in
            if links[0].credentials.password == "saved" { links[0].credentials.questions?.unseenMessage(locked) }
        }
        let session = try await stand.connect()
        #expect(session.state == .failed(.timeout))
        #expect(session.serverMessage == nil)
    }

    @Test func closingTheTabEndsTheMessage() async throws {
        let stand = try Stand()
        stand.factory.signIn = { [locked] links throws(RemoteError) in
            links[0].credentials.questions?.unseenMessage(locked)
            links[0].credentials.questions?.waiting(true)
            try await fakeDelay(.seconds(3600))
        }
        Task { await stand.manager.connect(stand.server, forceNew: true) }
        #expect(await eventually { stand.manager.sessions.first?.serverMessage != nil })
        let session = try #require(stand.manager.sessions.first)
        await stand.manager.close(session.id)
        #expect(session.serverMessage == nil)
    }

    // MARK: Reconnecting

    private func forwardingServer() -> (server: Server, port: Int) {
        var server = passwordServer()
        server.portForwards = [PortForward(localPort: 13306, host: "localhost", port: 3306)]
        return (server, 13306)
    }

    @Test func noAutomaticReconnectAfterATypedAnswer() async throws {
        let (server, port) = forwardingServer()
        let stand = try Stand(server)
        stand.factory.signInNeededAnswer = true
        let session = try await stand.connect()
        #expect(!session.reconnectNeedsAnswer)
        #expect(stand.manager.forwardPortOwner(port, serverID: server.id) == session.id)

        await drop(session, stand.factory)
        #expect(session.reconnectNeedsAnswer)  // seen together with the state
        #expect(await eventually { stand.manager.forwardPortOwner(port, serverID: server.id) == nil })
        #expect(stand.gate.requested.isEmpty)
        #expect(stand.factory.connectCount == 1)

        await session.reconnect()
        #expect(session.state == .connected)
        #expect(!session.reconnectNeedsAnswer)
    }

    @Test func automaticReconnectContinuesForAutofilledPassword() async throws {
        let stand = try Stand()
        let session = try await stand.connect()
        await drop(session, stand.factory)
        #expect(!session.reconnectNeedsAnswer)
        stand.gate.releaseNext()
        #expect(await eventually { session.connectionRestoredCount == 1 })
        #expect(stand.factory.connectCount == 2)
        #expect(!session.reconnectNeedsAnswer)
    }

    @Test(arguments: [false, true]) func automaticAttemptStopsWhenAnAnswerIsNeeded(atJump: Bool) async throws {
        var (server, port) = forwardingServer()
        let jump = keyServer("bastion")
        if atJump { server.jumpServerID = jump.id }
        let stand = try Stand(server)
        useChain([jump, server], on: stand.manager)
        let session = try await stand.connect()
        stand.factory.script(
            .fail(.hostUnreachable("p.example")),
            .fail(atJump ? failed(jump, .signInNeedsAnswer) : .signInNeedsAnswer))
        await drop(session, stand.factory)

        // Any other error goes on with the schedule and keeps the port.
        stand.gate.releaseNext()
        #expect(await eventually { stand.gate.requested.count == 2 })
        #expect(!session.reconnectNeedsAnswer)
        #expect(stand.manager.forwardPortOwner(port, serverID: server.id) == session.id)

        stand.gate.releaseNext()
        #expect(await eventually { stand.factory.connectCount == 3 && session.state == .disconnected })
        #expect(session.reconnectNeedsAnswer)
        #expect(await eventually { stand.manager.forwardPortOwner(port, serverID: server.id) == nil })
        #expect(stand.gate.requested.count == 2)
        #expect(stand.factory.connectCount == 3)
        #expect(stand.secrets.requests.isEmpty)
    }

    /// A drop while the start folder is still loading, right after the person answered.
    @Test func aDropBeforeTheFirstFolderNeedsTheAnswerToo() async throws {
        let stand = try Stand()
        stand.factory.signInNeededAnswer = true
        stand.factory.fileSystem.setDelay(.list, "/home/tester", .seconds(3600))
        var ended = false
        Task {
            await stand.manager.connect(stand.server, forceNew: true)
            ended = true
        }
        #expect(await eventually { !stand.factory.fileSystem.calls(.list).isEmpty })
        let session = try #require(stand.manager.sessions.first)
        await drop(session, stand.factory)
        #expect(session.reconnectNeedsAnswer)
        #expect(await eventually { ended })  // cancelled, not waited out
        #expect(session.state == .disconnected)
        #expect(stand.gate.requested.isEmpty)
    }

    @Test func aFailedManualAttemptShowsItsErrorInstead() async throws {
        let stand = try Stand()
        stand.factory.signInNeededAnswer = true
        let session = try await stand.connect()
        await drop(session, stand.factory)
        stand.factory.script(.fail(.cancelled), .fail(.timeout))

        await session.reconnect()  // cancelled: the tab is as it was
        #expect(session.state == .disconnected)
        #expect(session.reconnectNeedsAnswer)

        await session.reconnect()
        #expect(session.state == .failed(.timeout))
        #expect(!session.reconnectNeedsAnswer)
    }

    @Test func aFailedStartFolderShowsItsErrorInstead() async throws {
        let stand = try Stand()
        stand.factory.signInNeededAnswer = true
        let session = try await stand.connect()
        await drop(session, stand.factory)
        stand.factory.fileSystem.setError(.list, "/home/tester", .timeout)
        await session.reconnect()
        #expect(session.state == .failed(.timeout))
        #expect(!session.reconnectNeedsAnswer)
    }
}
