import HostdeckCore
import NIOSSH
import Testing
@testable import HostdeckSSH

/// Which sign-in step follows which answer of the server. No network.
@Suite("Sign-in plan", .english)
struct SignInPlanTests {
    private typealias Methods = NIOSSHAvailableUserAuthenticationMethods

    private static let key = SignInPlan.Login.key(path: "/k/id", user: "deploy")
    private static let agent = SignInPlan.Login.agent(keyName: "work (ED25519)", user: "deploy")

    /// A plan whose `none` request was answered with the server's `methods`, and the step chosen then.
    private func started(_ login: SignInPlan.Login, canAsk: Bool = true,
                         _ methods: NIOSSHAvailableUserAuthenticationMethods) -> (SignInPlan, SignInPlan.Step) {
        var plan = SignInPlan(login: login, canAsk: canAsk)
        _ = plan.next(available: .all, partialSuccess: false)
        let step = plan.next(available: methods, partialSuccess: false)
        return (plan, step)
    }

    // MARK: The first step

    @Test(arguments: [SignInPlan.Login.password, key, agent])
    func asksForTheMethodsFirst(login: SignInPlan.Login) {
        for canAsk in [true, false] {
            var plan = SignInPlan(login: login, canAsk: canAsk)
            // The first call has every method and tells nothing about the server.
            #expect(plan.next(available: .all, partialSuccess: false) == .askMethods)
        }
    }

    @Test func passwordPrefersQuestions() {
        #expect(started(.password, [.publicKey, .password, .keyboardInteractive]).1 == .questions)
        #expect(started(.password, [.keyboardInteractive]).1 == .questions)
        // The stored password may be all the server asks for.
        #expect(started(.password, canAsk: false, [.password, .keyboardInteractive]).1 == .questions)
    }

    @Test func passwordWithoutQuestions() {
        #expect(started(.password, [.publicKey, .password]).1 == .password(typed: false))
    }

    @Test func passwordNotOffered() {
        #expect(started(.password, [.publicKey, .hostBased]).1
            == .fail(.authMethodNotOffered(method: .password, offered: ["publickey", "hostbased"])))
        #expect(started(.password, []).1 == .fail(.authMethodNotOffered(method: .password, offered: [])))
    }

    @Test(arguments: [key, agent])
    func keyIsOfferedWhenTheServerTakesKeys(login: SignInPlan.Login) {
        #expect(started(login, [.publicKey, .password, .keyboardInteractive]).1 == .key)
        #expect(started(login, [.password, .keyboardInteractive]).1
            == .fail(.authMethodNotOffered(method: .publicKey, offered: ["password", "keyboard-interactive"])))
    }

    // MARK: Refusals without a person

    @Test func questionsRefusedUnaskedFallBackToPassword() {
        var (plan, _) = started(.password, [.password, .keyboardInteractive])
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .password(typed: false))
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .fail(.authFailed))
        #expect(!plan.neededAnswer)
    }

    @Test func questionsRefusedUnaskedWithNothingElse() {
        var (plan, _) = started(.password, [.publicKey, .keyboardInteractive])
        #expect(plan.next(available: [.publicKey, .keyboardInteractive], partialSuccess: false)
            == .fail(.authMethodNotOffered(method: .password, offered: ["publickey", "keyboard-interactive"])))
    }

    @Test func passwordRefused() {
        var (plan, _) = started(.password, [.password])
        #expect(plan.next(available: [.password], partialSuccess: false) == .fail(.authFailed))
    }

    /// The same password is not sent again through the `password` method.
    @Test func savedPasswordRefusedInQuestions() {
        var (plan, _) = started(.password, [.password, .keyboardInteractive])
        plan.noteQuestion(answeredByPerson: false)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .fail(.authFailed))
        #expect(!plan.neededAnswer)
    }

    @Test func keyRefused() {
        var (plan, _) = started(Self.key, [.publicKey, .password, .keyboardInteractive])
        #expect(plan.next(available: [.publicKey, .password, .keyboardInteractive], partialSuccess: false)
            == .fail(.keyRejected(path: "/k/id", user: "deploy")))
        (plan, _) = started(Self.agent, [.publicKey])
        #expect(plan.next(available: [.publicKey], partialSuccess: false)
            == .fail(.agentKeyRejected(name: "work (ED25519)", user: "deploy")))
    }

    // MARK: Accepted as one of several steps

    @Test(arguments: [key, agent])
    func partialSuccessOfAKey(login: SignInPlan.Login) {
        var (plan, _) = started(login, [.publicKey])
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: true) == .questions)
        (plan, _) = started(login, [.publicKey])
        #expect(plan.next(available: [.password], partialSuccess: true) == .password(typed: true))
        (plan, _) = started(login, [.publicKey])
        #expect(plan.next(available: [.hostBased], partialSuccess: true)
            == .fail(.authMethodNotOffered(method: .publicKey, offered: ["hostbased"])))
    }

    @Test func partialSuccessOfAPassword() {
        var (plan, _) = started(.password, [.password])
        #expect(plan.next(available: [.keyboardInteractive], partialSuccess: true) == .questions)
        (plan, _) = started(.password, [.password])
        #expect(plan.next(available: [.password], partialSuccess: true) == .password(typed: true))
        (plan, _) = started(.password, [.password])
        #expect(plan.next(available: [.publicKey], partialSuccess: true)
            == .fail(.authMethodNotOffered(method: .password, offered: ["publickey"])))
    }

    /// The second step's questions refused unasked: the password it also takes is typed, because
    /// the stored one belongs to the first step (or there is none).
    @Test func secondStepFallsBackToATypedPassword() {
        for login in [Self.key, .password] {
            var (plan, _) = started(login, login == .password ? [.password] : [.publicKey])
            _ = plan.next(available: [.password, .keyboardInteractive], partialSuccess: true)
            #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false)
                == .password(typed: true))
        }
    }

    // MARK: Answers of a person

    @Test func refusedAnswerIsAskedThreeTimes() {
        var (plan, _) = started(.password, [.password, .keyboardInteractive])
        #expect(plan.usesSavedPassword)
        #expect(!plan.isRetry)
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .questions)
        #expect(plan.usesSavedPassword)
        #expect(plan.isRetry)
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .questions)
        // Twice refused with the stored password: it may be what is wrong.
        #expect(!plan.usesSavedPassword)
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .fail(.answerRefused))
        #expect(plan.neededAnswer)
    }

    @Test func refusedTypedPasswordIsAskedThreeTimes() {
        var (plan, _) = started(Self.key, [.publicKey])
        _ = plan.next(available: [.password], partialSuccess: true)
        for _ in 1...2 {
            plan.noteQuestion(answeredByPerson: true)
            #expect(plan.next(available: [.password], partialSuccess: false) == .password(typed: true))
        }
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.password], partialSuccess: false) == .fail(.answerRefused))
    }

    /// Three attempts are for the whole sign-in: an accepted step between does not start them anew.
    @Test func attemptsAreCountedOverAllSteps() {
        var (plan, _) = started(.password, [.keyboardInteractive])
        for _ in 1...2 {
            plan.noteQuestion(answeredByPerson: true)
            _ = plan.next(available: [.keyboardInteractive], partialSuccess: false)
        }
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.keyboardInteractive], partialSuccess: true) == .questions)
        #expect(!plan.isRetry)
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.keyboardInteractive], partialSuccess: false) == .fail(.answerRefused))
    }

    @Test func refusedAnswerWhoseMethodIsGone() {
        var (plan, _) = started(.password, [.keyboardInteractive])
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.publicKey], partialSuccess: false) == .fail(.answerRefused))
    }

    /// A message (a request sent to a phone) that ended in a refusal: nobody typed anything, so
    /// nothing is repeated, and the password is not what was refused.
    @Test func refusedAfterAMessage() {
        var (plan, _) = started(.password, [.password, .keyboardInteractive])
        plan.noteQuestion(answeredByPerson: false)
        plan.noteMessage()
        #expect(plan.neededAnswer)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .fail(.answerRefused))
    }

    /// The saved password was the first step and did its part.
    @Test func savedPasswordIsNotUsedAfterTheFirstStep() {
        var (plan, _) = started(.password, [.password])
        #expect(plan.next(available: [.keyboardInteractive], partialSuccess: true) == .questions)
        #expect(!plan.usesSavedPassword)
        (plan, _) = started(.password, [.keyboardInteractive])
        plan.noteQuestion(answeredByPerson: false)
        #expect(plan.next(available: [.keyboardInteractive], partialSuccess: true) == .questions)
        #expect(!plan.usesSavedPassword)
    }

    /// A refused answer is the reason, not the saved password, which is not sent by another way.
    @Test func noPasswordMethodAfterARefusedAnswer() {
        var (plan, _) = started(.password, [.password, .keyboardInteractive])
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .questions)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .fail(.answerRefused))
    }

    /// A server that locks the account after wrong codes refuses the password it took before.
    @Test func savedPasswordRefusedAfterARefusedAnswer() {
        var (plan, _) = started(.password, [.password, .keyboardInteractive])
        plan.noteQuestion(answeredByPerson: false)
        plan.noteQuestion(answeredByPerson: true)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .questions)
        plan.noteQuestion(answeredByPerson: false)
        #expect(plan.next(available: [.password, .keyboardInteractive], partialSuccess: false) == .fail(.answerRefused))
    }

    // MARK: The saved password proved wrong

    /// Two attempts refused with the saved password and a code; in the third the person types
    /// the password.
    private func thirdAttempt() -> SignInPlan {
        var (plan, _) = started(.password, [.keyboardInteractive])
        for _ in 1...2 {
            plan.noteQuestion(answeredByPerson: false)
            plan.noteQuestion(answeredByPerson: true)
            _ = plan.next(available: [.keyboardInteractive], partialSuccess: false)
        }
        plan.noteQuestion(answeredByPerson: true)
        return plan
    }

    @Test func anotherPasswordAccepted() {
        var plan = thirdAttempt()
        plan.noteTypedPassword(isSaved: false)
        #expect(!plan.savedPasswordRefused, "not known before the server accepts the other one")
        plan.noteSignedIn()
        #expect(plan.savedPasswordRefused)
        // Accepted as the first of several steps: the same.
        plan = thirdAttempt()
        plan.noteTypedPassword(isSaved: false)
        _ = plan.next(available: [.keyboardInteractive], partialSuccess: true)
        #expect(plan.savedPasswordRefused)
        plan.noteSignedIn()
        #expect(plan.savedPasswordRefused)
    }

    /// The codes were wrong, not the password.
    @Test func sameOrNoPasswordTyped() {
        var plan = thirdAttempt()
        plan.noteTypedPassword(isSaved: true)
        plan.noteSignedIn()
        #expect(!plan.savedPasswordRefused)
        plan = thirdAttempt()
        plan.noteSignedIn()
        #expect(!plan.savedPasswordRefused)
    }

    @Test func savedPasswordAcceptedInTheSecondAttempt() {
        var (plan, _) = started(.password, [.keyboardInteractive])
        plan.noteQuestion(answeredByPerson: false)
        plan.noteQuestion(answeredByPerson: true)
        _ = plan.next(available: [.keyboardInteractive], partialSuccess: false)
        plan.noteQuestion(answeredByPerson: false)
        plan.noteQuestion(answeredByPerson: true)
        plan.noteSignedIn()
        #expect(!plan.savedPasswordRefused)
    }

    /// A server that asks for two passwords gets the saved one and another each time, so the
    /// saved one was not what was wrong.
    @Test func savedPasswordAcceptedTogetherWithAnother() {
        var (plan, _) = started(.password, [.keyboardInteractive])
        for attempt in 1...2 {
            plan.noteQuestion(answeredByPerson: false)
            plan.noteQuestion(answeredByPerson: true)
            plan.noteTypedPassword(isSaved: false)
            if attempt == 1 { _ = plan.next(available: [.keyboardInteractive], partialSuccess: false) }
        }
        plan.noteSignedIn()
        #expect(!plan.savedPasswordRefused)
    }

    /// Nothing was saved, or it was never tried.
    @Test func typedPasswordWithoutARefusedSavedOne() {
        var (plan, _) = started(.password, [.keyboardInteractive])
        plan.noteQuestion(answeredByPerson: true)
        plan.noteTypedPassword(isSaved: false)
        plan.noteSignedIn()
        #expect(!plan.savedPasswordRefused)
    }

    // MARK: Nobody to ask

    @Test func nobodyToAskForTheSecondStep() {
        for login in [Self.key, Self.agent, .password] {
            let first: NIOSSHAvailableUserAuthenticationMethods = login == .password ? [.password] : [.publicKey]
            for second in [NIOSSHAvailableUserAuthenticationMethods.keyboardInteractive, .password] {
                var (plan, _) = started(login, canAsk: false, first)
                #expect(plan.next(available: second, partialSuccess: true) == .fail(.signInNeedsAnswer))
            }
        }
    }
}
