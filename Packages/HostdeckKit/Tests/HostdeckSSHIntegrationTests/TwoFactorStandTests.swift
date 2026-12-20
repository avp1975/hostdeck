import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// The codes themselves, against the test vectors of RFC 6238 (secret "12345678901234567890").
@Suite("One-time codes")
struct TOTPTests {
    private let secret = Array("12345678901234567890".utf8)

    @Test func rfc6238Vectors() {
        // The RFC lists 8-digit codes; the 6-digit ones are their last six digits.
        let vectors: [(time: Int, code: String)] = [
            (59, "94287082"), (1_111_111_109, "07081804"), (1_111_111_111, "14050471"),
            (1_234_567_890, "89005924"), (2_000_000_000, "69279037"), (20_000_000_000, "65353130"),
        ]
        for (time, code) in vectors {
            let date = Date(timeIntervalSince1970: TimeInterval(time))
            #expect(TOTP.code(secret: secret, at: date, digits: 8) == code)
            #expect(TOTP.code(secret: secret, at: date) == String(code.suffix(6)))
        }
    }

    @Test func base32() {
        #expect(TOTP.base32Decode("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ") == secret)
        #expect(TOTP.base32Decode("mzxw6ytboi") == Array("foobar".utf8))
    }

    @Test func stepOffset() {
        let date = Date(timeIntervalSince1970: 1_111_111_109)
        #expect(TOTP.code(secret: secret, at: date, stepOffset: 1, digits: 8) == "14050471")
    }
}

/// Servers that ask questions while signing in, for real: the stand's OpenSSH with PAM
/// (docker/sshd-2fa). Its users, and what each is asked:
///
/// - `kbdpw`: the password; `pwcode`: the password, then a one-time code; `pwlate`: the same, but
///   a wrong password is refused only after the code;
/// - `keycode`: the code after a key; `keypass`: the password after a key (not a question of
///   keyboard-interactive, a second `password` request);
/// - `notice`: a PAM message that asks nothing, then the code.
@Suite("Servers with questions (stand)", .english, .enabled(if: itEnabled), .serialized)
final class TwoFactorStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()
    let asker = QuestionAsker()

    deinit { knownHosts.remove() }

    private func server(_ user: String, auth: AuthKind = .password, port: Int? = nil) -> Server {
        Server(name: user, host: stand.twoFactorHost, port: port ?? stand.twoFactorPort, user: user, auth: auth)
    }

    private func keyAuth(_ path: String? = nil) -> AuthKind {
        .keyFile(path: resolvePath(path ?? stand.keyPath).path)
    }

    private func open(_ server: Server, password: String? = nil, canAsk: Bool = true,
                      timeout: Duration = .seconds(15)) -> Task<SSHConnection, Error> {
        let credentials = Credentials(password: password, questions: canAsk ? asker.questions : nil)
        let store = knownHosts.store
        return Task {
            try await SSHConnection.open(
                server: server, credentials: credentials, knownHosts: store,
                decide: { _, _ in true }, timeout: timeout)
        }
    }

    private func error(_ opening: Task<SSHConnection, Error>) async -> RemoteError? {
        do {
            await (try opening.value).close()
            return nil
        } catch {
            return error as? RemoteError
        }
    }

    private func whoami(_ connection: SSHConnection) async throws -> String {
        String(buffer: try await connection.client.executeCommand("whoami"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var code: String { TOTP.code(base32Secret: stand.twoFactorSecret) }

    /// A code the server does not take: from a time far from now, and different from the ones the
    /// server accepts around it (`Stand.twoFactorCodeWindow` steps, centred on the current one).
    private var wrongCode: String {
        let reach = stand.twoFactorCodeWindow / 2
        let accepted = (-reach...reach).map { TOTP.code(base32Secret: stand.twoFactorSecret, stepOffset: $0) }
        for offset in 100... {
            let candidate = TOTP.code(base32Secret: stand.twoFactorSecret, stepOffset: offset)
            if !accepted.contains(candidate) { return candidate }
        }
        fatalError()
    }

    /// Nothing was answered: the window was never told to wait, or is not waiting any more.
    private func expectNotWaiting() {
        #expect(asker.waiting.all.last != true)
    }

    /// A person's answer was sent: the window waited for the server, and the wait is over.
    private func expectAnsweredAndDone() {
        #expect(asker.waiting.all.contains(true))
        #expect(asker.waiting.all.last == false)
    }

    // MARK: Password only

    @Test func passwordOnlyAsksNothing() async throws {
        let opening = open(server("kbdpw"), password: stand.kbdpwPassword)
        let connection = try await opening.value
        #expect(!connection.signInNeededAnswer)
        #expect(asker.asked.count == 0)
        #expect(try await whoami(connection) == "kbdpw")
        expectNotWaiting()
        await connection.close()
    }

    @Test func wrongPassword() async throws {
        #expect(await error(open(server("kbdpw"), password: "wrong")) == .authFailed)
        #expect(asker.asked.count == 0)
        expectNotWaiting()
    }

    // MARK: Password, then a code

    @Test func codeIsAsked() async throws {
        let opening = open(server("pwcode"), password: stand.pwcodePassword)
        try await eventually { asker.asked.count == 1 }
        let question = try #require(asker.asked.all.first)
        #expect(question.prompts.count == 1)
        #expect(question.prompts[0].text.lowercased().contains("code"))
        #expect(!question.prompts[0].isVisible)
        #expect(!question.isRetry)
        try await asker.answer([code])
        let connection = try await opening.value
        #expect(connection.signInNeededAnswer)
        #expect(asker.asked.count == 1, "the saved password answered its own question")
        #expect(try await whoami(connection) == "pwcode")
        expectAnsweredAndDone()
        await connection.close()
    }

    @Test func wrongCodeThenRight() async throws {
        let opening = open(server("pwcode"), password: stand.pwcodePassword)
        try await asker.answer([wrongCode])
        try await asker.answer([code])
        let connection = try await opening.value
        #expect(asker.asked.all.map(\.isRetry) == [false, true])
        #expect(asker.asked.all.map { $0.prompts.count } == [1, 1])
        #expect(connection.signInNeededAnswer)
        expectAnsweredAndDone()
        await connection.close()
    }

    /// Hostdeck's own limit of three attempts ends it: the stand's MaxAuthTries is higher. The
    /// saved password answers the first two attempts; the third asks for it too. Only the first
    /// question after a refusal is marked as a retry, so the code asked after that password is not.
    @Test func threeWrongCodes() async throws {
        let opening = open(server("pwcode"), password: stand.pwcodePassword)
        try await asker.answer([wrongCode])
        try await asker.answer([wrongCode])
        try await asker.answer([stand.pwcodePassword])
        try await asker.answer([wrongCode])
        #expect(await error(opening) == .answerRefused)
        let asked = asker.asked.all
        #expect(asked.count == 4)
        #expect(asked.map(\.isRetry) == [false, true, true, false])
        #expect(asked.map { $0.prompts[0].text.lowercased().contains("password") } == [false, false, true, false])
        expectAnsweredAndDone()
    }

    /// A password changed on the server: the code is asked for all the same, so only the third
    /// attempt, with the new password typed in the window, shows which of the two was wrong.
    @Test func changedPasswordTypedInTheWindow() async throws {
        let target = server("pwlate")
        let opening = open(target, password: "old password")
        try await asker.answer([code])
        try await asker.answer([code])
        try await asker.answer([stand.pwlatePassword])
        try await asker.answer([code])
        let connection = try await opening.value
        #expect(connection.savedPasswordsRefused == [target.id])
        #expect(asker.asked.all.map { $0.prompts[0].text.lowercased().contains("password") } == [false, false, true, false])
        await connection.close()
    }

    @Test func samePasswordTypedAfterWrongCodes() async throws {
        let opening = open(server("pwcode"), password: stand.pwcodePassword)
        try await asker.answer([wrongCode])
        try await asker.answer([wrongCode])
        try await asker.answer([stand.pwcodePassword])
        try await asker.answer([code])
        let connection = try await opening.value
        #expect(connection.savedPasswordsRefused.isEmpty, "the codes were wrong, not the password")
        await connection.close()
    }

    // MARK: A key, then a code or a password

    @Test func keyThenCode() async throws {
        let opening = open(server("keycode", auth: keyAuth()))
        try await eventually { asker.asked.count == 1 }
        #expect(asker.asked.all[0].prompts[0].text.lowercased().contains("code"))
        try await asker.answer([code])
        let connection = try await opening.value
        #expect(connection.signInNeededAnswer)
        #expect(try await whoami(connection) == "keycode")
        expectAnsweredAndDone()
        await connection.close()
    }

    @Test func keyThenPasswordTypedInTheWindow() async throws {
        let opening = open(server("keypass", auth: keyAuth()))
        try await eventually { asker.asked.count == 1 }
        let question = try #require(asker.asked.all.first)
        #expect(question.prompts.count == 1)
        #expect(question.prompts[0].text.lowercased().contains("password"))
        #expect(!question.prompts[0].isVisible)
        try await asker.answer([stand.keypassPassword])
        let connection = try await opening.value
        #expect(connection.signInNeededAnswer)
        #expect(try await whoami(connection) == "keypass")
        expectAnsweredAndDone()
        await connection.close()
    }

    @Test func keyTheServerDoesNotKnow() async throws {
        let path = resolvePath(stand.unlistedKeyPath).path
        let opening = open(server("keycode", auth: .keyFile(path: path)))
        #expect(await error(opening) == .keyRejected(path: path, user: "keycode"))
        #expect(asker.asked.count == 0)
        expectNotWaiting()
    }

    // MARK: A message before the question

    @Test func messageComesWithTheQuestion() async throws {
        let opening = open(server("notice"))
        try await eventually { asker.asked.count == 1 }
        let question = try #require(asker.asked.all.first)
        // OpenSSH folds a PAM message into the text of the prompt that follows it; the instruction
        // field of the round stays empty.
        #expect(question.message.isEmpty)
        #expect(question.prompts.count == 1)
        let text = question.prompts[0].text
        #expect(text.hasPrefix("Notice from the stand: this server asks for a one-time code."))
        #expect(text.hasSuffix("Verification code:"))
        try await asker.answer([code])
        let connection = try await opening.value
        #expect(connection.signInNeededAnswer)
        #expect(try await whoami(connection) == "notice")
        expectAnsweredAndDone()
        await connection.close()
    }

    // MARK: Nobody to answer, a person who gives up, a server that loses patience

    @Test func nobodyToAsk() async throws {
        let opening = open(server("pwcode"), password: stand.pwcodePassword, canAsk: false)
        #expect(await error(opening) == .signInNeedsAnswer)
        let keyOpening = open(server("keycode", auth: keyAuth()), canAsk: false)
        #expect(await error(keyOpening) == .signInNeedsAnswer)
    }

    @Test func cancelledInTheWindow() async throws {
        let opening = open(server("pwcode"), password: stand.pwcodePassword)
        try await asker.answer(nil)
        #expect(await error(opening) == .cancelled)
        expectNotWaiting()
    }

    /// The second port ends a sign-in that takes longer than 5 seconds. A question nobody answers
    /// is withdrawn when it happens, and the error says the server gave up.
    @Test func serverGivesUpWhileAsking() async throws {
        let started = ContinuousClock.now
        let opening = open(server("pwcode", port: stand.twoFactorGracePort), password: stand.pwcodePassword)
        try await eventually { asker.asked.count == 1 }
        #expect(await error(opening) == .answerTimedOut)
        #expect(ContinuousClock.now - started < .seconds(10))
        try await eventually { asker.withdrawn.count == 1 }
        #expect(asker.asked.count == 1)
        try await asker.answer([code])  // too late for anybody
        expectNotWaiting()
    }
}
