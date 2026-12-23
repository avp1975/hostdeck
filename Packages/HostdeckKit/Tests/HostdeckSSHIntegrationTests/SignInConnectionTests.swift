import Foundation
import HostdeckCore
import HostdeckTestSupport
import NIOSSH
import Testing
@testable import HostdeckSSH

/// `SSHConnection.open` against a server that wants a second, typed password: the whole way from
/// the first request through Citadel and NIOSSH to the result, directly and through a jump
/// server. Runs without the stand.
@Suite("Sign-in in steps (no stand)", .english, .serialized)
final class SignInConnectionTests {
    private let knownHosts = TempKnownHosts()
    private let asker = QuestionAsker()

    deinit { knownHosts.remove() }

    /// Accepts "stored" and then "typed".
    @Sendable private static func twoSteps(_ request: SignInServer.Request) -> SignInServer.Reply {
        switch request {
        case .password("stored"): .alsoPassword
        case .password("typed"): .accept
        default: .refuse
        }
    }

    private func open(_ server: SignInServer, via jump: SignInServer? = nil, canAsk: Bool = true,
                      password: String = "stored", timeout: Duration = .seconds(15)) -> Task<SSHConnection, Error> {
        let questions = canAsk ? asker.questions : nil, store = knownHosts.store, port = server.port
        let jumps = jump.map { jump in
            [ConnectionHop(server: Server(host: "127.0.0.1", port: jump.port, user: "jump"),
                           credentials: Credentials(password: "unused"), decide: { _, _ in true })]
        } ?? []
        return Task {
            try await SSHConnection.open(
                server: Server(host: "127.0.0.1", port: port, user: "u"),
                credentials: Credentials(password: password, questions: questions), via: jumps, knownHosts: store,
                decide: { _, _ in true }, timeout: timeout)
        }
    }

    private func error(_ opening: Task<SSHConnection, Error>) async -> RemoteError? { await Self.error(opening) }

    private static func error(_ opening: Task<SSHConnection, Error>) async -> RemoteError? {
        do {
            await (try opening.value).close()
            return nil
        } catch {
            return error as? RemoteError
        }
    }

    @Test func secondPasswordIsTyped() async throws {
        let requests = Recorder<SignInServer.Request>()
        let server = try await SignInServer.start { requests.append($0); return Self.twoSteps($0) }
        let opening = open(server)
        try await asker.answer(["typed"])
        let connection = try await opening.value
        #expect(connection.signInNeededAnswer)
        #expect(requests.all == [.none, .password("stored"), .password("typed")])
        #expect(asker.waiting.all == [true, false])
        await connection.close()
        await server.stop()
    }

    @Test func onePasswordAsksNothing() async throws {
        let server = try await SignInServer.start { $0 == .password("stored") ? .accept : .refuse }
        let connection = try await open(server).value
        #expect(!connection.signInNeededAnswer)
        #expect(asker.asked.count == 0)
        await connection.close()
        await server.stop()
    }

    /// A server may need no authentication at all.
    @Test func noneIsEnough() async throws {
        let requests = Recorder<SignInServer.Request>()
        let server = try await SignInServer.start { requests.append($0); return .accept }
        let connection = try await open(server).value
        #expect(!connection.signInNeededAnswer)
        #expect(requests.all == [.none])
        await connection.close()
        await server.stop()
    }

    @Test func wrongPassword() async throws {
        let requests = Recorder<SignInServer.Request>()
        let server = try await SignInServer.start { requests.append($0); return Self.twoSteps($0) }
        #expect(await error(open(server, password: "wrong")) == .authFailed)
        #expect(requests.all == [.none, .password("wrong")])
        await server.stop()
    }

    @Test func nobodyToAsk() async throws {
        let server = try await SignInServer.start(Self.twoSteps)
        #expect(await error(open(server, canAsk: false)) == .signInNeedsAnswer)
        await server.stop()
    }

    /// The server lists keyboard-interactive with nothing behind it.
    @Test func questionsRefusedUnasked() async throws {
        let requests = Recorder<SignInServer.Request>()
        let server = try await SignInServer.start(refusingQuestions: true) {
            requests.append($0)
            return $0 == .password("stored") ? .accept : .refuse
        }
        let connection = try await open(server).value
        #expect(!connection.signInNeededAnswer)
        await connection.close()
        #expect(await error(open(server, password: "wrong")) == .authFailed)
        #expect(requests.all == [.none, .password("stored"), .none, .password("wrong")])
        #expect(asker.asked.count == 0)
        await server.stop()
    }

    /// The password by itself, and its refusal says nothing: the server may want a code too.
    @Test func plainPasswordWithNobodyToAsk() async throws {
        let server = try await SignInServer.start(refusingQuestions: true) {
            $0 == .password("stored") ? .accept : .refuse
        }
        let connection = try await open(server, canAsk: false).value
        #expect(!connection.signInNeededAnswer)
        await connection.close()
        #expect(await error(open(server, canAsk: false, password: "wrong")) == .signInNeedsAnswer)
        await server.stop()
    }

    @Test func nextStepNotSupported() async throws {
        let server = try await SignInServer.start { $0 == .password("stored") ? .alsoKey : .refuse }
        #expect(await error(open(server)) == .nextStepNotSupported(offered: ["publickey"]))
        await server.stop()
    }

    @Test func threeRefusals() async throws {
        let server = try await SignInServer.start(Self.twoSteps)
        let opening = open(server)
        for _ in 1...3 { try await asker.answer(["wrong"]) }
        #expect(await error(opening) == .answerRefused)
        #expect(asker.asked.all.map(\.isRetry) == [false, true, true])
        #expect(asker.waiting.all == [true, false, true, false, true, false])
        await server.stop()
    }

    @Test func cancelledInTheWindow() async throws {
        let server = try await SignInServer.start(Self.twoSteps)
        let opening = open(server)
        try await asker.answer(nil)
        #expect(await error(opening) == .cancelled)
        await server.stop()
    }

    @Test func serverHangsUpWhileAsking() async throws {
        let server = try await SignInServer.start(Self.twoSteps)
        let opening = open(server)
        try await eventually { asker.asked.count == 1 }
        server.hangUp()
        #expect(await error(opening) == .answerTimedOut)
        try await eventually { asker.withdrawn.count == 1 }
        try await asker.answer(["typed"])  // too late for anybody
        await server.stop()
    }

    @Test func serverHangsUpAfterTheAnswer() async throws {
        let server = try await SignInServer.start { $0 == .password("wrong") ? .hangUp : Self.twoSteps($0) }
        let opening = open(server)
        try await asker.answer(["wrong"])
        #expect(await error(opening) == .answerRefused)
        #expect(asker.waiting.all == [true, false])
        await server.stop()
    }

    @Test func tabClosedWhileAsking() async throws {
        let server = try await SignInServer.start(Self.twoSteps)
        let opening = open(server)
        try await eventually { asker.asked.count == 1 }
        opening.cancel()
        #expect(await error(opening) == .cancelled)
        try await eventually { asker.withdrawn.count == 1 }
        try await asker.answer(["typed"])
        await server.stop()
    }

    @Test func tabClosedWhileWaiting() async throws {
        let server = try await SignInServer.start { $0 == .password("typed") ? .silence : Self.twoSteps($0) }
        let opening = open(server)
        try await asker.answer(["typed"])
        try await eventually { asker.waiting.all == [true] }
        opening.cancel()
        #expect(await error(opening) == .cancelled)
        #expect(asker.waiting.all == [true, false])
        await server.stop()
    }

    /// The time spent typing is not the server's, and after the answer it gets its own.
    @Test func typingTimeDoesNotCount() async throws {
        let server = try await SignInServer.start { $0 == .password("typed") ? .silence : Self.twoSteps($0) }
        let opening = open(server, timeout: .seconds(1))
        try await eventually { asker.asked.count == 1 }
        try await Task.sleep(for: .milliseconds(1500))
        try await asker.answer(["typed"])
        try await eventually { asker.waiting.all == [true] }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(asker.waiting.all == [true], "still waiting for the server")
        opening.cancel()
        _ = await error(opening)
        await server.stop()
    }

    @Test func silenceAfterTheSavedPasswordIsATimeout() async throws {
        let server = try await SignInServer.start { $0 == .none ? .refuse : .silence }
        #expect(await error(open(server, timeout: .seconds(1))) == .timeout)
        await server.stop()
    }

    // MARK: Through a jump server

    /// The error of an attempt that must end by itself soon.
    private func promptError(_ opening: Task<SSHConnection, Error>) async throws -> RemoteError? {
        let ended = Recorder<RemoteError?>()
        Task { @Sendable in
            let error = await Self.error(opening)
            ended.append(error)
        }
        defer { opening.cancel() }
        try await eventually { ended.count == 1 }
        return ended.all[0]
    }

    /// The jump server may send as much on the inner connection's channel as the target may on its
    /// SFTP channel, so a transfer is not held back between the two.
    @Test func innerConnectionHasALargeWindow() async throws {
        let target = MemorySFTPServer(size: 4 << 20), jump = try await SignInServer.start { _ in .accept }
        let port = try await target.start()
        let connection = try await SSHConnection.open(
            server: Server(host: "127.0.0.1", port: port, user: "u"), credentials: Credentials(password: "p"),
            via: [ConnectionHop(server: Server(host: "127.0.0.1", port: jump.port, user: "jump"),
                                credentials: Credentials(password: "unused"), decide: { _, _ in true })],
            knownHosts: knownHosts.store, decide: { _, _ in true })
        #expect(try await connection.channel.getOption(SSHChildChannelOptions.receiveWindow).get() == 8 << 20)

        let reader = try await connection.makeFileSystem().openRead("/file")
        var total = 0
        while case let chunk = try await reader.read(maxLength: 1 << 20), !chunk.isEmpty { total += chunk.count }
        await reader.close()
        #expect(total == 4 << 20)
        await connection.close()
        await target.stop()
        await jump.stop()
    }

    @Test func targetHangsUpWhileAsking() async throws {
        let target = try await SignInServer.start(Self.twoSteps), jump = try await SignInServer.start { _ in .accept }
        let opening = open(target, via: jump)
        try await eventually { asker.asked.count == 1 }
        target.hangUp()
        #expect(try await promptError(opening) == .answerTimedOut)
        try await eventually { asker.withdrawn.count == 1 }
        try await asker.answer(["typed"])
        #expect(asker.waiting.count == 0)
        await target.stop()
        await jump.stop()
    }

    @Test func jumpServerDropsWhileTheTargetAsks() async throws {
        let target = try await SignInServer.start(Self.twoSteps), jump = try await SignInServer.start { _ in .accept }
        let opening = open(target, via: jump)
        try await eventually { asker.asked.count == 1 }
        jump.hangUp()
        #expect(try await promptError(opening) == .answerTimedOut)
        try await eventually { asker.withdrawn.count == 1 }
        try await asker.answer(["typed"])
        #expect(asker.waiting.count == 0)
        await target.stop()
        await jump.stop()
    }

    @Test func targetHangsUpAfterTheAnswer() async throws {
        let target = try await SignInServer.start { $0 == .password("wrong") ? .hangUp : Self.twoSteps($0) }
        let jump = try await SignInServer.start { _ in .accept }
        let opening = open(target, via: jump)
        try await asker.answer(["wrong"])
        #expect(try await promptError(opening) == .answerRefused)
        #expect(asker.waiting.all == [true, false])
        await target.stop()
        await jump.stop()
    }

    /// The refusal that was sent right before is still heard.
    @Test func targetRefusesAndHangsUp() async throws {
        let target = try await SignInServer.start { $0 == .none ? .refuse : .refuseAndHangUp }
        let jump = try await SignInServer.start { _ in .accept }
        #expect(try await promptError(open(target, via: jump)) == .authFailed)
        await target.stop()
        await jump.stop()
    }

    /// `dropped`: whose connections end.
    @Test(arguments: ["target", "jump server"])
    func hangUpWhileTheHostKeyIsDecided(dropped: String) async throws {
        let target = try await SignInServer.start(Self.twoSteps), jump = try await SignInServer.start { _ in .accept }
        let asked = Recorder<Bool>(), store = knownHosts.store, targetPort = target.port, jumpPort = jump.port
        let opening = Task {
            try await SSHConnection.open(
                server: Server(host: "127.0.0.1", port: targetPort, user: "u"), credentials: Credentials(password: "stored"),
                via: [ConnectionHop(server: Server(host: "127.0.0.1", port: jumpPort, user: "jump"),
                                    credentials: Credentials(password: "unused"), decide: { _, _ in true })],
                knownHosts: store,
                decide: { _, _ in
                    asked.append(true)
                    try? await Task.sleep(for: .seconds(30))  // ends early when withdrawn
                    return false
                })
        }
        try await eventually { asked.count == 1 }
        (dropped == "target" ? target : jump).hangUp()
        let error = try await promptError(opening)
        #expect(error == .connectionReset)
        await target.stop()
        await jump.stop()
    }

    /// The end may come before anything of ours listens on the channel; it must not get lost.
    @Test(arguments: [("", RemoteError.connectionReset), ("HTTP/1.1 400 Bad Request\r\n\r\n", .notSSH)])
    func targetHangsUpAtOnce(reply: String, expected: RemoteError) async throws {
        let target = try await ScriptedTCPServer.start(reply: reply), jump = try await SignInServer.start { _ in .accept }
        let store = knownHosts.store, targetPort = target.port, jumpPort = jump.port
        for _ in 1...10 {
            let opening = Task {
                try await SSHConnection.open(
                    server: Server(host: "127.0.0.1", port: targetPort, user: "u"), credentials: Credentials(password: "p"),
                    via: [ConnectionHop(server: Server(host: "127.0.0.1", port: jumpPort, user: "jump"),
                                        credentials: Credentials(password: "unused"), decide: { _, _ in true })],
                    knownHosts: store, decide: { _, _ in true })
            }
            #expect(try await promptError(opening) == expected)
        }
        await target.stop()
        await jump.stop()
    }

    @Test func targetGoesAwayAfterTheSignIn() async throws {
        let target = try await SignInServer.start { $0 == .password("stored") ? .accept : .refuse }
        let jump = try await SignInServer.start { _ in .accept }
        let connection = try await open(target, via: jump).value
        let disconnects = Recorder<Bool>()
        connection.setOnDisconnect { disconnects.append(true) }
        target.hangUp()
        try await eventually { disconnects.count == 1 }
        try await eventually { !connection.channel.isActive && !connection.jumps[0].channel.isActive }
        await connection.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(disconnects.count == 1)
        await target.stop()
        await jump.stop()
    }
}
