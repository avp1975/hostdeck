import Foundation
import HostdeckCore
import NIOCore
import NIOEmbedded
import NIOSSH
import Testing
@testable import HostdeckSSH

/// The sign-in as NIOSSH drives it: requests, questions and the ways they end. No network. The
/// loop is NIO's test loop that other threads may use, because the answers come from a task;
/// like every NIO loop it stops a debug build when a promise is never completed.
@Suite("Sign-in delegate", .english)
struct SignInDelegateTests {
    /// What the delegate gave NIOSSH to send.
    private enum Sent: Equatable {
        case none, questions, password(String), key, failed
    }

    private enum Answer: Equatable {
        case sent([String]), failed
    }

    private struct SignIn {
        let loop = NIOAsyncTestingEventLoop()
        let attempt: ConnectAttempt
        let asker = QuestionAsker()
        let requests = Recorder<Bool>()
        /// The errors answers failed with.
        let errors = Recorder<String>()
        let delegate: SignInDelegate
        private let canAsk: Bool

        init(_ login: SignInPlan.Login = .password, password: String? = "stored", canAsk: Bool = true,
             timeout: Duration = .seconds(15)) {
            attempt = ConnectAttempt(timeout: timeout)
            self.canAsk = canAsk
            let requests = requests
            let key = NIOSSHPrivateKey(ed25519Key: .init())
            delegate = SignInDelegate(
                user: "deploy",
                login: LinkLogin(login: login, password: login == .password ? password : nil,
                                 key: { _ in .custom(SingleKeyOffer(user: "deploy", key: key)) }),
                questions: canAsk ? asker.questions : nil, attempt: attempt,
                authAttempted: { requests.append(true) })
        }

        /// NIOSSH asks for the next request.
        @discardableResult
        func request(_ methods: NIOSSHAvailableUserAuthenticationMethods = .all,
                     partialSuccess: Bool = false) async throws -> Recorder<Sent> {
            let sent = Recorder<Sent>()
            let methods = UncheckedBox(methods)
            try await loop.executeInContext {
                let promise = loop.makePromise(of: NIOSSHUserAuthenticationOffer?.self)
                promise.futureResult.whenComplete { result in
                    guard case .success(let offer?) = result else { return sent.append(.failed) }
                    if offer.keyboardInteractive != nil { return sent.append(.questions) }
                    switch offer.offer {
                    case .none: sent.append((offer.followUpDelegate as? SignInDelegate) === delegate ? .none : .failed)
                    case .password(let password): sent.append(.password(password.password))
                    case .privateKey: sent.append(.key)
                    case .hostBased: sent.append(.failed)
                    }
                }
                delegate.nextAuthenticationType(availableMethods: methods.value, partialSuccess: partialSuccess,
                                                nextChallengePromise: promise)
            }
            return sent
        }

        /// The server asks.
        @discardableResult
        func challenge(name: String = "", _ instruction: String,
                       _ prompts: [(String, visible: Bool)]) async throws -> Recorder<Answer> {
            let answers = Recorder<Answer>(), errors = errors
            let prompts = prompts.map { NIOSSHKeyboardInteractivePrompt(prompt: $0.0, echo: $0.visible) }
            try await loop.executeInContext {
                let promise = loop.makePromise(of: [String].self)
                promise.futureResult.whenComplete { result in
                    switch result {
                    case .success(let sent): answers.append(.sent(sent))
                    case .failure(let error):
                        errors.append(String(describing: type(of: error)))
                        answers.append(.failed)
                    }
                }
                delegate.respondToKeyboardInteractiveChallenge(
                    .init(name: name, instruction: instruction, languageTag: "", prompts: prompts),
                    responsePromise: promise)
            }
            return answers
        }

        @discardableResult
        func challenge(_ prompts: [(String, visible: Bool)]) async throws -> Recorder<Answer> {
            try await challenge("", prompts)
        }

        /// The sign-in up to the server's first question.
        func startQuestions() async throws {
            try await request()
            if case .password = login {
                // With nobody to ask, the server's questions come first only when it takes nothing else.
                let methods: NIOSSHAvailableUserAuthenticationMethods = canAsk
                    ? [.password, .keyboardInteractive] : [.keyboardInteractive]
                #expect(try await request(methods).all == [.questions])
            } else {
                #expect(try await request([.publicKey]).all == [.key])
                #expect(try await request([.keyboardInteractive], partialSuccess: true).all == [.questions])
            }
        }

        var login: SignInPlan.Login { delegate.login }

        func connectionEnds(_ error: Error? = nil) async throws {
            try await loop.executeInContext { delegate.connectionEnded(by: error) }
        }

        func signedIn() async throws {
            try await loop.executeInContext { delegate.signedIn() }
        }

        /// Lets everything already under way on other threads reach the loop.
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(30))
            await loop.run()
        }
    }

    private static let key = SignInPlan.Login.key(path: "/k/id", user: "deploy")
    private static let code = [("Verification code: ", visible: false)]
    private static let password = [("Password: ", visible: false)]

    private func question(_ prompts: [(String, visible: Bool)], retry: Bool = false) -> ServerQuestion {
        ServerQuestion(message: "", prompts: prompts.map { .init(text: $0.0, isVisible: $0.visible) }, isRetry: retry)
    }

    // MARK: Requests

    @Test func firstRequestAsksForTheMethods() async throws {
        let signIn = SignIn()
        #expect(try await signIn.request().all == [.none])
        #expect(signIn.requests.count == 1)
        #expect(try await signIn.request([.password]).all == [.password("stored")])
        #expect(signIn.requests.count == 1, "only the first request is reported")
        #expect(signIn.attempt.failure == nil)
    }

    @Test func refusalIsRecorded() async throws {
        let signIn = SignIn(Self.key)
        try await signIn.request()
        #expect(try await signIn.request([.publicKey]).all == [.key])
        #expect(try await signIn.request([.publicKey]).all == [.failed])
        #expect(signIn.attempt.failure == .keyRejected(path: "/k/id", user: "deploy"))
    }

    @Test func typedPasswordAfterAKey() async throws {
        let signIn = SignIn(Self.key)
        try await signIn.request()
        try await signIn.request([.publicKey])
        let sent = try await signIn.request([.password], partialSuccess: true)
        try await signIn.asker.answer(["typed"])
        try await eventually { sent.all == [.password("typed")] }
        #expect(signIn.asker.asked.all == [question([("Password", visible: false)])])
        #expect(signIn.asker.waiting.all == [true])
        #expect(signIn.delegate.neededAnswer)

        let again = try await signIn.request([.password])
        #expect(signIn.asker.waiting.all == [true, false])
        try await signIn.asker.answer(["typed again"])
        try await eventually { again.all == [.password("typed again")] }
        #expect(signIn.asker.asked.all.last?.isRetry == true)
        try await signIn.signedIn()
        #expect(signIn.attempt.failure == nil)
    }

    // MARK: The saved password

    @Test func savedPasswordAnswersItsQuestion() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        #expect(try await signIn.challenge("PAM Authentication", Self.password).all == [.sent(["stored"])])
        // OpenSSH ends a PAM sign-in with an empty round.
        #expect(try await signIn.challenge([]).all == [.sent([])])
        try await signIn.signedIn()
        #expect(signIn.asker.asked.count == 0)
        #expect(!signIn.delegate.neededAnswer)
    }

    @Test func savedPasswordNeedsNobodyToAsk() async throws {
        let signIn = SignIn(canAsk: false)
        try await signIn.startQuestions()
        #expect(try await signIn.challenge(Self.password).all == [.sent(["stored"])])
        #expect(try await signIn.challenge([]).all == [.sent([])])
        #expect(signIn.attempt.failure == nil)
    }

    @Test(arguments: [0, 1, 2])
    func answersLandOnTheirPrompts(passwordAt index: Int) async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        var prompts = [("Verification code: ", visible: false), ("Your name: ", visible: true)]
        prompts.insert(("Password: ", visible: false), at: index)
        let answers = try await signIn.challenge(prompts)
        try await signIn.asker.answer(["123456", "Ann"])
        try await eventually { answers.count == 1 }
        var expected = ["123456", "Ann"]
        expected.insert("stored", at: index)
        #expect(answers.all == [.sent(expected)])
        #expect(signIn.asker.asked.all == [question([("Verification code:", visible: false), ("Your name:", visible: true)])])
        #expect(signIn.delegate.neededAnswer)
    }

    @Test func savedPasswordIsSentOncePerAttempt() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        #expect(try await signIn.challenge(Self.password).all == [.sent(["stored"])])
        let second = try await signIn.challenge(Self.password + Self.password)
        try await signIn.asker.answer(["a", "b"])
        try await eventually { second.all == [.sent(["a", "b"])] }
        // Refused: a new attempt may use it again.
        #expect(try await signIn.request([.keyboardInteractive]).all == [.questions])
        #expect(try await signIn.challenge(Self.password).all == [.sent(["stored"])])
    }

    @Test func savedPasswordStaysOutOfOtherQuestions() async throws {
        for prompt in [("Password: ", visible: true), ("New password: ", visible: false), ("Password & code: ", visible: false)] {
            let signIn = SignIn()
            try await signIn.startQuestions()
            let answers = try await signIn.challenge([prompt])
            try await signIn.asker.answer(["typed"])
            try await eventually { answers.all == [.sent(["typed"])] }
        }
        // A login by key has no password to fill in.
        let signIn = SignIn(Self.key)
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.password)
        try await signIn.asker.answer(["typed"])
        try await eventually { answers.all == [.sent(["typed"])] }
    }

    @Test func refusedSavedPasswordIsAuthFailed() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge(Self.password)
        #expect(try await signIn.request([.password, .keyboardInteractive]).all == [.failed])
        #expect(signIn.attempt.failure == .authFailed)
    }

    /// The second step is the person's, even when it asks for "the password" again.
    @Test func savedPasswordStaysOutOfTheSecondStep() async throws {
        let signIn = SignIn()
        try await signIn.request()
        #expect(try await signIn.request([.password]).all == [.password("stored")])
        #expect(try await signIn.request([.keyboardInteractive], partialSuccess: true).all == [.questions])
        let answers = try await signIn.challenge(Self.password)
        try await signIn.asker.answer(["second"])
        try await eventually { answers.all == [.sent(["second"])] }
        #expect(try await signIn.request([.keyboardInteractive]).all == [.questions])
        #expect(signIn.attempt.failure == nil)
    }

    /// What the server said around the question the saved password answered.
    @Test func textAroundTheSavedPasswordIsKept() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let asked = "Your password expires in 3 days.\nSee the wiki.\nPassword: "
        #expect(try await signIn.challenge(name: "PAM", "Hello", [(asked, visible: false)]).all == [.sent(["stored"])])
        #expect(!signIn.delegate.neededAnswer)
        #expect(signIn.asker.asked.count == 0)
        let code = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { code.count == 1 }
        #expect(signIn.asker.asked.all.map(\.message) == ["PAM\nHello\nYour password expires in 3 days.\nSee the wiki."])
    }

    @Test func textAroundTheSavedPasswordInTheSameWindow() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge("Hello", [("Expires soon.\nPassword: ", visible: false)] + Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.all == [.sent(["stored", "1"])] }
        #expect(signIn.asker.asked.all.map(\.message) == ["Hello\nExpires soon."])
    }

    @Test func textAroundTheSavedPasswordAsksNobody() async throws {
        let signIn = SignIn(canAsk: false)
        try await signIn.startQuestions()
        #expect(try await signIn.challenge([("Expires soon.\nPassword: ", visible: false)]).all == [.sent(["stored"])])
        try await signIn.signedIn()
        #expect(!signIn.delegate.neededAnswer)
    }

    /// Refused with the code twice, then signed in with `typed` for the password.
    private func signedInAtLast(typing typed: String, saved: String = "stored", inOneRound: Bool) async throws -> SignIn {
        let signIn = SignIn(password: saved)
        try await signIn.startQuestions()
        for round in 1...3 {
            if inOneRound {
                let answers = try await signIn.challenge(Self.password + Self.code)
                try await signIn.asker.answer(round == 3 ? [typed, "1"] : ["1"])
                try await eventually { answers.count == 1 }
            } else {
                let password = try await signIn.challenge(Self.password)
                if round == 3 { try await signIn.asker.answer([typed]) }
                try await eventually { password.count == 1 }
                let code = try await signIn.challenge(Self.code)
                try await signIn.asker.answer(["1"])
                try await eventually { code.count == 1 }
            }
            #expect(!signIn.delegate.savedPasswordRefused)
            if round < 3 { try await signIn.request([.keyboardInteractive]) }
        }
        try await signIn.signedIn()
        return signIn
    }

    @Test(arguments: [true, false])
    func anotherPasswordAccepted(inOneRound: Bool) async throws {
        #expect(try await signedInAtLast(typing: "new", inOneRound: inOneRound).delegate.savedPasswordRefused)
        // The codes were wrong, and the password is the same.
        #expect(try await !signedInAtLast(typing: "stored", inOneRound: inOneRound).delegate.savedPasswordRefused)
        // Looks the same, but the server gets other bytes.
        #expect(try await signedInAtLast(typing: "caf\u{E9}", saved: "cafe\u{301}", inOneRound: inOneRound)
            .delegate.savedPasswordRefused)
    }

    // MARK: Questions

    @Test func refusedCodeIsAskedThreeTimes() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        for round in 1...3 {
            let password = try await signIn.challenge(Self.password)
            if round == 3 {
                // The stored password may be what is wrong.
                try await signIn.asker.answer(["typed"])
                try await eventually { password.all == [.sent(["typed"])] }
            } else {
                #expect(password.all == [.sent(["stored"])])
            }
            let code = try await signIn.challenge(Self.code)
            try await signIn.asker.answer(["00000\(round)"])
            try await eventually { code.all == [.sent(["00000\(round)"])] }
            let next = try await signIn.request([.keyboardInteractive])
            #expect(next.all == [round == 3 ? .failed : .questions])
        }
        #expect(signIn.attempt.failure == .answerRefused)
        // Only the first window of an attempt says that the last one was refused.
        #expect(signIn.asker.asked.all == [
            question([("Verification code:", visible: false)]),
            question([("Verification code:", visible: false)], retry: true),
            question([("Password:", visible: false)], retry: true),
            question([("Verification code:", visible: false)]),
        ])
    }

    @Test func messageWithoutQuestionsIsShownWithTheNext() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        #expect(try await signIn.challenge(name: "Notice", "Maintenance\u{1B}[2J at noon", []).all == [.sent([])])
        #expect(signIn.asker.waiting.all == [true])
        #expect(signIn.asker.asked.count == 0)
        let answers = try await signIn.challenge(name: " ", "Enter\u{202E} the code", Self.code)
        #expect(signIn.asker.waiting.all == [true, false])
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        let more = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["2"])
        try await eventually { more.count == 1 }
        #expect(signIn.asker.asked.all.map(\.message) == ["Notice\nMaintenance[2J at noon\nEnter the code", ""])
    }

    /// The server waits for something nobody does: the attempt does not wait with it.
    @Test func messageWithNobodyToReadIt() async throws {
        let signIn = SignIn(canAsk: false)
        try await signIn.startQuestions()
        #expect(try await signIn.challenge("A request was sent to your phone", []).all == [.sent([])])
        await signIn.loop.advanceTime(by: .milliseconds(1900))
        #expect(signIn.attempt.failure == nil)
        await signIn.loop.advanceTime(by: .milliseconds(200))
        #expect(signIn.attempt.failure == .signInNeedsAnswer)
    }

    /// "Your password will expire in 5 days." on the way in. Nobody is needed for that.
    @Test(arguments: [true, false])
    func messageTheServerDoesNotWaitAfter(canAsk: Bool) async throws {
        let signIn = SignIn(canAsk: canAsk)
        try await signIn.startQuestions()
        try await signIn.challenge(Self.password)
        #expect(try await signIn.challenge("Your password will expire in 5 days.", []).all == [.sent([])])
        await signIn.loop.advanceTime(by: .milliseconds(1900))
        try await signIn.signedIn()
        await signIn.loop.advanceTime(by: .seconds(10))
        #expect(!signIn.delegate.neededAnswer)
        #expect(signIn.attempt.failure == nil)
    }

    /// A request on the phone, confirmed. An empty round in between changes nothing.
    @Test func messageTheServerWaitsAfter() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge("Enter 42 in the app", [])
        await signIn.loop.advanceTime(by: .seconds(1))
        try await signIn.challenge([])
        await signIn.loop.advanceTime(by: .milliseconds(1100))
        try await signIn.signedIn()
        #expect(signIn.delegate.neededAnswer)
        #expect(signIn.attempt.failure == nil)
    }

    /// Time that passes after the server went on is not the message's.
    @Test func waitAfterAMessageEndsWhenTheServerGoesOn() async throws {
        let signIn = SignIn(canAsk: false)
        try await signIn.startQuestions()
        try await signIn.challenge("Notice", [])
        await signIn.loop.advanceTime(by: .seconds(1))
        #expect(try await signIn.challenge(Self.password).all == [.sent(["stored"])])
        await signIn.loop.advanceTime(by: .seconds(10))
        #expect(signIn.attempt.failure == nil)
        try await signIn.challenge("Notice", [])
        try await signIn.connectionEnds()
        await signIn.loop.advanceTime(by: .seconds(10))
        #expect(signIn.attempt.failure == nil)
    }

    // MARK: Messages no window shows

    /// Known by the time the waiting starts, and still when the server refuses.
    @Test func messageWithoutAQuestionIsToldAtOnce() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge(name: "Sign-in", "Enter 42\u{1B} in the app", [])
        #expect(signIn.asker.unseen.all == ["Sign-in\nEnter 42 in the app"])
        #expect(signIn.asker.waiting.all == [true])
        #expect(try await signIn.request([.keyboardInteractive]).all == [.failed])
        #expect(signIn.attempt.failure == .signInRefused)
        try await signIn.connectionEnds()
        #expect(signIn.asker.unseen.count == 1)
    }

    @Test func messageBeforeARefusalIsTold() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge([("Welcome.\nPassword: ", visible: false)])
        #expect(signIn.asker.unseen.all == ["Welcome."], "the saved password answered, so no window shows it")
        try await signIn.challenge("The account is locked.", [])
        #expect(try await signIn.request([.keyboardInteractive]).all == [.failed])
        #expect(signIn.asker.unseen.all.last == "Welcome.\nThe account is locked.")
    }

    @Test func messageAWindowShowsIsNotUnseen() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge("Notice", [])
        let answers = try await signIn.challenge("Enter the code", Self.code)
        #expect(signIn.asker.unseen.all == ["Notice", ""])
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        #expect(signIn.asker.unseen.count == 2)
    }

    @Test func successLeavesNothingUnseen() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge("Your password will expire in 5 days.", [])
        try await signIn.signedIn()
        #expect(signIn.asker.unseen.all == ["Your password will expire in 5 days.", ""])
        #expect(signIn.asker.waiting.all == [true, false])
    }

    // MARK: The saved password as the last resort

    @Test func savedPasswordAfterQuestionsAboutSomethingElse() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        for round in 1...3 {
            let answers = try await signIn.challenge([("S/Key challenge 97: ", visible: false)])
            try await signIn.asker.answer(["word"])
            try await eventually { answers.count == 1 }
            #expect(try await signIn.request([.password, .keyboardInteractive]).all
                == [round == 3 ? .password("stored") : .questions])
        }
        #expect(signIn.asker.waiting.all.last == false)
        try await signIn.signedIn()
        #expect(!signIn.delegate.neededAnswer)
        #expect(signIn.attempt.failure == nil)
    }

    /// The server waited for a request on the phone, then refused: denied or expired. The
    /// password by itself might send another request, with nothing on the screen to say why.
    @Test func noLastResortAfterAWaitForAConfirmation() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge("Approve the request on your phone.", [])
        await signIn.loop.advanceTime(by: .milliseconds(2100))
        #expect(try await signIn.request([.password, .keyboardInteractive]).all == [.failed])
        #expect(signIn.attempt.failure == .signInRefused)
    }

    /// A notice the server went past at once says nothing about a phone.
    @Test func lastResortAfterANotice() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge("Your password will expire in 5 days.", [])
        await signIn.loop.advanceTime(by: .milliseconds(1900))
        #expect(try await signIn.request([.password, .keyboardInteractive]).all == [.password("stored")])
    }

    @Test func noLastResortAfterCancel() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge([("S/Key challenge 97: ", visible: false)])
        try await signIn.asker.answer(nil)
        try await eventually { answers.all == [.failed] }
        #expect(try await signIn.request([.password, .keyboardInteractive]).all == [.failed])
        #expect(signIn.attempt.failure == .cancelled)
    }

    @Test func noLastResortWhenTheServerGaveUpOnTheQuestion() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge([("S/Key challenge 97: ", visible: false)])
        try await eventually { signIn.asker.asked.count == 1 }
        #expect(try await signIn.request([.password, .keyboardInteractive]).all == [.failed])
        #expect(signIn.attempt.failure == .answerTimedOut)
        try await signIn.asker.answer(["late"])
        try await signIn.settle()
    }

    @Test func longTextsAreCut() async throws {
        let signIn = SignIn(Self.key)
        try await signIn.startQuestions()
        for _ in 1...3 { try await signIn.challenge(String(repeating: "m", count: 1500), []) }
        let answers = try await signIn.challenge([(String(repeating: "p", count: 600), visible: true)])
        try await signIn.asker.answer([""])
        try await eventually { answers.count == 1 }
        let asked = try #require(signIn.asker.asked.all.first)
        #expect(asked.message.count == ServerQuestion.maxMessageLength)
        #expect(asked.prompts.map(\.text.count) == [ServerQuestion.maxPromptLength])
    }

    /// What belongs to the question itself is never pushed out by what was said before it.
    @Test func ownTextOfAQuestionIsKeptWhole() async throws {
        let signIn = SignIn(Self.key)
        try await signIn.startQuestions()
        func ask(after notice: String, _ own: String) async throws -> String {
            try await signIn.challenge(notice, [])
            let answers = try await signIn.challenge(own, Self.code)
            try await signIn.asker.answer(["1"])
            try await eventually { answers.count == 1 }
            return try #require(signIn.asker.asked.all.last).message
        }
        let notice = String(repeating: "m", count: 3000), limit = ServerQuestion.maxMessageLength
        let short = try await ask(after: notice, "Challenge 4711")
        #expect(short == String(repeating: "m", count: limit - 16) + "\u{2026}\nChallenge 4711")
        #expect(short.count == limit)
        // No room for more than a scrap of the notice, but a short one fits.
        let long = String(repeating: "q", count: limit - 10)
        #expect(try await ask(after: notice, long) == long)
        #expect(try await ask(after: "Notice", long) == "Notice\n" + long)
        // Accents count too.
        let accents = String(repeating: "e" + String(repeating: "\u{301}", count: 13), count: 500) + " 4711"
        #expect(try await ask(after: notice, accents).hasSuffix("\n" + accents))
    }

    @Test func newerNoticeIsKeptWhole() async throws {
        let signIn = SignIn(Self.key)
        try await signIn.startQuestions()
        try await signIn.challenge(String(repeating: "m", count: 3000), [])
        try await signIn.challenge("Challenge 4711", [])
        let answers = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        #expect(signIn.asker.asked.all[0].message.hasSuffix("m\u{2026}\nChallenge 4711"))
    }

    @Test func promptsWithoutTextAreNamed() async throws {
        let signIn = SignIn(Self.key)
        try await signIn.startQuestions()
        let answers = try await signIn.challenge([("\u{200B} ", visible: false), ("", visible: true)])
        try await signIn.asker.answer(["a", "b"])
        try await eventually { answers.all == [.sent(["a", "b"])] }
        #expect(signIn.asker.asked.all == [question([("Password", visible: false), ("Answer", visible: true)])])
    }

    /// Their shown text is ours, not the server's, so it must not bring the stored password in.
    @Test func promptWithoutTextDoesNotGetTheSavedPassword() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge([("", visible: false)])
        try await signIn.asker.answer(["typed"])
        try await eventually { answers.all == [.sent(["typed"])] }
    }

    @Test func sixteenPromptsAtMost() async throws {
        var signIn = SignIn(Self.key)
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Array(repeating: Self.code[0], count: 16))
        try await signIn.asker.answer(Array(repeating: "1", count: 16))
        try await eventually { answers.all == [.sent(Array(repeating: "1", count: 16))] }

        signIn = SignIn()
        try await signIn.startQuestions()
        #expect(try await signIn.challenge(Array(repeating: Self.password[0], count: 17)).all == [.failed])
        #expect(signIn.attempt.failure == .signInRefused)
        #expect(signIn.asker.asked.count == 0)
    }

    @Test func nobodyToAsk() async throws {
        let signIn = SignIn(canAsk: false)
        try await signIn.startQuestions()
        #expect(try await signIn.challenge(Self.password + Self.code).all == [.failed], "nothing is sent, not even the password")
        #expect(signIn.attempt.failure == .signInNeedsAnswer)
    }

    /// OpenSSH ends every PAM sign-in with an empty round: no waiting text flashes for it.
    @Test func emptyRoundIsNotWaitedFor() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        #expect(try await signIn.challenge([]).all == [.sent([])])
        #expect(signIn.asker.waiting.all == [true, false])
        #expect(try #require(signIn.attempt.remaining) > .seconds(50))
    }

    @Test(arguments: ["", "Look at your phone"])
    func roundsWithoutQuestionsAreLimited(message: String) async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        for _ in 1...16 { #expect(try await signIn.challenge(message, []).all == [.sent([])]) }
        // A new attempt has its own.
        let code = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { code.count == 1 }
        try await signIn.request([.keyboardInteractive])
        for _ in 1...16 { #expect(try await signIn.challenge(message, []).all == [.sent([])]) }
        #expect(try await signIn.challenge(message, []).all == [.failed])
        #expect(signIn.attempt.failure == .answerRefused)
    }

    /// A step the server accepts without asking anybody anything gives it no new rounds.
    @Test func roundsWithoutQuestionsAreLimitedOverStepsNobodyWasAskedIn() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        for _ in 1...16 {
            #expect(try await signIn.challenge([]).all == [.sent([])])
            #expect(try await signIn.request([.keyboardInteractive], partialSuccess: true).all == [.questions])
        }
        #expect(try await signIn.challenge([]).all == [.failed])
        #expect(signIn.attempt.failure == .signInRefused, "nobody was asked anything")
    }

    @Test func roundsWithoutQuestionsStartAnewAfterAnAcceptedAnswer() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        for _ in 1...16 { try await signIn.challenge([]) }
        let code = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { code.count == 1 }
        try await signIn.request([.keyboardInteractive], partialSuccess: true)
        #expect(try await signIn.challenge([]).all == [.sent([])])
    }

    // MARK: Ends

    /// Nonsense on the connection is not a server out of patience; the ordinary mapping gets
    /// the error itself.
    @Test func brokenWhileAsking() async throws {
        struct Garbage: Error {}
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await eventually { signIn.asker.asked.count == 1 }
        try await signIn.connectionEnds(Garbage())
        #expect(signIn.attempt.failure == nil)
        #expect(answers.all == [.failed])
        #expect(signIn.errors.all == ["Garbage"])
        try await eventually { signIn.asker.withdrawn.count == 1 }
        try await signIn.asker.answer(["late"])
        try await signIn.settle()
        #expect(answers.count == 1)
    }

    @Test func cancel() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(nil)
        try await eventually { answers.all == [.failed] }
        #expect(signIn.attempt.failure == .cancelled)
        #expect(signIn.asker.waiting.count == 0)
        #expect(!signIn.delegate.neededAnswer)
    }

    @Test(arguments: [0, 1, 3])
    func wrongNumberOfAnswersIsNotSent(count: Int) async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code + Self.code)
        try await signIn.asker.answer(Array(repeating: "1", count: count))
        try await eventually { answers.all == [.failed] }
        #expect(signIn.attempt.failure == .cancelled)
    }

    @Test(arguments: [nil, IOError(errnoCode: ECONNRESET, reason: "read")])
    func closedWhileAsking(error: IOError?) async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await eventually { signIn.asker.asked.count == 1 }
        try await signIn.connectionEnds(error)
        #expect(answers.all == [.failed])
        #expect(signIn.attempt.failure == .answerTimedOut)
        try await eventually { signIn.asker.withdrawn.count == 1 }
        try await signIn.asker.answer(["late"])
        try await signIn.settle()
        #expect(answers.all == [.failed])
        #expect(signIn.asker.waiting.count == 0)
    }

    @Test func refusedWhileAsking() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await eventually { signIn.asker.asked.count == 1 }
        #expect(try await signIn.request([.password, .keyboardInteractive]).all == [.failed])
        #expect(answers.count == 1)
        #expect(signIn.attempt.failure == .answerTimedOut)
        try await eventually { signIn.asker.withdrawn.count == 1 }
        try await signIn.asker.answer(["late"])
        try await signIn.settle()
        #expect(answers.count == 1)
        #expect(signIn.asker.asked.count == 1)
    }

    @Test func acceptedWhileAsking() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await eventually { signIn.asker.asked.count == 1 }
        try await signIn.signedIn()
        #expect(answers.count == 1)
        #expect(signIn.attempt.failure == nil)
        try await eventually { signIn.asker.withdrawn.count == 1 }
        try await signIn.asker.answer(["late"])
        // The connection lives on and is closed much later.
        try await signIn.connectionEnds()
        #expect(signIn.attempt.failure == nil)
        #expect(signIn.asker.waiting.count == 0)
    }

    @Test func abortedWhileAsking() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await eventually { signIn.asker.asked.count == 1 }
        signIn.attempt.record(.cancelled)
        try await eventually { signIn.asker.withdrawn.count == 1 }
        try await signIn.asker.answer(["late"])
        try await eventually { answers.all == [.failed] }
        #expect(signIn.attempt.failure == .cancelled)
        #expect(signIn.asker.waiting.count == 0)
        // What the server still sends is answered no more.
        #expect(try await signIn.challenge(Self.password).all == [.failed])
        #expect(try await signIn.request([.keyboardInteractive]).all == [.failed])
        #expect(signIn.asker.asked.count == 1)
    }

    /// Servers hang up right after a wrong code when no more attempts are allowed.
    @Test(arguments: [nil, IOError(errnoCode: ECONNRESET, reason: "read")])
    func closedAfterAnAnswer(error: IOError?) async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        #expect(signIn.asker.waiting.all == [true])
        try await signIn.connectionEnds(error)
        #expect(signIn.attempt.failure == .answerRefused)
        #expect(signIn.asker.waiting.all == [true, false])
    }

    @Test func closedAfterAnAcceptedAnswer() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        try await signIn.request([.keyboardInteractive], partialSuccess: true)
        try await signIn.connectionEnds()
        #expect(signIn.attempt.failure == nil, "left to the ordinary mapping")
    }

    @Test func closedAfterTheSavedPassword() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        try await signIn.challenge(Self.password)
        try await signIn.connectionEnds()
        #expect(signIn.attempt.failure == nil, "left to the ordinary mapping")
    }

    @Test func timeoutWhileWaitingStaysATimeout() async throws {
        let signIn = SignIn()
        try await signIn.startQuestions()
        let answers = try await signIn.challenge(Self.code)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        signIn.attempt.record(.timeout)
        try await signIn.connectionEnds()
        #expect(signIn.attempt.failure == .timeout)
        #expect(signIn.asker.waiting.all == [true, false])
    }

    // MARK: The clock

    @Test func clockStopsWhileAsking() async throws {
        let signIn = SignIn(timeout: .seconds(15))
        try await signIn.startQuestions()
        #expect(signIn.attempt.remaining.map { $0 < .seconds(15) } == true)
        let answers = try await signIn.challenge(Self.code)
        #expect(signIn.attempt.remaining == nil)
        try await signIn.asker.answer(["1"])
        try await eventually { answers.count == 1 }
        let left = try #require(signIn.attempt.remaining)
        #expect(left > .seconds(50) && left <= .seconds(60))
    }

    @Test func everyAnswerLeavesTimeForTheServer() async throws {
        for prompts in [Self.password, []] {
            let signIn = SignIn(timeout: .seconds(15))
            try await signIn.startQuestions()
            try await signIn.challenge(prompts)
            #expect(try #require(signIn.attempt.remaining) > .seconds(50))
        }
    }

    @Test func allowAtLeastNeverShortens() throws {
        let attempt = ConnectAttempt(timeout: .seconds(100))
        attempt.allowAtLeast(.seconds(60))
        #expect(try #require(attempt.remaining) > .seconds(90))
        attempt.allowAtLeast(.seconds(120))
        #expect(try #require(attempt.remaining) > .seconds(110))
        attempt.pauseClock()
        attempt.allowAtLeast(.seconds(200))
        #expect(attempt.remaining == nil, "a paused clock stays paused")
        attempt.resumeClock()
        #expect(try #require(attempt.remaining) > .seconds(190))
    }
}
